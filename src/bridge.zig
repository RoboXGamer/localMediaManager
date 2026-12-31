//! The WebView bridge is a client of the shared engine, never a queue owner.
const std = @import("std");
const electrobun = @import("electrobun");
const assets = @import("assets.zig");
const client = @import("engine_client.zig");
const Config = @import("runtime_paths.zig").Config;
const Reply = @import("application.zig").Reply;
const library_watch = @import("library_watch.zig");

const Envelope = struct { payload: struct { eventName: []const u8, detail: []const u8 } };
const allocator = std.heap.c_allocator;
var core: ?*electrobun.Core = null;
var config: Config = undefined;
var core_lock: std.Io.Mutex = .init;
var library_view: ?u32 = null;
var watcher: ?library_watch.Watch = null;
var watch_path: ?[]u8 = null;

pub fn init(host: *electrobun.Core, settings: Config) !void {
    config = settings;
    core = host;
    const folder = try std.fs.path.join(allocator, &.{ config.downloads, "Local Media Manager" });
    watch_path = folder;
    watcher = library_watch.Watch.start(folder, libraryChanged) catch null;
}

pub fn deinit() void {
    const io = electrobun.defaultIo();
    core_lock.lockUncancelable(io);
    core = null;
    core_lock.unlock(io);
    if (watcher) |watch| watch.deinit();
    if (watch_path) |folder| allocator.free(folder);
}

fn libraryChanged() void {
    const io = electrobun.defaultIo();
    core_lock.lockUncancelable(io);
    defer core_lock.unlock(io);
    if (core) |host| if (library_view) |view| {
        host.evaluateJavaScriptWithNoCompletion(view, "globalThis.receiveLibraryChange?.()") catch {};
    };
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    request: assets.Request,
    view: u32,

    fn destroy(self: *Job) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

pub fn receive(view: u32, message: [*:0]const u8) callconv(.c) void {
    const packet = std.mem.span(message);
    if (packet.len > 4 * 1024 * 1024) return;
    const job = allocator.create(Job) catch return;
    job.* = .{ .arena = .init(allocator), .request = undefined, .view = view };
    var handed_off = false;
    defer if (!handed_off) job.destroy();
    const mem = job.arena.allocator();
    const envelope = std.json.parseFromSliceLeaky(Envelope, mem, packet, .{ .ignore_unknown_fields = true }) catch return;
    if (!std.mem.eql(u8, envelope.payload.eventName, "host-message")) return;
    job.request = std.json.parseFromSliceLeaky(assets.Request, mem, envelope.payload.detail, .{ .allocate = .alloc_always }) catch return;
    if (job.request.action == .library) {
        const io = electrobun.defaultIo();
        core_lock.lockUncancelable(io);
        library_view = view;
        core_lock.unlock(io);
    }
    const thread = std.Thread.spawn(.{}, process, .{job}) catch return;
    handed_off = true;
    thread.detach();
}

fn process(job: *Job) void {
    defer job.destroy();
    const mem = job.arena.allocator();
    const io = electrobun.defaultIo();
    if (job.request.token == null and (job.request.action == .enqueue or job.request.action == .sync))
        job.request.token = client.token(io, mem) catch return;
    const result = client.call(io, mem, config, job.request) catch |err| Reply{
        .id = job.request.id,
        .failure = switch (err) {
            error.EngineStartFailed => "The background engine could not start. Close older app versions and try again.",
            error.FileNotFound => "lmm-engine.exe is missing. Extract the complete application package.",
            error.EngineVersionMismatch => "The running engine belongs to another app version. Let its queue finish before updating.",
            else => @errorName(err),
        },
    };
    const payload = std.json.Stringify.valueAlloc(mem, result, .{}) catch return;
    const js = std.fmt.allocPrint(mem, "globalThis.receiveMediaReply?.({s})", .{payload}) catch return;
    core_lock.lockUncancelable(io);
    defer core_lock.unlock(io);
    if (core) |host| host.evaluateJavaScriptWithNoCompletion(job.view, js) catch {};
}
