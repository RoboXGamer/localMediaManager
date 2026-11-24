const std = @import("std");
const assets = @import("assets.zig");
const tool = @import("tools.zig");
const store = @import("store.zig");

const Lyrics = struct {
    syncedLyrics: ?[]const u8 = null,
    plainLyrics: ?[]const u8 = null,
};
pub const Outcome = struct { lyrics_path: ?[]const u8 = null, note: ?[]const u8 = null };

fn lookup(tools: tool.Tools, arena: std.mem.Allocator, item: assets.Item, track: assets.Track) !Lyrics {
    const duration = item.duration orelse return .{};
    const title = try std.fmt.allocPrint(arena, "track_name={s}", .{item.title});
    const artist = try std.fmt.allocPrint(arena, "artist_name={s}", .{track.artist});
    const seconds = try std.fmt.allocPrint(arena, "duration={d:.0}", .{duration});
    const base: []const []const u8 = &.{
        tools.curl,     "--silent",              "--show-error",     "--fail", "--max-time",       "12",   "--get",
        "--user-agent", "LocalMediaManager/0.2", "--data-urlencode", title,    "--data-urlencode", artist, "--data-urlencode",
        seconds,
    };
    const album = if (track.album) |name| try std.fmt.allocPrint(arena, "album_name={s}", .{name}) else null;
    const album_arg: []const []const u8 = if (album) |value| &.{ "--data-urlencode", value } else &.{};
    const argv = try std.mem.concat(arena, []const u8, &.{ base, album_arg, &.{"https://lrclib.net/api/get"} });
    const reply = try tools.run(arena, argv, 15);
    if (!tool.succeeded(reply)) return .{};
    return std.json.parseFromSliceLeaky(Lyrics, arena, reply.stdout, .{ .ignore_unknown_fields = true });
}

fn artwork(tools: tool.Tools, arena: std.mem.Allocator, url: ?[]const u8, raw: []const u8, square: []const u8) !bool {
    const source = url orelse return false;
    const fetched = try tools.run(arena, &.{
        tools.curl,      "--silent", "--show-error", "--fail", "--location",     "--proto",  "=https",
        "--proto-redir", "=https",   "--max-time",   "15",     "--max-filesize", "12000000", "--output",
        raw,             "--",       source,
    }, 18);
    if (!tool.succeeded(fetched)) return false;
    const crop = try tools.run(arena, &.{
        tools.ffmpeg, "-nostdin",                                       "-hide_banner", "-loglevel", "error", "-y", "-i", raw,
        "-vf",        "crop=min(iw\\,ih):min(iw\\,ih),scale=1000:1000", "-frames:v",    "1",         square,
    }, 30);
    return tool.succeeded(crop);
}

fn tag(arena: std.mem.Allocator, args: *std.ArrayList([]const u8), key: []const u8, value: ?[]const u8) !void {
    if (value) |text| {
        if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null) return;
        try args.appendSlice(arena, &.{ "-metadata", try std.fmt.allocPrint(arena, "{s}={s}", .{ key, text }) });
    }
}

fn position(arena: std.mem.Allocator, number: ?u32, total: ?u32) !?[]const u8 {
    const n = number orelse return null;
    return if (total) |size|
        try std.fmt.allocPrint(arena, "{d}/{d}", .{ n, size })
    else
        try std.fmt.allocPrint(arena, "{d}", .{n});
}

pub fn audio(tools: tool.Tools, arena: std.mem.Allocator, file: []const u8, item: assets.Item, format: assets.Format) !Outcome {
    const ext = std.fs.path.extension(file);
    const base = file[0 .. file.len - ext.len];
    const raw = try std.fmt.allocPrint(arena, "{s}.artwork.tmp", .{base});
    const square = try std.fmt.allocPrint(arena, "{s}.cover.tmp.jpg", .{base});
    const tagged = try std.fmt.allocPrint(arena, "{s}.tagged.tmp{s}", .{ base, ext });
    const cwd = std.Io.Dir.cwd();
    defer cwd.deleteFile(tools.io, raw) catch {};
    defer cwd.deleteFile(tools.io, square) catch {};
    defer cwd.deleteFile(tools.io, tagged) catch {};

    const track = item.track orelse assets.Track{ .artist = item.byline orelse "" };
    const lyrics = if (track.artist.len != 0) lookup(tools, arena, item, track) catch Lyrics{} else Lyrics{};
    var outcome: Outcome = .{};
    if (lyrics.syncedLyrics) |synced| {
        const path = try std.fmt.allocPrint(arena, "{s}.lrc", .{base});
        if (store.atomicWrite(tools.io, arena, path, synced)) |_| {
            outcome.lyrics_path = path;
        } else |_| {
            outcome.note = "Could not write the LRC sidecar.";
        }
    }
    const has_cover = artwork(tools, arena, item.thumbnail, raw, square) catch false;
    if (item.thumbnail != null and !has_cover) outcome.note = "Cover art could not be fetched or cropped.";
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", file });
    if (has_cover) try args.appendSlice(arena, &.{ "-i", square });
    try args.appendSlice(arena, &.{ "-map", "0:a:0", "-c:a", "copy", "-map_metadata", "-1" });
    if (has_cover) {
        try args.appendSlice(arena, &.{ "-map", "1:v:0", "-c:v", "mjpeg", "-disposition:v:0", "attached_pic" });
    }
    if (format == .mp3) try args.appendSlice(arena, &.{ "-id3v2_version", "4" });
    try tag(arena, &args, "title", item.title);
    try tag(arena, &args, "artist", item.byline orelse track.artist);
    try tag(arena, &args, "album", track.album);
    try tag(arena, &args, "album_artist", track.album_artist);
    try tag(arena, &args, "date", track.date);
    try tag(arena, &args, "genre", try std.mem.join(arena, "; ", track.genres));
    try tag(arena, &args, "track", try position(arena, track.track_number, track.track_total));
    try tag(arena, &args, "disc", try position(arena, track.disc_number, track.disc_total));
    try tag(arena, &args, "ISRC", track.isrc);
    try tag(arena, &args, "lyrics", lyrics.plainLyrics orelse lyrics.syncedLyrics);
    if (format == .flac) try tag(arena, &args, "SYNCEDLYRICS", lyrics.syncedLyrics);
    try args.append(arena, tagged);
    const result = try tools.run(arena, args.items, 120);
    if (!tool.succeeded(result)) {
        outcome.note = "Media saved, but FFmpeg could not embed tags or artwork.";
        return outcome;
    }
    if (format == .mp3) {
        if (lyrics.syncedLyrics) |synced| embedSylt(tools.io, arena, tagged, synced) catch {
            outcome.note = "Synced lyrics are available in the companion LRC file.";
        };
    }
    try std.Io.Dir.renameAbsolute(tagged, file, tools.io);
    return outcome;
}

