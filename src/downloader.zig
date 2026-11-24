const std = @import("std");
const assets = @import("assets.zig");
const extractors = @import("extractors.zig");
const matcher = @import("matcher.zig");
const postprocess = @import("postprocess.zig");
const router = @import("router.zig");
const storage = @import("store.zig");
const tool = @import("tools.zig");

pub const Download = union(enum) { ok: storage.Record, failed: []const u8 };

pub const Engine = struct {
    tools: tool.Tools,
    store: storage.Store,

    pub fn init(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, downloads: []const u8, data: []const u8) !Engine {
        return .{
            .tools = try .init(io, arena, env),
            .store = .{
                .io = io,
                .data = data,
                .downloads = try std.fs.path.join(arena, &.{ downloads, "Local Media Manager" }),
            },
        };
    }

    pub fn duplicate(self: Engine, arena: std.mem.Allocator) !Engine {
        var result = self;
        result.tools = try self.tools.duplicate(arena);
        result.store.data = try arena.dupe(u8, self.store.data);
        result.store.downloads = try arena.dupe(u8, self.store.downloads);
        return result;
    }

    pub fn resolve(self: Engine, arena: std.mem.Allocator, source: router.Source, browser: ?assets.CookieBrowser) !extractors.Resolution {
        try self.store.ensure();
        return extractors.resolve(self.tools, arena, self.store.data, source, browser);
    }

    pub fn download(
        self: Engine,
        arena: std.mem.Allocator,
        library: *storage.Library,
        source: []const u8,
        item: assets.Item,
        format: assets.Format,
        browser: ?assets.CookieBrowser,
    ) !Download {
        const output_format = item.effectiveFormat(format);
        if (self.store.existing(library.*, item.key, output_format)) |record| return .{ .ok = record };
        try self.store.ensure();
        const name = try storage.stem(arena, item.title, item.key);
        var media_url = item.url orelse source;
        if (std.mem.startsWith(u8, media_url, "https://open.spotify.com/")) {
            switch (try matcher.spotify(self.tools, arena, self.store.data, media_url)) {
                .failed => |failure| return .{ .failed = failure },
                .url => |url| media_url = url,
            }
        }

        const result = if (item.gallery)
            try self.galleryDownload(arena, media_url, name, item.index orelse return error.InvalidItem, browser)
        else
            try self.ytDownload(arena, media_url, name, item.index, output_format, browser);
        const file = switch (result) {
            .failed => |failure| return .{ .failed = failure },
            .ok => |file| file,
        };
        var tag_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer tag_arena.deinit();
        const tags = if (output_format != .video)
            postprocess.audio(self.tools, tag_arena.allocator(), file, item, output_format) catch postprocess.Outcome{ .note = "Media saved. Post-processing could not finish." }
        else
            postprocess.Outcome{};
        const new: storage.Record = .{
            .key = item.key,
            .format = output_format,
            .file = file,
            .title = item.title,
            .byline = item.byline,
            .kind = item.kind,
            .duration = item.duration,
            .lyrics = if (tags.lyrics_path) |path| try arena.dupe(u8, path) else null,
            .note = tags.note,
        };
        try self.store.addRecord(arena, library, new);
        return .{ .ok = new };
    }

    const FileResult = union(enum) { ok: []const u8, failed: []const u8 };

    fn ytDownload(self: Engine, arena: std.mem.Allocator, url: []const u8, name: []const u8, index: ?u32, format: assets.Format, browser: ?assets.CookieBrowser) !FileResult {
        const filename = try std.fmt.allocPrint(arena, "{s}.%(ext)s", .{name});
        const output = try std.fs.path.join(arena, &.{ self.store.downloads, filename });
        const select: []const []const u8 = if (index) |position|
            &.{ "--playlist-items", try std.fmt.allocPrint(arena, "{d}", .{position}) }
        else
            &.{"--no-playlist"};
        const convert: []const []const u8 = if (format == .video)
            &.{ "--format", "bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b" }
        else
            &.{ "--format", "ba/b", "-x", "--audio-format", @tagName(format) };
        const args = try std.mem.concat(arena, []const u8, &.{
            &.{ "--no-overwrites", "--no-progress", "--windows-filenames", "--print", "after_move:%(filepath)j", "-o", output },
            select,
            convert,
        });
        const result = try extractors.ytRun(self.tools, arena, url, browser, args, 30 * 60);
        if (!tool.succeeded(result)) return .{ .failed = tool.failure(result, "yt-dlp could not save the media.") };
        const line = std.mem.trim(u8, result.stdout, " \r\n");
        if (line.len == 0) return .{ .failed = "yt-dlp reported completion without a saved file." };
        const path = try std.json.parseFromSliceLeaky([]const u8, arena, line, .{});
        try std.Io.Dir.accessAbsolute(self.store.io, path, .{});
        return .{ .ok = path };
    }

    fn galleryDownload(self: Engine, arena: std.mem.Allocator, url: []const u8, name: []const u8, index: u32, browser: ?assets.CookieBrowser) !FileResult {
        const selection = try std.fmt.allocPrint(arena, "{d}", .{index});
        const filename = try std.fmt.allocPrint(arena, "{s}.{{extension}}", .{name});
        const result = try extractors.galleryRun(self.tools, arena, url, browser, &.{
            "--range", selection, "--directory", self.store.downloads, "--filename", filename,
        }, 30 * 60);
        if (!tool.succeeded(result)) return .{ .failed = tool.failure(result, "gallery-dl could not save the selected item.") };
        var dir = try std.Io.Dir.openDirAbsolute(self.store.io, self.store.downloads, .{ .iterate = true });
        defer dir.close(self.store.io);
        var iterator = dir.iterate();
        while (try iterator.next(self.store.io)) |entry| {
            if (entry.kind != .file) continue;
            const extension = std.fs.path.extension(entry.name);
            if (std.ascii.eqlIgnoreCase(extension, ".part") or extension.len == 0) continue;
            if (std.mem.eql(u8, entry.name[0 .. entry.name.len - extension.len], name)) {
                return .{ .ok = try std.fs.path.join(arena, &.{ self.store.downloads, entry.name }) };
            }
        }
        return .{ .failed = "gallery-dl did not save the selected item." };
    }
};
