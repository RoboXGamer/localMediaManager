const std = @import("std");
const electrobun = @import("electrobun");
const downloader = @import("downloader.zig");
const assets = @import("assets.zig");
const storage = @import("store.zig");
const router = @import("router.zig");

const Envelope = struct { payload: struct { eventName: []const u8, detail: []const u8 } };
const Reply = struct {
    id: u32,
    preview: ?assets.Preview = null,
    record: ?storage.Record = null,
    library: ?storage.Library = null,
    playback: ?Playback = null,
    sync: ?Sync = null,
    destination: ?[]const u8 = null,
    failure: ?[]const u8 = null,
};
const Playback = struct { url: []const u8, lyrics: ?[]const u8 };
const Sync = struct { playlist: storage.Playlist, added: usize, failed: usize, first_error: ?[]const u8 };
const Job = struct {
    arena: std.heap.ArenaAllocator,
    request: assets.Request,
    engine: downloader.Engine,
    view: u32,

    fn destroy(self: *Job) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

const allocator = std.heap.c_allocator;
var core: ?*electrobun.Core = null;
var engine: downloader.Engine = undefined;
var core_lock: std.Io.Mutex = .init;
var busy = std.atomic.Value(bool).init(false);

pub fn init(host: *electrobun.Core, media_engine: downloader.Engine) void {
    core = host;
    engine = media_engine;
}

pub fn deinit() void {
    const io = electrobun.defaultIo();
    core_lock.lockUncancelable(io);
    defer core_lock.unlock(io);
    core = null;
}

pub fn receive(view: u32, message: [*:0]const u8) callconv(.c) void {
    const packet = std.mem.span(message);
    if (packet.len > 8192) return;

    const job = allocator.create(Job) catch return;
    job.* = .{ .arena = .init(allocator), .request = undefined, .engine = engine, .view = view };
    var handed_off = false;
    defer if (!handed_off) job.destroy();
    const mem = job.arena.allocator();
    const envelope = std.json.parseFromSliceLeaky(Envelope, mem, packet, .{ .ignore_unknown_fields = true }) catch return;
    if (!std.mem.eql(u8, envelope.payload.eventName, "host-message")) return;
    job.request = std.json.parseFromSliceLeaky(assets.Request, mem, envelope.payload.detail, .{ .allocate = .alloc_always }) catch return;
    job.engine = engine.duplicate(mem) catch return;
    if (busy.swap(true, .acq_rel)) return;
    const worker = std.Thread.spawn(.{}, process, .{job}) catch {
        busy.store(false, .release);
        return;
    };
    handed_off = true;
    worker.detach();
}

fn process(job: *Job) void {
    defer job.destroy();
    const mem = job.arena.allocator();
    const result = perform(job, mem) catch |err| Reply{
        .id = job.request.id,
        .failure = switch (err) {
            error.FileNotFound => "yt-dlp was not found. Install yt-dlp.exe and reopen the desktop app.",
            error.Timeout => "The request timed out. Try the same link again.",
            error.InvalidItem => "The selected item could not be found.",
            error.PreviewRequired => "Preview the source link again before downloading.",
            else => "The downloader could not complete the request. Check the source link and local download folder.",
        },
    };
    busy.store(false, .release);
    send(job, "receiveMediaReply", result);
}

fn send(job: *Job, callback: []const u8, value: anytype) void {
    const mem = job.arena.allocator();
    const payload = std.json.Stringify.valueAlloc(mem, value, .{}) catch return;
    const js = std.fmt.allocPrint(mem, "globalThis.{s}?.({s})", .{ callback, payload }) catch return;
    const io = electrobun.defaultIo();
    core_lock.lockUncancelable(io);
    defer core_lock.unlock(io);
    if (core) |host| host.evaluateJavaScriptWithNoCompletion(job.view, js) catch {};
}

fn perform(job: *Job, mem: std.mem.Allocator) !Reply {
    const request = job.request;
    const id = request.id;
    const store = job.engine.store;
    if (request.action == .library) return .{ .id = id, .library = try store.load(mem), .destination = store.downloads };
    if (request.action == .playback) {
        const library = try store.load(mem);
        const record = store.existing(library, request.key, request.format) orelse
            return .{ .id = id, .failure = "This file is missing from the download folder." };
        const lyrics = if (record.lyrics) |file|
            std.Io.Dir.cwd().readFileAlloc(store.io, file, mem, .limited(512 * 1024)) catch null
        else
            null;
        return .{ .id = id, .playback = .{ .url = try store.playback(mem, record), .lyrics = lyrics } };
    }
    const source = try router.route(mem, request.url) orelse return .{
        .id = id,
        .failure = "Paste a YouTube, YouTube Music, Spotify, or Instagram media link.",
    };
    if (request.action == .download) {
        const current = try store.cached(mem);
        if (!std.mem.eql(u8, current.source, source.url)) return error.PreviewRequired;
        const item = for (current.items) |item| {
            if (std.mem.eql(u8, item.key, request.key)) break item;
        } else return error.InvalidItem;
        var library = try store.load(mem);
        return switch (try job.engine.download(mem, &library, source.url, item, request.format, request.browser)) {
            .failed => |failure| .{ .id = id, .failure = failure },
            .ok => |record| .{ .id = id, .record = record },
        };
    }
    const resolved = job.engine.resolve(mem, source, request.browser) catch |err| switch (err) {
        error.FileNotFound => return .{
            .id = id,
            .failure = if (source.platform == .spotify)
                "spotDL was not found. Install spotDL locally and reopen the app."
            else
                "yt-dlp was not found. Install yt-dlp locally and reopen the app.",
        },
        else => return err,
    };
    const preview = switch (resolved) {
        .failed => |failure| return .{ .id = id, .failure = failure },
        .ok => |value| value,
    };
    try store.cache(mem, preview);
    if (request.action == .resolve) return .{ .id = id, .preview = preview };
    return syncCollection(job, mem, preview);
}

fn syncCollection(job: *Job, mem: std.mem.Allocator, preview: assets.Preview) !Reply {
    const request = job.request;
    const store = job.engine.store;
    if (!preview.collection or preview.platform == .instagram) return .{
        .id = request.id,
        .failure = "Sync requires a YouTube playlist or Spotify album or playlist.",
    };
    var library = try store.load(mem);
    var added: usize = 0;
    var failed: usize = 0;
    var first_error: ?[]const u8 = null;
    for (preview.items, 1..) |item, index| {
        if (store.existing(library, item.key, item.effectiveFormat(request.format)) != null) continue;
        send(job, "receiveMediaProgress", .{ .id = request.id, .current = index, .total = preview.items.len, .title = item.title });
        const result: downloader.Download = job.engine.download(mem, &library, preview.source, item, request.format, request.browser) catch .{
            .failed = "A media item could not be saved.",
        };
        switch (result) {
            .ok => added += 1,
            .failed => |failure| {
                failed += 1;
                if (first_error == null) first_error = failure;
            },
        }
    }
    const playlist = try store.playlist(mem, &library, preview, request.format);
    return .{
        .id = request.id,
        .preview = preview,
        .library = library,
        .sync = .{ .playlist = playlist, .added = added, .failed = failed, .first_error = first_error },
    };
}
