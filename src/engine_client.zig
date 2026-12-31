const std = @import("std");
const assets = @import("assets.zig");
const protocol = @import("protocol.zig");
const pipe = @import("pipe.zig");
const Config = @import("runtime_paths.zig").Config;
const Reply = @import("application.zig").Reply;

pub fn token(io: std.Io, mem: std.mem.Allocator) ![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    return mem.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

fn spawn(io: std.Io, mem: std.mem.Allocator, config: Config) !void {
    const executable = try std.process.executablePathAlloc(io, mem);
    const sibling = try std.fs.path.join(mem, &.{ std.fs.path.dirname(executable).?, "lmm-engine.exe" });
    const win = std.os.windows;
    var command: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ sibling, "--data-dir", config.data, "--downloads-dir", config.downloads }) |arg| {
        if (command.items.len != 0) try command.append(mem, ' ');
        try quoteArgument(mem, &command, arg);
    }
    const application = try std.unicode.utf8ToUtf16LeAllocZ(mem, sibling);
    const command_line = try std.unicode.utf8ToUtf16LeAllocZ(mem, command.items);
    var startup: win.STARTUPINFOW = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    var child: win.PROCESS.INFORMATION = undefined;
    // std.process.spawn currently inherits ALL inheritable Windows handles,
    // including a caller's captured stdout pipe. That would keep scripts waiting
    // for EOF until the engine exits. A detached engine inherits NO handles.
    if (!win.kernel32.CreateProcessW(application, command_line, null, null, .FALSE, .{ .create_no_window = true }, null, null, &startup, &child).toBool()) {
        return switch (win.GetLastError()) {
            .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
            else => error.EngineStartFailed,
        };
    }
    // Release our handles without waiting: the engine owns its lifetime and is
    // deliberately independent of the initiating terminal/window.
    win.CloseHandle(child.hThread);
    win.CloseHandle(child.hProcess);
}

fn quoteArgument(mem: std.mem.Allocator, command: *std.ArrayList(u8), arg: []const u8) !void {
    try command.append(mem, '"');
    var slashes: usize = 0;
    for (arg) |char| {
        if (char == '\\') {
            slashes += 1;
            continue;
        }
        try command.appendNTimes(mem, '\\', if (char == '"') slashes * 2 + 1 else slashes);
        try command.append(mem, char);
        slashes = 0;
    }
    try command.appendNTimes(mem, '\\', slashes * 2);
    try command.append(mem, '"');
}

pub fn call(io: std.Io, mem: std.mem.Allocator, config: Config, request: assets.Request) !Reply {
    const path = try pipe.name(mem, config.data);
    const packet = try std.json.Stringify.valueAlloc(mem, protocol.Request{ .downloads = config.downloads, .request = request }, .{});
    var launched = false;
    var last_spawn: u64 = 0;
    // Retry a lost response with the SAME request token. Submissions are committed
    // with their receipt in one SQLite save, including across engine restarts.
    var attempt: usize = 0;
    while (attempt < 3) : (attempt += 1) {
        const ready_deadline = pipe.now() + 10000;
        const handle = while (true) {
            if (pipe.connect(path)) |handle| break handle else |err| {
                if (err != error.EngineUnavailable) return err;
                // The first contender may lose to an engine which is already
                // exiting after its idle check. Retry startup within the bounded
                // readiness window instead of leaving clients stranded.
                if (!launched or pipe.now() - last_spawn >= 1000) {
                    try spawn(io, mem, config);
                    launched = true;
                    last_spawn = pipe.now();
                }
                if (pipe.now() >= ready_deadline) return error.EngineStartFailed;
                pipe.pause(50);
            }
        };
        defer pipe.close(handle);
        const deadline = pipe.now() + 360000;
        pipe.send(handle, packet, deadline) catch |err| {
            if (err == error.PipeDisconnected) {
                if (!retryable(request)) return error.RequestOutcomeUnknown;
                launched = false;
                continue;
            }
            return err;
        };
        const response = pipe.receive(handle, mem, 64 * 1024 * 1024, deadline) catch |err| {
            if (err == error.PipeDisconnected) {
                if (!retryable(request)) return error.RequestOutcomeUnknown;
                launched = false;
                continue;
            }
            return err;
        };
        const decoded = try std.json.parseFromSliceLeaky(protocol.Response, mem, response, .{ .allocate = .alloc_always });
        // Explicit consumption ACK: closing a named-pipe server handle before
        // its buffered response is read would discard that response on Windows.
        pipe.send(handle, &.{1}, pipe.now() + 1000) catch {};
        if (decoded.version != protocol.version) return error.EngineVersionMismatch;
        return decoded.reply;
    }
    return error.EngineDisconnected;
}

fn retryable(request: assets.Request) bool {
    return switch (request.action) {
        .queue_toggle, .job_reorder, .job_retry => false,
        .add, .enqueue, .sync => request.token != null,
        else => true,
    };
}
