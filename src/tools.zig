const std = @import("std");
const transfer = @import("transfer.zig");

pub const Tools = struct {
    io: std.Io,
    yt_dlp: []const u8,
    gallery_dl: []const u8,
    spotdl: []const u8,
    ffmpeg: []const u8 = "ffmpeg.exe",
    curl: []const u8 = "curl.exe",
    ffprobe: []const u8 = "ffprobe.exe",
    control: ?*transfer.Control = null,

    pub fn init(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map) !Tools {
        return .{
            .io = io,
            .yt_dlp = try find(io, arena, env, "yt-dlp.exe"),
            .gallery_dl = try find(io, arena, env, "gallery-dl.exe"),
            .spotdl = try find(io, arena, env, "spotdl.exe"),
        };
    }

    pub fn run(self: Tools, arena: std.mem.Allocator, argv: []const []const u8, seconds: i64) !std.process.RunResult {
        if (self.control) |control| return transfer.run(arena, self.io, argv, seconds, control);
        // Resolution/inspection tools also belong to the engine's lifetime.
        // Give them the same kill-on-close process group as transfers, even
        // though they have no queue progress/cancellation control to report to.
        var closing = std.atomic.Value(bool).init(false);
        var control: transfer.Control = .{ .context = &closing, .report_fn = ignoreProgress, .shutting_down = &closing };
        return transfer.run(arena, self.io, argv, seconds, &control);
    }

    pub fn duplicate(self: Tools, arena: std.mem.Allocator) !Tools {
        var out = self;
        out.yt_dlp = try arena.dupe(u8, self.yt_dlp);
        out.gallery_dl = try arena.dupe(u8, self.gallery_dl);
        out.spotdl = try arena.dupe(u8, self.spotdl);
        return out;
    }
};

fn ignoreProgress(_: *anyopaque, _: transfer.Progress) void {}

fn find(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, executable: []const u8) ![]const u8 {
    const home = env.get("USERPROFILE") orelse return executable;
    const local = env.get("LOCALAPPDATA") orelse home;
    const locations = [_][]const []const u8{
        &.{ local, "LocalMediaManager", "tools", executable },
        &.{ home, ".local", "bin", executable },
    };
    for (locations) |parts| {
        const candidate = try std.fs.path.join(arena, parts);
        std.Io.Dir.accessAbsolute(io, candidate, .{}) catch continue;
        return candidate;
    }
    return executable;
}

pub fn succeeded(result: std.process.RunResult) bool {
    return result.term == .exited and result.term.exited == 0;
}

pub fn failure(result: std.process.RunResult, default: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, result.stderr, '\n');
    var message = default;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r");
        if (trimmed.len == 0) continue;
        if (std.mem.find(u8, trimmed, "ERROR") != null or std.mem.find(u8, trimmed, "Error:") != null) {
            message = trimmed;
        }
    }
    return message;
}
