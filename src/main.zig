const std = @import("std");
const electrobun = @import("electrobun");
const bridge = @import("bridge.zig");
const Config = @import("runtime_paths.zig").Config;

const app_name = "Local Media Manager";
const page = "views://main/index.html";
const width = 1050;
const height = 720;

fn allowAppPage(_: u32, url: [*:0]const u8) callconv(.c) u32 {
    return @intFromBool(std.mem.eql(u8, std.mem.span(url), page));
}

fn createUi(core: *electrobun.Core, paths: *const electrobun.BundlePaths) !void {
    // Give the platform event loop time to accept marshalled window calls.
    try electrobun.defaultIo().sleep(.fromMilliseconds(150), .awake);
    try core.configureWebviewRuntimeFromExecutableDir(paths, 0);
    const id = try core.createWindow(.{
        .title = app_name,
        .frame = .{ .x = 160, .y = 100, .width = width, .height = height },
        .centered = true,
    });
    errdefer core.closeWindow(id) catch {};

    // Core requires a comma-separated 32-byte key even for a sandboxed view.
    var key: [32]u8 = undefined;
    electrobun.defaultIo().random(&key);
    var encoded: [127]u8 = undefined;
    var length: usize = 0;
    for (key, 0..) |byte, index| {
        if (index != 0) {
            encoded[length] = ',';
            length += 1;
        }
        length += (try std.fmt.bufPrint(encoded[length..], "{d}", .{byte})).len;
    }
    _ = try core.createWebview(.{
        .window_id = id,
        .url = page,
        .frame = .{ .width = width, .height = height },
        .secret_key = encoded[0..length],
        .allowed_protocols = .{ .app_data = true },
        .callbacks = .{
            .decide_navigation = allowAppPage,
            .event_bridge = bridge.receive,
        },
    });
}

fn startUi(core: *electrobun.Core, paths: *const electrobun.BundlePaths) void {
    createUi(core, paths) catch |err| {
        std.log.err("Failed to open {s}: {s}", .{ app_name, @errorName(err) });
        core.quitGracefully(1);
    };
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    var core = try electrobun.Core.load(allocator);
    defer core.close();
    var paths = try electrobun.resolveBundlePaths(allocator);
    defer paths.deinit(allocator);
    var info = try electrobun.resolveAppInfoFromBundle(allocator, &paths);
    defer info.deinit(allocator);
    var locations = try electrobun.Paths.resolve(allocator, info.borrowed());
    defer locations.deinit(allocator);
    const config = try (Config{ .data = locations.userData, .downloads = locations.downloads }).absolute(electrobun.defaultIo(), init.arena.allocator());
    try bridge.init(&core, config);
    defer bridge.deinit();

    const ui = try std.Thread.spawn(.{}, startUi, .{ &core, &paths });
    defer ui.join();
    try core.runMainThread(info.borrowed());
}
