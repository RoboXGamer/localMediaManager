const std = @import("std");
const electrobun = @import("electrobun");

pub const Config = struct {
    data: []const u8,
    downloads: []const u8,

    // Use the host SDK's path resolver without loading the GUI runtime. In a
    // package, channel/install-root semantics must exactly match the GUI.
    pub fn defaults(mem: std.mem.Allocator) !Config {
        var info: electrobun.AppInfo = .{ .identifier = "app.localmediamanager.desktop", .name = "Local Media Manager", .channel = "stable" };
        if (electrobun.resolveBundlePaths(mem)) |paths| {
            if (electrobun.resolveAppInfoFromBundle(mem, &paths)) |owned| info = owned.borrowed() else |_| {}
        } else |_| {}
        const paths = try electrobun.Paths.resolve(mem, info);
        return .{ .data = paths.userData, .downloads = paths.downloads };
    }

    pub fn absolute(self: Config, io: std.Io, mem: std.mem.Allocator) !Config {
        const cwd = try std.process.currentPathAlloc(io, mem);
        return .{
            .data = try std.fs.path.resolve(mem, &.{ cwd, self.data }),
            .downloads = try std.fs.path.resolve(mem, &.{ cwd, self.downloads }),
        };
    }
};
