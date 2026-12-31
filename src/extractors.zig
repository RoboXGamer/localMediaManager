const std = @import("std");
const assets = @import("assets.zig");
const router = @import("router.zig");
const profiles = @import("profile.zig");
const tools_mod = @import("tools.zig");
const Tools = tools_mod.Tools;

pub const Resolution = union(enum) { ok: assets.Preview, failed: []const u8 };

fn field(value: std.json.Value, key: []const u8) std.json.Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn string(value: std.json.Value) ?[]const u8 {
    return if (value == .string and value.string.len != 0) value.string else null;
}

fn number(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => null,
    };
}

fn https(url: ?[]const u8) ?[]const u8 {
    const value = url orelse return null;
    return if (std.mem.startsWith(u8, value, "https://")) value else null;
}

fn parse(arena: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

pub fn ytRun(tools: Tools, arena: std.mem.Allocator, url: []const u8, browser: ?assets.CookieBrowser, args: []const []const u8, seconds: i64) !std.process.RunResult {
    const common: []const []const u8 = &.{
        tools.yt_dlp,       "--ignore-config", "--no-plugin-dirs", "--no-warnings",
        "--socket-timeout", "15",              "--retries",        "2",
        "--encoding",       "utf-8",           "--js-runtimes",    "node",
    };
    const cookies: []const []const u8 = if (browser) |name| &.{ "--cookies-from-browser", @tagName(name) } else &.{};
    const argv = try std.mem.concat(arena, []const u8, &.{ common, cookies, args, &.{ "--", url } });
    return tools.run(arena, argv, seconds);
}

pub fn galleryRun(tools: Tools, arena: std.mem.Allocator, url: []const u8, browser: ?assets.CookieBrowser, args: []const []const u8, seconds: i64) !std.process.RunResult {
    const common: []const []const u8 = &.{ tools.gallery_dl, "--config-ignore", "--no-colors", "--http-timeout", "15", "--retries", "1" };
    const cookies: []const []const u8 = if (browser) |name| &.{ "--cookies-from-browser", @tagName(name) } else &.{};
    const argv = try std.mem.concat(arena, []const u8, &.{ common, cookies, args, &.{ "--", url } });
    return tools.run(arena, argv, seconds);
}

fn ytItem(arena: std.mem.Allocator, source: router.Source, metadata: std.json.Value, index: ?u32) !assets.Item {
    const id = string(field(metadata, "id"));
    const direct = if (id) |value| if (source.platform != .instagram) try router.youtubeVideo(arena, source.platform, value) else null else null;
    var thumbnail = https(string(field(metadata, "thumbnail")));
    const candidates = field(metadata, "thumbnails");
    if (thumbnail == null and candidates == .array) {
        for (candidates.array.items) |candidate| {
            if (https(string(field(candidate, "url")))) |url| thumbnail = url;
        }
    }
    const artist = string(field(metadata, "artist"));
    const song = string(field(metadata, "track"));
    const song_metadata: ?assets.Track = if (artist) |name|
        .{ .artist = name, .album = string(field(metadata, "album")), .album_artist = string(field(metadata, "album_artist")), .date = string(field(metadata, "release_date")) }
    else
        null;
    return .{
        .key = if (direct) |url| url else try std.fmt.allocPrint(arena, "{s}#{s}:{d}", .{ source.url, id orelse "", index orelse 0 }),
        .index = if (direct == null) index else null,
        .url = direct,
        .title = song orelse string(field(metadata, "title")) orelse "Untitled media",
        .byline = artist orelse string(field(metadata, "channel")) orelse string(field(metadata, "uploader")),
        .thumbnail = thumbnail,
        .duration = number(field(metadata, "duration")),
        .track = song_metadata,
    };
}

fn youtube(tools: Tools, arena: std.mem.Allocator, source: router.Source, browser: ?assets.CookieBrowser) !Resolution {
    const result = try ytRun(tools, arena, source.url, browser, &.{ "--dump-single-json", "--flat-playlist" }, 120);
    if (!tools_mod.succeeded(result)) return .{ .failed = tools_mod.failure(result, "yt-dlp could not read the link.") };
    const metadata = try parse(arena, result.stdout);
    const entries = field(metadata, "entries");
    var items: std.ArrayList(assets.Item) = .empty;
    var capabilities: ?profiles.Capabilities = null;
    if (entries == .array) {
        for (entries.array.items, 1..) |entry, index| {
            if (entry == .object) try items.append(arena, try ytItem(arena, source, entry, @intCast(index)));
        }
    } else if (metadata == .object) {
        const item = try ytItem(arena, source, metadata, null);
        try items.append(arena, item);
        const formats = field(metadata, "formats");
        if (formats == .array) {
            const streams = std.json.parseFromValueLeaky([]const profiles.Stream, arena, formats, .{ .ignore_unknown_fields = true }) catch &.{};
            if (streams.len != 0) capabilities = .{ .source_url = item.url orelse source.url, .streams = streams };
        }
    }
    if (items.items.len == 0) return .{ .failed = "This link did not expose any available media." };
    return .{ .ok = .{
        .title = string(field(metadata, "title")) orelse "Available media",
        .platform = source.platform,
        .source = source.url,
        .collection = entries == .array,
        .items = items.items,
        .capabilities = capabilities,
    } };
}

fn instagramShare(tools: Tools, arena: std.mem.Allocator, source: router.Source) !?router.Source {
    var current = source;
    // Validate each redirect before making another request or passing a URL to an extractor.
    for (0..4) |_| {
        const result = try tools.run(arena, &.{
            tools.curl, "--disable", "--silent",    "--show-error",    "--max-time", "12",
            "--output", "NUL",       "--write-out", "%{redirect_url}", "--",         current.url,
        }, 15);
        if (!tools_mod.succeeded(result)) return null;
        current = (try router.route(arena, result.stdout)) orelse return null;
        if (current.platform != .instagram) return null;
        if (current.instagram_kind != .share) return current;
    }
    return null;
}

fn instagram(tools: Tools, arena: std.mem.Allocator, source: router.Source, browser: ?assets.CookieBrowser) !Resolution {
    const label = if (source.instagram_kind == .story) "Instagram Story" else "Instagram post";
    const result = try galleryRun(tools, arena, source.url, browser, &.{"--dump-json"}, 90);
    if (!tools_mod.succeeded(result)) return .{ .failed = tools_mod.failure(result, "Instagram did not return the media. If you can view it while signed in, select your browser session.") };
    const root = try parse(arena, result.stdout);
    if (root != .array) return error.InvalidMetadata;
    var items: std.ArrayList(assets.Item) = .empty;
    var last_failure: ?[]const u8 = null;
    for (root.array.items) |record| {
        if (record != .array or record.array.items.len < 2) continue;
        const values = record.array.items;
        if (values[0] == .integer and values[0].integer == -1) {
            last_failure = string(field(values[1], "message"));
            continue;
        }
        if (values.len < 3) continue;
        if (values[0] != .integer or values[0].integer != 3) continue;
        const meta = values[2];
        const index: u32 = @intCast(items.items.len + 1);
        const extension = string(field(meta, "extension")) orelse "";
        const video = std.ascii.eqlIgnoreCase(extension, "mp4") or std.ascii.eqlIgnoreCase(extension, "webm");
        try items.append(arena, .{
            .index = index,
            .key = try std.fmt.allocPrint(arena, "{s}#{d}", .{ source.url, index }),
            .title = try std.fmt.allocPrint(arena, "{s} {d}", .{ if (video) "Video" else "Photo", index }),
            .kind = if (video) .video else .photo,
            .gallery = true,
            .thumbnail = if (video) https(string(field(meta, "thumbnail"))) else https(string(values[1])),
            .byline = string(field(meta, "username")) orelse string(field(field(meta, "user"), "username")),
        });
    }
    if (items.items.len == 0) return .{ .failed = if (last_failure) |failure|
        try std.fmt.allocPrint(arena, "{s} unavailable. Select a browser session if you can view it there. {s}", .{ label, failure })
    else
        "Instagram did not expose any media for this link." };
    return .{ .ok = .{ .title = label, .platform = .instagram, .source = source.url, .collection = items.items.len > 1, .items = items.items } };
}

pub const Song = struct {
    name: []const u8,
    artist: []const u8,
    artists: []const []const u8 = &.{},
    genres: []const []const u8 = &.{},
    album_name: ?[]const u8 = null,
    album_artist: ?[]const u8 = null,
    duration: ?f64 = null,
    date: ?[]const u8 = null,
    track_number: ?u32 = null,
    tracks_count: ?u32 = null,
    disc_number: ?u32 = null,
    disc_count: ?u32 = null,
    isrc: ?[]const u8 = null,
    url: []const u8,
    cover_url: ?[]const u8 = null,
    download_url: ?[]const u8 = null,
    list_name: ?[]const u8 = null,
};

pub const Songs = union(enum) { ok: []const Song, failed: []const u8 };

pub fn spotifySongs(tools: Tools, arena: std.mem.Allocator, location: []const u8, source: []const u8, preload: bool) !Songs {
    const temp_name = try std.fmt.allocPrint(arena, "spot-{x}.spotdl", .{std.Io.Clock.awake.now(tools.io).nanoseconds});
    const temp = try std.fs.path.join(arena, &.{ location, temp_name });
    defer std.Io.Dir.cwd().deleteFile(tools.io, temp) catch {};
    const common: []const []const u8 = &.{ tools.spotdl, "save", source, "--save-file", temp, "--audio", "youtube-music", "--threads", "4" };
    const args = if (preload) try std.mem.concat(arena, []const u8, &.{ common, &.{"--preload"} }) else common;
    const result = try tools.run(arena, args, if (preload) 180 else 120);
    if (!tools_mod.succeeded(result)) return .{ .failed = tools_mod.failure(result, "spotDL could not read Spotify metadata. Check its local Spotify configuration and source access.") };
    const bytes = std.Io.Dir.cwd().readFileAlloc(tools.io, temp, arena, .limited(24 * 1024 * 1024)) catch
        return .{ .failed = "spotDL did not produce Spotify metadata." };
    const songs = try std.json.parseFromSliceLeaky([]const Song, arena, bytes, .{ .ignore_unknown_fields = true });
    if (songs.len == 0) return .{ .failed = "Spotify returned no playable tracks for this link." };
    return .{ .ok = songs };
}

fn spotify(tools: Tools, arena: std.mem.Allocator, location: []const u8, source: router.Source) !Resolution {
    const result = try spotifySongs(tools, arena, location, source.url, false);
    switch (result) {
        .failed => |failure| return .{ .failed = failure },
        .ok => |songs| {
            var items: std.ArrayList(assets.Item) = .empty;
            for (songs) |song| {
                const url = try router.route(arena, song.url) orelse continue;
                if (url.platform != .spotify) continue;
                const byline = if (song.artists.len > 0) try std.mem.join(arena, ", ", song.artists) else song.artist;
                try items.append(arena, .{
                    .key = url.url,
                    .url = url.url,
                    .kind = .track,
                    .title = song.name,
                    .byline = byline,
                    .thumbnail = https(song.cover_url),
                    .duration = song.duration,
                    .track = .{
                        .artist = song.artist,
                        .album = song.album_name,
                        .album_artist = song.album_artist,
                        .genres = song.genres,
                        .date = song.date,
                        .track_number = song.track_number,
                        .track_total = song.tracks_count,
                        .disc_number = song.disc_number,
                        .disc_total = song.disc_count,
                        .isrc = song.isrc,
                    },
                });
            }
            if (items.items.len == 0) return .{ .failed = "Spotify returned no downloadable tracks." };
            return .{ .ok = .{
                .title = songs[0].list_name orelse (if (items.items.len == 1) items.items[0].title else songs[0].album_name orelse "Spotify collection"),
                .platform = .spotify,
                .source = source.url,
                .collection = !std.mem.startsWith(u8, source.url, "https://open.spotify.com/track/"),
                .items = items.items,
            } };
        },
    }
}

pub fn resolve(tools: Tools, arena: std.mem.Allocator, location: []const u8, source: router.Source, browser: ?assets.CookieBrowser) !Resolution {
    switch (source.platform) {
        .spotify => return spotify(tools, arena, location, source),
        .instagram => {
            const target = if (source.instagram_kind == .share)
                (try instagramShare(tools, arena, source)) orelse
                    return .{ .failed = "Instagram did not redirect this share link to a supported post, Reel, or Story. Try its direct link." }
            else
                source;
            const gallery = instagram(tools, arena, target, browser) catch |err| switch (err) {
                error.FileNotFound => {
                    if (target.instagram_kind == .story)
                        return .{ .failed = "Install gallery-dl to open Instagram Stories." };
                    return youtube(tools, arena, target, browser);
                },
                else => return err,
            };
            if (gallery == .ok or target.instagram_kind == .story) return gallery;
            const video = try youtube(tools, arena, target, browser);
            return if (video == .ok) video else gallery;
        },
        else => return youtube(tools, arena, source, browser),
    }
}
