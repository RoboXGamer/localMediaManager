const std = @import("std");
const profiles = @import("profile.zig");
const tool = @import("tools.zig");
const transfer = @import("transfer.zig");

pub fn probe(tools: tool.Tools, mem: std.mem.Allocator, file: []const u8) !profiles.Actual {
    const result = try tools.run(mem, &.{
        tools.ffprobe,                                                                                                                                             "-v",  "error", "-show_entries",
        "stream=codec_type,codec_name,width,height,avg_frame_rate,bit_rate,sample_rate,channels:stream_disposition=attached_pic:format=format_name,size,duration", "-of", "json",  file,
    }, 20);
    if (!tool.succeeded(result)) return error.ProbeFailed;
    return std.json.parseFromSliceLeaky(profiles.Actual, mem, result.stdout, .{ .ignore_unknown_fields = true });
}

pub const Result = union(enum) { ok, failed: []const u8 };

const Copy = struct { video: bool = false, audio: bool = false };

fn copyStreams(actual: profiles.Actual, container: profiles.Container) Copy {
    var video: ?[]const u8 = null;
    var audio: ?[]const u8 = null;
    for (actual.streams) |stream| {
        const kind = stream.codec_type orelse continue;
        if (std.mem.eql(u8, kind, "video") and video == null) video = stream.codec_name;
        if (std.mem.eql(u8, kind, "audio") and audio == null) audio = stream.codec_name;
    }
    const codec = video orelse return .{};
    const eq = std.mem.eql;
    return switch (container) {
        .mkv => .{ .video = true, .audio = true },
        .webm => .{
            .video = eq(u8, codec, "vp8") or eq(u8, codec, "vp9") or eq(u8, codec, "av1"),
            .audio = audio == null or eq(u8, audio.?, "opus") or eq(u8, audio.?, "vorbis"),
        },
        .mp4 => .{
            .video = eq(u8, codec, "h264") or eq(u8, codec, "av1") or eq(u8, codec, "vp9"),
            .audio = audio == null or eq(u8, audio.?, "aac"),
        },
        .mov => .{ .video = eq(u8, codec, "h264"), .audio = audio == null or eq(u8, audio.?, "aac") },
        else => .{},
    };
}

pub fn convert(tools: tool.Tools, mem: std.mem.Allocator, source: []const u8, destination: []const u8, profile: profiles.Profile, actual: profiles.Actual) !Result {
    if (tools.control) |control| {
        const duration = if (actual.format) |format| transfer.finite(format.duration orelse "") else null;
        control.duration_seconds = duration;
    }
    defer if (tools.control) |control| {
        control.duration_seconds = null;
    };
    var copy = if (profile.mode == .auto) copyStreams(actual, profile.container) else Copy{};
    if (profile.height > 0 or profile.fps > 0 or profile.video_kbps > 0) copy.video = false;
    if (profile.sample_rate > 0 or profile.channels > 0) copy.audio = false;
    const result = try convertWith(tools, mem, source, destination, profile, copy);
    if (result == .failed and (copy.video or copy.audio)) {
        if (tools.control) |control| control.report(.converting);
        return convertWith(tools, mem, source, destination, profile, .{});
    }
    return result;
}