const Line = struct { time: u32, text: []const u8 };

fn parseTime(value: []const u8) ?u32 {
    const colon = std.mem.findScalar(u8, value, ':') orelse return null;
    const minutes = std.fmt.parseInt(u32, value[0..colon], 10) catch return null;
    const seconds = std.fmt.parseFloat(f64, value[colon + 1 ..]) catch return null;
    if (minutes > 10000 or !std.math.isFinite(seconds) or seconds < 0 or seconds >= 60) return null;
    return minutes * 60_000 + @as(u32, @intFromFloat(@round(seconds * 1000)));
}

fn syncsafe(buffer: []u8, value: u32) void {
    buffer[0] = @intCast((value >> 21) & 127);
    buffer[1] = @intCast((value >> 14) & 127);
    buffer[2] = @intCast((value >> 7) & 127);
    buffer[3] = @intCast(value & 127);
}

fn embedSylt(io: std.Io, arena: std.mem.Allocator, file: []const u8, synced: []const u8) !void {
    var lines: std.ArrayList(Line) = .empty;
    var rows = std.mem.splitScalar(u8, synced, '\n');
    while (rows.next()) |row| {
        var remaining = std.mem.trim(u8, row, "\r");
        var times: std.ArrayList(u32) = .empty;
        while (remaining.len > 0 and remaining[0] == '[') {
            const end = std.mem.findScalar(u8, remaining, ']') orelse break;
            const time = parseTime(remaining[1..end]) orelse break;
            try times.append(arena, time);
            remaining = remaining[end + 1 ..];
        }
        if (std.mem.findScalar(u8, remaining, 0) != null) continue;
        for (times.items) |time| try lines.append(arena, .{ .time = time, .text = remaining });
    }
    if (lines.items.len == 0) return error.NoTimedLyrics;
    std.mem.sort(Line, lines.items, {}, struct {
        fn less(_: void, a: Line, b: Line) bool {
            return a.time < b.time;
        }
    }.less);
    const input = try std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(256 * 1024 * 1024));
    if (input.len < 10 or !std.mem.eql(u8, input[0..3], "ID3") or input[3] != 4 or input[5] != 0) return error.InvalidId3;
    var old_size: u32 = 0;
    for (input[6..10]) |byte| {
        if (byte > 127) return error.InvalidId3;
        old_size = (old_size << 7) | byte;
    }
    if (old_size > input.len - 10) return error.InvalidId3;
    var lyrics: std.ArrayList(u8) = .empty;
    // ID3v2.4 UTF-8, unknown language, milliseconds, lyric content, empty descriptor.
    try lyrics.appendSlice(arena, &.{ 3, 'u', 'n', 'd', 2, 1, 0 });
    for (lines.items) |line| {
        try lyrics.appendSlice(arena, line.text);
        try lyrics.append(arena, 0);
        var time: [4]u8 = undefined;
        std.mem.writeInt(u32, &time, line.time, .big);
        try lyrics.appendSlice(arena, &time);
    }
    var header = input[0..10].*;
    var frame = "SYLT\x00\x00\x00\x00\x00\x00".*;
    syncsafe(frame[4..8], @intCast(lyrics.items.len));
    syncsafe(header[6..10], old_size + @as(u32, @intCast(frame.len + lyrics.items.len)));
    const output = try std.mem.concat(arena, u8, &.{ &header, &frame, lyrics.items, input[10..] });
    try store.atomicWrite(io, arena, file, output);
}
