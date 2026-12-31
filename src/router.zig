const std = @import("std");
const Platform = @import("assets.zig").Platform;

pub const Source = struct {
    platform: Platform,
    url: []const u8,
    instagram_kind: enum { post, share, story } = .post,
};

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
    const detail = segments.next();
    if (segments.next() != null) return null;
    const eq = std.ascii.eqlIgnoreCase;

    if (eq(host, "instagram.com") or eq(host, "www.instagram.com")) {
        if (eq(kind, "stories")) {
            if (id.len == 0 or id.len > 30 or std.mem.findNone(u8, id, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.") != null or
                std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return null;
            if (detail) |media_id| {
                if (media_id.len > 20 or std.mem.findNone(u8, media_id, "0123456789") != null) return null;
                return .{ .platform = .instagram, .instagram_kind = .story, .url = try std.fmt.allocPrint(arena, "https://www.instagram.com/stories/{s}/{s}/", .{ id, media_id }) };
            }
            if (eq(id, "highlights")) return null;
            return .{ .platform = .instagram, .instagram_kind = .story, .url = try std.fmt.allocPrint(arena, "https://www.instagram.com/stories/{s}/", .{id}) };
        }
        if (eq(kind, "share")) {
            if (!safeId(id)) return null;
            const suffix = if (detail) |token| suffix: {
                if ((!eq(id, "p") and !eq(id, "reel") and !eq(id, "reels") and !eq(id, "tv")) or !safeId(token)) return null;
                break :suffix try std.fmt.allocPrint(arena, "{s}/{s}", .{ id, token });
            } else id;
            return .{ .platform = .instagram, .instagram_kind = .share, .url = try std.fmt.allocPrint(arena, "https://www.instagram.com/share/{s}", .{suffix}) };
        }
        if (detail != null or (!eq(kind, "p") and !eq(kind, "reel") and !eq(kind, "reels") and !eq(kind, "tv")) or !safeId(id)) return null;
        const media = if (eq(kind, "reels")) "reel" else kind;
        return .{ .platform = .instagram, .url = try std.fmt.allocPrint(arena, "https://www.instagram.com/{s}/{s}/", .{ media, id }) };
    }
    if (detail != null) return null;

    if (eq(host, "open.spotify.com")) {
        if ((!eq(kind, "track") and !eq(kind, "album") and !eq(kind, "playlist")) or !safeId(id)) return null;
        return .{ .platform = .spotify, .url = try std.fmt.allocPrint(arena, "https://open.spotify.com/{s}/{s}", .{ kind, id }) };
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

test "Instagram share and Story routes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const share = (try route(mem, "https://www.instagram.com/share/Example?igsh=abc")).?;
    try std.testing.expectEqual(.share, share.instagram_kind);
    try std.testing.expectEqualStrings("https://www.instagram.com/share/Example", share.url);
    const reel_share = (try route(mem, "https://instagram.com/share/reel/Example/")).?;
    try std.testing.expectEqualStrings("https://www.instagram.com/share/reel/Example", reel_share.url);
    const story = (try route(mem, "https://instagram.com/stories/example.user/12345?evlk=abc")).?;
    try std.testing.expectEqual(.story, story.instagram_kind);
    try std.testing.expectEqualStrings("https://www.instagram.com/stories/example.user/12345/", story.url);
    try std.testing.expect((try route(mem, "https://instagram.com/stories/example.user/not-numeric")) == null);
    try std.testing.expect((try route(mem, "https://example.com/stories/example.user/12345")) == null);
    const reel = (try route(mem, "https://instagram.com/reels/Example")).?;
    try std.testing.expectEqualStrings("https://www.instagram.com/reel/Example/", reel.url);
}
