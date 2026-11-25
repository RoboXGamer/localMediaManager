const std = @import("std");
const electrobun = @import("electrobun");
const downloader = @import("downloader.zig");
const assets = @import("assets.zig");
const storage = @import("store.zig");
const router = @import("router.zig");
const profiles = @import("profile.zig");
const queue = @import("queue.zig");
const library_watch = @import("library_watch.zig");

const Envelope = struct { payload: struct { eventName: []const u8, detail: []const u8 } };
const Reply = struct {
    id: u32,
    preview: ?assets.Preview = null,
    library: ?storage.Library = null,
    playback: ?Playback = null,
    queue_state: ?queue.Snapshot = null,
    capabilities: ?profiles.Capabilities = null,
    added: ?usize = null,
    destination: ?[]const u8 = null,
    failure: ?[]const u8 = null,
};
const Playback = struct { url: []const u8, lyrics: ?[]const u8 };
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
var scheduler: queue.Scheduler = undefined;
var library_view: ?u32 = null;
var watcher: ?library_watch.Watch = null;

pub fn init(host: *electrobun.Core, media_engine: downloader.Engine) !void {
    try scheduler.init(media_engine);
    core = host;
    engine = media_engine;
    watcher = library_watch.Watch.start(engine.store.downloads, libraryChanged) catch null;
}

pub fn deinit() void {
    const io = electrobun.defaultIo();
    core_lock.lockUncancelable(io);
    core = null;
    core_lock.unlock(io);
    if (watcher) |watch| watch.deinit();
    scheduler.deinit();
}

fn libraryChanged() void {
    const io = electrobun.defaultIo();
    core_lock.lockUncancelable(io);
    defer core_lock.unlock(io);
    if (core) |host| if (library_view) |view| {
        host.evaluateJavaScriptWithNoCompletion(view, "globalThis.receiveLibraryChange?.()") catch {};
    };
}

pub fn receive(view: u32, message: [*:0]const u8) callconv(.c) void {
    const packet = std.mem.span(message);
    if (packet.len > 4 * 1024 * 1024) return;

    const job = allocator.create(Job) catch return;
    job.* = .{ .arena = .init(allocator), .request = undefined, .engine = engine, .view = view };
    var handed_off = false;
    defer if (!handed_off) job.destroy();
    const mem = job.arena.allocator();
    const envelope = std.json.parseFromSliceLeaky(Envelope, mem, packet, .{ .ignore_unknown_fields = true }) catch return;
    if (!std.mem.eql(u8, envelope.payload.eventName, "host-message")) return;
    job.request = std.json.parseFromSliceLeaky(assets.Request, mem, envelope.payload.detail, .{ .allocate = .alloc_always }) catch return;
    job.engine = engine.duplicate(mem) catch return;
    const worker = std.Thread.spawn(.{}, process, .{job}) catch return;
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
            error.JobAlreadyStarted => "This action requires a waiting or failed job.",
            error.HistoryEntryRequired => "Only completed or cancelled downloads can be removed from history.",
            error.InvalidProfile, error.InvalidStream => "The selected output profile or stream IDs are incompatible.",
            error.NotPlaylist => "Sync requires a supported playlist or album.",
            else => "The downloader could not complete the request. Check the source link and local download folder.",
        },
    };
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
    switch (request.action) {
        .queue_snapshot => return .{ .id = id, .queue_state = try scheduler.snapshot(mem) },
        .queue_toggle, .queue_profile, .job_cancel, .job_retry, .job_reorder, .job_remove_history => {
            try scheduler.command(mem, request);
            return .{ .id = id, .queue_state = try scheduler.snapshot(mem) };
        },
        else => {},
    }
    if (request.action == .library) {
        const io = electrobun.defaultIo();
        core_lock.lockUncancelable(io);
        library_view = job.view;
        core_lock.unlock(io);
        return .{ .id = id, .library = try store.live(mem), .destination = store.downloads };
    }
    if (request.action == .playback) {
        const library = try store.live(mem);
        const record = store.existing(library, request.key, request.format) orelse
            return .{ .id = id, .failure = "This file is missing from the download folder." };
        const lyrics = if (record.lyrics) |file|
            std.Io.Dir.cwd().readFileAlloc(store.io, file, mem, .limited(512 * 1024)) catch null
        else
            null;
        return .{ .id = id, .playback = .{ .url = try store.playback(mem, record), .lyrics = lyrics } };
    }
    if (request.action == .inspect and request.job != 0) {
        const state = try scheduler.snapshot(mem);
        const saved = for (state.jobs) |item| {
            if (item.id == request.job) break item;
        } else return error.InvalidItem;
        return switch (try job.engine.inspect(mem, saved.source, saved.item, request.browser)) {
            .failed => |failure| .{ .id = id, .failure = failure },
            .ok => |capabilities| .{ .id = id, .capabilities = capabilities },
        };
    }
    const source = try router.route(mem, request.url) orelse return .{
        .id = id,
        .failure = "Paste a YouTube, YouTube Music, Spotify, or Instagram media link.",
    };
    if (request.action == .enqueue or request.action == .inspect) {
        const current = try store.cached(mem, source.url, request.browser);
        if (request.action == .enqueue) return .{
            .id = id,
            .added = try scheduler.enqueue(mem, request, current),
            .queue_state = try scheduler.snapshot(mem),
        };
        const item = for (current.items) |item| {
            if (std.mem.eql(u8, item.key, request.key)) break item;
        } else return error.InvalidItem;
        if (current.capabilities) |capabilities| return .{ .id = id, .capabilities = capabilities };
        return switch (try job.engine.inspect(mem, source.url, item, request.browser)) {
            .failed => |failure| .{ .id = id, .failure = failure },
            .ok => |capabilities| .{ .id = id, .capabilities = capabilities },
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
    if (request.action == .resolve) {
        try store.cache(mem, preview, request.browser);
        return .{ .id = id, .preview = preview };
    }
    return .{
        .id = id,
        .added = try scheduler.enqueue(mem, request, preview),
        .queue_state = try scheduler.snapshot(mem),
    };
}