fn convertWith(tools: tool.Tools, mem: std.mem.Allocator, source: []const u8, destination: []const u8, profile: profiles.Profile, copy: Copy) !Result {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(mem, &.{ tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", source });
    if (tools.control != null) try args.appendSlice(mem, &.{ "-progress", "pipe:1", "-stats_period", "0.5" });
    switch (profile.kind) {
        .image => try args.appendSlice(mem, &.{ "-map", "0:v:0", "-frames:v", "1", "-update", "1" }),
        .video => try args.appendSlice(mem, &.{ "-map", "0:v:0", "-map", "0:a:0?" }),
        .audio => try args.appendSlice(mem, &.{ "-map", "0:a:0" }),
    }
    if (profile.mode == .remux) {
        try args.appendSlice(mem, &.{ "-c", "copy" });
    } else {
        if (profile.height > 0 and profile.kind != .audio) {
            const scale = try std.fmt.allocPrint(mem, "scale=-2:{d}", .{profile.height});
            try args.appendSlice(mem, &.{ "-vf", scale });
        }
        switch (profile.kind) {
            .image => switch (profile.container) {
                .jpg => try integerOption(mem, &args, "-q:v", 2 + (100 - profile.image_quality) * 29 / 99),
                .webp => try integerOption(mem, &args, "-quality", profile.image_quality),
                else => {},
            },
            .video => {
                if (copy.video) {
                    try args.appendSlice(mem, &.{ "-c:v", "copy" });
                } else {
                    const codec: []const u8 = switch (profile.video_codec) {
                        .h264 => "libx264",
                        .hevc => "libx265",
                        .vp9 => "libvpx-vp9",
                        .av1 => "libsvtav1",
                    };
                    try args.appendSlice(mem, &.{ "-c:v", codec });
                    if (profile.fps > 0) try integerOption(mem, &args, "-r", profile.fps);
                    switch (profile.video_codec) {
                        .h264, .hevc => try args.appendSlice(mem, &.{ "-preset", "medium" }),
                        .vp9 => try args.appendSlice(mem, &.{ "-deadline", "good", "-cpu-used", "2" }),
                        .av1 => try args.appendSlice(mem, &.{ "-preset", "8" }),
                    }
                    if (profile.container == .mov and profile.video_codec == .hevc)
                        try args.appendSlice(mem, &.{ "-tag:v", "hvc1" });
                    if (profile.video_kbps > 0) {
                        try bitrate(mem, &args, "-b:v", profile.video_kbps);
                    } else {
                        try integerOption(mem, &args, "-crf", profile.crf);
                        if (profile.video_codec == .vp9) try args.appendSlice(mem, &.{ "-b:v", "0" });
                    }
                }
                if (copy.audio) try args.appendSlice(mem, &.{ "-c:a", "copy" }) else try audioArgs(mem, &args, profile);
            },
            .audio => try audioArgs(mem, &args, profile),
        }
    }
    try args.append(mem, destination);
    const result = try tools.run(mem, args.items, 60 * 60);
    return if (tool.succeeded(result)) .ok else .{ .failed = tool.failure(result, "FFmpeg could not write this codec and container combination.") };
}

fn integerOption(mem: std.mem.Allocator, args: *std.ArrayList([]const u8), flag: []const u8, number: u32) !void {
    try args.appendSlice(mem, &.{ flag, try std.fmt.allocPrint(mem, "{d}", .{number}) });
}

fn bitrate(mem: std.mem.Allocator, args: *std.ArrayList([]const u8), flag: []const u8, kbps: u32) !void {
    try args.appendSlice(mem, &.{ flag, try std.fmt.allocPrint(mem, "{d}k", .{kbps}) });
}

fn audioArgs(mem: std.mem.Allocator, args: *std.ArrayList([]const u8), profile: profiles.Profile) !void {
    const encoder: []const u8 = switch (profile.audio_codec) {
        .aac => "aac",
        .mp3 => "libmp3lame",
        .opus => "libopus",
        .vorbis => "libvorbis",
        .flac => "flac",
        .pcm_s16le => "pcm_s16le",
    };
    try args.appendSlice(mem, &.{ "-c:a", encoder });
    if (profile.audio_vbr) |quality| {
        try integerOption(mem, args, "-q:a", quality);
    } else if (profile.audio_kbps > 0 and profile.audio_codec != .flac and profile.audio_codec != .pcm_s16le) {
        try bitrate(mem, args, "-b:a", profile.audio_kbps);
    }
    if (profile.sample_rate > 0) try integerOption(mem, args, "-ar", profile.sample_rate);
    if (profile.channels > 0) try integerOption(mem, args, "-ac", profile.channels);
}
