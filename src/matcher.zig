const std = @import("std");
const extractors = @import("extractors.zig");
const router = @import("router.zig");
const Tools = @import("tools.zig").Tools;

pub const Match = union(enum) { url: []const u8, failed: []const u8 };

pub fn spotify(tools: Tools, arena: std.mem.Allocator, location: []const u8, track: []const u8) !Match {
    const candidates = try extractors.spotifySongs(tools, arena, location, track, true);
    switch (candidates) {
        .failed => |failure| return .{ .failed = failure },
        .ok => |songs| {
            const candidate = songs[0].download_url orelse return .{ .failed = "spotDL found no reliable YouTube Music match for this track." };
            const source = try router.route(arena, candidate) orelse return .{ .failed = "spotDL returned an unsupported media match." };
            if (source.platform != .youtube and source.platform != .youtube_music)
                return .{ .failed = "spotDL returned a match outside YouTube." };
            return .{ .url = source.url };
        },
    }
}
