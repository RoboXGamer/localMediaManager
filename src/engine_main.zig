const std = @import("std");
const pipe = @import("pipe.zig");
const protocol = @import("protocol.zig");
const Application = @import("application.zig").Application;
const Config = @import("runtime_paths.zig").Config;
const Engine = @import("downloader.zig").Engine;

const Server = struct {
    app: Application,
    config: Config,
    active: std.atomic.Value(u32) = .init(0),
    touched: std.atomic.Value(u64) = .init(0),

    fn serve(self: *Server, handle: pipe.Handle) void {
        defer {
            pipe.close(handle);
            self.touched.store(pipe.now(), .release);
            _ = self.active.fetchSub(1, .acq_rel);
        }
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const mem = arena.allocator();
        const bytes = pipe.receive(handle, mem, 4 * 1024 * 1024, pipe.now() + 10000) catch return;
        const request = std.json.parseFromSliceLeaky(protocol.Request, mem, bytes, .{ .allocate = .alloc_always }) catch return;
        var reply: @import("application.zig").Reply = if (request.version != protocol.version)
            .{ .id = request.request.id, .failure = "EngineVersionMismatch" }
        else if (!std.ascii.eqlIgnoreCase(request.downloads, self.config.downloads))
            .{ .id = request.request.id, .failure = "The running engine uses a different downloads directory." }
        else
            self.app.execute(request.request, mem);
        reply.engine_pid = pipe.processId();
        const result = std.json.Stringify.valueAlloc(mem, protocol.Response{ .reply = reply }, .{}) catch return;
        pipe.send(handle, result, pipe.now() + 10000) catch return;
        _ = pipe.receive(handle, mem, 1, pipe.now() + 5000) catch return;
    }
};

pub fn main(init: std.process.Init) !void {
    const mem = init.arena.allocator();
    var config = try Config.defaults(mem);
    var idle_ms: u64 = 60000;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, mem);
    _ = args.skip();
    while (args.next()) |arg| {
        const value = args.next() orelse return error.MissingArgument;
        if (std.mem.eql(u8, arg, "--data-dir")) config.data = value else if (std.mem.eql(u8, arg, "--downloads-dir")) config.downloads = value else if (std.mem.eql(u8, arg, "--idle-seconds")) idle_ms = @max(1, try std.fmt.parseInt(u64, value, 10)) * 1000 else return error.UnknownArgument;
    }
    config = try config.absolute(init.io, mem);
    var server: Server = .{ .config = config, .app = .{ .engine = try Engine.init(init.io, mem, init.environ_map, config.downloads, config.data) } };
    // A losing startup never becomes a second queue owner. It simply exits;
    // clients wait for the winner's pipe readiness.
    server.app.scheduler.init(server.app.engine) catch |err| switch (err) {
        error.WouldBlock => return,
        else => return err,
    };
    defer server.app.scheduler.deinit();
    var security = try pipe.Security.init(mem);
    defer security.deinit();
    const path = try pipe.name(mem, config.data);
    var listener = try pipe.listen(path, &security, true);
    defer pipe.close(listener);
    server.touched.store(pipe.now(), .release);
    defer while (server.active.load(.acquire) != 0) pipe.pause(20);
    while (true) {
        const connected_now = pipe.accept(listener) catch {
            const old = listener;
            listener = try pipe.listen(path, &security, false);
            pipe.close(old);
            continue;
        };
        if (server.active.load(.acquire) < 32 and connected_now) {
            const connected = listener;
            listener = try pipe.listen(path, &security, false);
            _ = server.active.fetchAdd(1, .acq_rel);
            const thread = std.Thread.spawn(.{}, Server.serve, .{ &server, connected }) catch {
                pipe.close(connected);
                _ = server.active.fetchSub(1, .acq_rel);
                continue;
            };
            thread.detach();
        }
        if (server.active.load(.acquire) == 0 and pipe.now() - server.touched.load(.acquire) >= idle_ms) {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const state = try server.app.scheduler.snapshot(arena.allocator());
            var runnable = false;
            for (state.jobs) |job| {
                if (job.state == .running or (!state.paused and job.state == .queued)) {
                    runnable = true;
                    break;
                }
            }
            if (!runnable) break;
            server.touched.store(pipe.now(), .release);
        }
        pipe.pause(25);
    }
}
