const std = @import("std");
const Platform = @import("assets.zig").Platform;

pub const Source = struct { platform: Platform, url: []const u8 };

fn safeId(id: []const u8) bool {
    if (id.len == 0 or id.len > 120) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn component(value: std.Uri.Component) []const u8 {
    return switch (value) {
        inline else => |text| text,
    };
}

fn param(uri: std.Uri, key: []const u8) ?[]const u8 {
    var pieces = std.mem.splitScalar(u8, component(uri.query orelse return null), '&');
    while (pieces.next()) |piece| {
        const delimiter = std.mem.findScalar(u8, piece, '=') orelse continue;
        const id = piece[delimiter + 1 ..];
        if (std.mem.eql(u8, piece[0..delimiter], key) and safeId(id)) return id;
    }
    return null;
}

pub fn youtubeVideo(arena: std.mem.Allocator, platform: Platform, id: []const u8) !?[]const u8 {
    if (id.len != 11 or !safeId(id)) return null;
    const host = if (platform == .youtube_music) "music.youtube.com" else "www.youtube.com";
    return try std.fmt.allocPrint(arena, "https://{s}/watch?v={s}", .{ host, id });
}

pub fn route(arena: std.mem.Allocator, url: []const u8) !?Source {
    if (url.len > 4096 or std.mem.findAny(u8, url, "\\ \t\r\n\x00") != null) return null;
    const uri = std.Uri.parse(url) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null or uri.password != null or uri.port != null) return null;
    const host = component(uri.host orelse return null);
    const path = component(uri.path);
    if (!std.mem.startsWith(u8, path, "/")) return null;
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    const kind = segments.next() orelse return null;
    const id = segments.next() orelse "";
    if (segments.next() != null) return null;
    const eq = std.ascii.eqlIgnoreCase;

    if (eq(host, "open.spotify.com")) {
        if ((!eq(kind, "track") and !eq(kind, "album") and !eq(kind, "playlist")) or !safeId(id)) return null;
        return .{ .platform = .spotify, .url = try std.fmt.allocPrint(arena, "https://open.spotify.com/{s}/{s}", .{ kind, id }) };
    }
    if (eq(host, "instagram.com") or eq(host, "www.instagram.com")) {
        if ((!eq(kind, "p") and !eq(kind, "reel") and !eq(kind, "reels") and !eq(kind, "tv")) or !safeId(id)) return null;
        const media = if (eq(kind, "reels")) "reel" else kind;
        return .{ .platform = .instagram, .url = try std.fmt.allocPrint(arena, "https://www.instagram.com/{s}/{s}/", .{ media, id }) };
    }
    const platform: Platform = if (eq(host, "music.youtube.com")) .youtube_music else .youtube;
    if (eq(host, "youtu.be") and id.len == 0) return .{
        .platform = platform,
        .url = (try youtubeVideo(arena, platform, kind)) orelse return null,
    };
    if (platform != .youtube_music and !eq(host, "youtube.com") and !eq(host, "www.youtube.com") and !eq(host, "m.youtube.com")) return null;
    const youtube = if (platform == .youtube_music) "music.youtube.com" else "www.youtube.com";
    if (eq(kind, "playlist") or eq(kind, "watch")) {
        if (id.len != 0) return null;
        if (param(uri, "list")) |playlist| return .{
            .platform = platform,
            .url = try std.fmt.allocPrint(arena, "https://{s}/playlist?list={s}", .{ youtube, playlist }),
        };
        if (!eq(kind, "watch")) return null;
        return .{
            .platform = platform,
            .url = (try youtubeVideo(arena, platform, param(uri, "v") orelse return null)) orelse return null,
        };
    }
    if (eq(kind, "shorts") or eq(kind, "live")) return .{
        .platform = platform,
        .url = (try youtubeVideo(arena, platform, id)) orelse return null,
    };
    if (platform == .youtube_music and eq(kind, "browse") and safeId(id)) return .{
        .platform = platform,
        .url = try std.fmt.allocPrint(arena, "https://music.youtube.com/browse/{s}", .{id}),
    };
    return null;
}
