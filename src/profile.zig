const std = @import("std");
const asset = @import("assets.zig");

pub const Kind = enum { video, audio, image };
pub const Mode = enum { source, remux, encode, auto };
pub const Container = enum { mp4, mkv, webm, mov, mp3, m4a, flac, wav, opus, ogg, aac, jpg, png, webp };
pub const VideoCodec = enum { h264, hevc, vp9, av1 };
pub const AudioCodec = enum { aac, mp3, opus, flac, pcm_s16le, vorbis };
pub const Profile = struct {
    kind: Kind = .video,
    mode: Mode = .source,
    container: Container = .mp4,
    video_codec: VideoCodec = .h264,
    audio_codec: AudioCodec = .aac,
    video_id: []const u8 = "",
    audio_id: []const u8 = "",
    source_url: []const u8 = "",
    max_height: u32 = 0,
    max_fps: u32 = 0,
    height: u32 = 0,
    fps: u32 = 0,
    crf: u32 = 23,
    video_kbps: u32 = 0,
    audio_kbps: u32 = 192,
    audio_vbr: ?u32 = null,
    sample_rate: u32 = 0,
    channels: u32 = 0,
    image_quality: u32 = 90,

    pub fn identity(self: Profile, mem: std.mem.Allocator, key: []const u8) ![]const u8 {
        const descriptor = try std.json.Stringify.valueAlloc(mem, self, .{});
        return std.fmt.allocPrint(mem, "{s}#export-{x}", .{ key, std.hash.Wyhash.hash(0, descriptor) });
    }

    pub fn legacy(self: Profile) asset.Format {
        return if (self.kind != .audio) .video else switch (self.container) {
            .m4a => .m4a,
            .flac => .flac,
            else => .mp3,
        };
    }

    pub fn fromLegacy(format: asset.Format) Profile {
        return switch (format) {
            .video => .{},
            .mp3 => .{ .kind = .audio, .mode = .encode, .container = .mp3, .audio_codec = .mp3 },
            .m4a => .{ .kind = .audio, .mode = .encode, .container = .m4a },
            .flac => .{ .kind = .audio, .mode = .encode, .container = .flac, .audio_codec = .flac },
        };
    }

    pub fn validate(self: Profile, item: asset.Item) !void {
        if ((item.kind == .photo) != (self.kind == .image)) return error.InvalidProfile;
        if (item.kind == .track and self.kind != .audio) return error.InvalidProfile;
        if (item.gallery and self.kind == .audio and self.mode == .source) return error.InvalidProfile;
        if (!validId(self.video_id) or !validId(self.audio_id)) return error.InvalidStream;
        if (self.kind != .video and self.video_id.len > 0) return error.InvalidStream;
        if (self.height > 8640 or self.max_height > 8640 or self.fps > 240 or self.max_fps > 240 or
            self.crf > 63 or self.channels > 8 or self.sample_rate > 192000 or self.audio_kbps > 1536 or
            self.video_kbps > 200000 or self.image_quality < 1 or self.image_quality > 100) return error.InvalidProfile;
        if (self.mode == .source) return;
        const compatible = switch (self.kind) {
            .image => self.mode == .encode and switch (self.container) {
                .jpg, .png, .webp => true,
                else => false,
            },
            .video => switch (self.container) {
                .mp4, .mkv, .webm, .mov => true,
                else => false,
            },
            .audio => switch (self.container) {
                .mp3, .m4a, .flac, .wav, .opus, .ogg, .aac => true,
                else => false,
            },
        };
        if (!compatible) return error.InvalidProfile;
        if (self.mode == .auto and self.kind != .video) return error.InvalidProfile;
        if (self.mode == .remux) return;
        if (self.kind == .audio) {
            const codec: AudioCodec = switch (self.container) {
                .mp3 => .mp3,
                .m4a, .aac => .aac,
                .flac => .flac,
                .wav => .pcm_s16le,
                .opus => .opus,
                .ogg => .vorbis,
                else => unreachable,
            };
            if (self.audio_codec != codec) return error.InvalidProfile;
        }
        if (self.kind == .video) {
            if (self.container == .webm and (self.video_codec != .vp9 and self.video_codec != .av1 or self.audio_codec != .opus and self.audio_codec != .vorbis)) return error.InvalidProfile;
            if ((self.container == .mp4 or self.container == .mov) and
                (self.video_codec != .h264 and self.video_codec != .hevc and self.video_codec != .av1 or self.audio_codec != .aac)) return error.InvalidProfile;
            if (self.crf > 51 and (self.video_codec == .h264 or self.video_codec == .hevc)) return error.InvalidProfile;
        }
        if (self.audio_vbr) |value| if (self.audio_codec != .mp3 or value > 9) return error.InvalidProfile;
    }

    pub fn selector(self: Profile, mem: std.mem.Allocator) ![]const u8 {
        if (self.kind == .audio) return if (self.audio_id.len != 0) self.audio_id else "ba";
        if (self.video_id.len != 0) {
            if (self.audio_id.len == 0) return std.fmt.allocPrint(mem, "{s}[acodec!=none]/{s}+ba", .{ self.video_id, self.video_id });
            return std.fmt.allocPrint(mem, "{s}+{s}", .{ self.video_id, self.audio_id });
        }
        if (self.max_height == 0 and self.max_fps == 0 and self.audio_id.len == 0) return "bv*+ba/b";
        const height = if (self.max_height != 0) try std.fmt.allocPrint(mem, "[height<={d}]", .{self.max_height}) else "";
        const fps = if (self.max_fps != 0) try std.fmt.allocPrint(mem, "[fps<={d}]", .{self.max_fps}) else "";
        if (self.audio_id.len > 0) return std.fmt.allocPrint(mem, "bv{s}{s}+{s}", .{ height, fps, self.audio_id });
        return std.fmt.allocPrint(mem, "bv*{s}{s}+ba/b{s}{s}", .{ height, fps, height, fps });
    }
};

fn validId(id: []const u8) bool {
    if (id.len > 120) return false;
    for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    return true;
}

pub const Stream = struct {
    format_id: []const u8,
    ext: ?[]const u8 = null,
    vcodec: ?[]const u8 = null,
    acodec: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    fps: ?f64 = null,
    dynamic_range: ?[]const u8 = null,
    language: ?[]const u8 = null,
    audio_channels: ?u32 = null,
    abr: ?f64 = null,
    tbr: ?f64 = null,
    filesize: ?u64 = null,
    filesize_approx: ?u64 = null,
};

pub const Capabilities = struct { source_url: []const u8, streams: []const Stream };

pub const ActualStream = struct {
    codec_type: ?[]const u8 = null,
    codec_name: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    avg_frame_rate: ?[]const u8 = null,
    bit_rate: ?[]const u8 = null,
    sample_rate: ?[]const u8 = null,
    channels: ?u32 = null,
    disposition: ?struct { attached_pic: u8 = 0 } = null,
};
pub const Actual = struct {
    streams: []const ActualStream = &.{},
    format: ?struct { format_name: ?[]const u8 = null, size: ?[]const u8 = null, duration: ?[]const u8 = null } = null,
};
