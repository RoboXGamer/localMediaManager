const std = @import("std");
const assets = @import("assets.zig");
const extractors = @import("extractors.zig");
const matcher = @import("matcher.zig");
const postprocess = @import("postprocess.zig");
const router = @import("router.zig");
const storage = @import("store.zig");
const tool = @import("tools.zig");
const profiles = @import("profile.zig");
const export_media = @import("export.zig");
const transfer = @import("transfer.zig");

pub const Download = union(enum) { ok: storage.Record, failed: []const u8 };
pub const Inspection = union(enum) { ok: profiles.Capabilities, failed: []const u8 };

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

    const Match = union(enum) { url: []const u8, failed: []const u8 };

    fn mediaUrl(self: Engine, mem: std.mem.Allocator, item: assets.Item, source: []const u8) !Match {
        const url = item.url orelse source;
        if (!std.mem.startsWith(u8, url, "https://open.spotify.com/")) return .{ .url = url };
        return switch (try matcher.spotify(self.tools, mem, self.store.data, url)) {
            .failed => |message| .{ .failed = message },
            .url => |match| .{ .url = match },
        };
    }

    pub fn inspect(self: Engine, mem: std.mem.Allocator, source: []const u8, item: assets.Item, browser: ?assets.CookieBrowser) !Inspection {
        if (item.gallery or item.kind == .photo) return .{ .ok = .{ .source_url = source, .streams = &.{} } };
        const url = switch (try self.mediaUrl(mem, item, source)) {
            .failed => |message| return .{ .failed = message },
            .url => |value| value,
        };
        const result = try extractors.ytRun(self.tools, mem, url, browser, &.{ "--no-playlist", "--dump-single-json" }, 120);
        if (!tool.succeeded(result)) return .{ .failed = tool.failure(result, "The provider did not return source formats.") };
        const metadata = try std.json.parseFromSliceLeaky(struct { formats: []const profiles.Stream = &.{} }, mem, result.stdout, .{ .ignore_unknown_fields = true });
        return .{ .ok = .{ .source_url = url, .streams = metadata.formats } };
    }

    pub fn acquire(self: Engine, mem: std.mem.Allocator, source: []const u8, item: assets.Item, settings: profiles.Profile, browser: ?assets.CookieBrowser, control: *transfer.Control, download_slot: *std.Io.Semaphore, encode_slot: *std.Io.Semaphore) !Download {
        try settings.validate(item);
        const key = try settings.identity(mem, item.key);
        const name = try storage.stem(mem, item.title, key);
        const folder = try std.fs.path.join(mem, &.{ self.store.downloads, ".partials" });
        try std.Io.Dir.cwd().createDirPath(self.store.io, folder);
        control.report(.waiting_for_download);
        try transfer.takeSlot(download_slot, self.store.io, control);
        var downloading = true;
        defer if (downloading) download_slot.post(self.store.io);
        control.report(.resolving);
        const url = switch (try self.mediaUrl(mem, item, source)) {
            .failed => |message| return .{ .failed = message },
            .url => |value| value,
        };
        if (settings.source_url.len != 0 and !std.mem.eql(u8, settings.source_url, url))
            return .{ .failed = "The resolved source changed. Inspect its formats and select streams again." };
        control.report(.downloading);
        const result = if (item.gallery)
            try self.galleryDownload(mem, url, name, item.index orelse return error.InvalidItem, browser, folder)
        else
            try self.fetchSource(mem, url, name, item.index, settings, browser, folder);
        download_slot.post(self.store.io);
        downloading = false;
        var prepared = switch (result) {
            .failed => |failure| return .{ .failed = failure },
            .ok => |path| path,
        };
        var converted: ?[]const u8 = null;
        defer if (converted) |path| std.Io.Dir.cwd().deleteFile(self.store.io, path) catch {};
        const source_file = prepared;
        const source_info = export_media.probe(self.tools, mem, prepared) catch profiles.Actual{};
        if (settings.mode != .source) {
            control.report(.waiting_for_encoder);
            try transfer.takeSlot(encode_slot, self.store.io, control);
            defer encode_slot.post(self.store.io);
            control.report(.converting);
            const leaf = try std.fmt.allocPrint(mem, "{s}.converted.{s}", .{ name, @tagName(settings.container) });
            const path = try std.fs.path.join(mem, &.{ folder, leaf });
            converted = path;
            var processing = settings;
            if (settings.mode == .auto) processing.mode = if (export_media.canCopyVideo(source_info, settings.container)) .remux else .encode;
            switch (try export_media.convert(self.tools, mem, prepared, path, processing)) {
                .failed => |error_text| return .{ .failed = error_text },
                .ok => prepared = path,
            }
        }
        const extension = std.fs.path.extension(prepared);
        const leaf = try std.fmt.allocPrint(mem, "{s}{s}", .{ name, extension });
        const file = try std.fs.path.join(mem, &.{ self.store.downloads, leaf });
        var tags: postprocess.Outcome = .{};
        const audio_tagging = settings.kind == .audio and settings.mode != .source and
            (std.mem.eql(u8, extension, ".mp3") or std.mem.eql(u8, extension, ".m4a") or std.mem.eql(u8, extension, ".flac"));
        if (audio_tagging) {
            control.report(.waiting_for_encoder);
            try transfer.takeSlot(encode_slot, self.store.io, control);
            defer encode_slot.post(self.store.io);
            control.report(.tagging);
            var tag_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer tag_arena.deinit();
            tags = postprocess.audio(self.tools, tag_arena.allocator(), prepared, item, settings.legacy()) catch .{
                .note = "Media saved. Post-processing could not finish.",
            };
            if (tags.lyrics_path) |path| {
                const sidecar = try std.fmt.allocPrint(mem, "{s}.lrc", .{file[0 .. file.len - extension.len]});
                try std.Io.Dir.renameAbsolute(path, sidecar, self.store.io);
                tags.lyrics_path = sidecar;
            }
        }
        const actual = export_media.probe(self.tools, mem, prepared) catch profiles.Actual{};
        if (control.stopped()) return error.TransferCancelled;
        try std.Io.Dir.renameAbsolute(prepared, file, self.store.io);
        if (!std.mem.eql(u8, prepared, source_file)) std.Io.Dir.cwd().deleteFile(self.store.io, source_file) catch {};
        return .{ .ok = .{
            .key = key,
            .format = settings.legacy(),
            .file = file,
            .title = item.title,
            .byline = item.byline,
            .kind = item.kind,
            .duration = item.duration,
            .lyrics = tags.lyrics_path,
            .note = tags.note,
            .profile = settings,
            .actual = actual,
            .source_info = source_info,
        } };
    }

    fn fetchSource(self: Engine, mem: std.mem.Allocator, url: []const u8, name: []const u8, index: ?u32, settings: profiles.Profile, browser: ?assets.CookieBrowser, folder: []const u8) !FileResult {
        const leaf = try std.fmt.allocPrint(mem, "{s}.%(ext)s", .{name});
        const path = try std.fs.path.join(mem, &.{ folder, leaf });
        const selection: []const []const u8 = if (index) |position|
            &.{ "--playlist-items", try std.fmt.allocPrint(mem, "{d}", .{position}) }
        else
            &.{"--no-playlist"};
        const selector = try settings.selector(mem);
        const args = try std.mem.concat(mem, []const u8, &.{ selection, &.{
            "--continue",          "--no-overwrites",                                                                                                                                         "--newline",           "--progress", "--progress-delta",        "0.5",
            "--progress-template", "download:LMM-PROGRESS\t%(progress.downloaded_bytes)s\t%(progress.total_bytes)s\t%(progress.total_bytes_estimate)s\t%(progress.speed)s\t%(progress.eta)s", "--windows-filenames", "--print",    "after_move:%(filepath)j", "-f",
            selector,              "-o",                                                                                                                                                      path,
        } });
        const result = try extractors.ytRun(self.tools, mem, url, browser, args, 30 * 60);
        if (!tool.succeeded(result)) return .{ .failed = tool.failure(result, "The requested format is unavailable. Inspect the source streams or change the quality limits.") };
        var file: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, "\r ");
            if (line.len < 2 or line[0] != '"') continue;
            file = std.json.parseFromSliceLeaky([]const u8, mem, line, .{}) catch continue;
        }
        const saved = file orelse return .{ .failed = "The downloader did not report a saved source file." };
        try std.Io.Dir.accessAbsolute(self.store.io, saved, .{});
        return .{ .ok = saved };
    }

    const FileResult = union(enum) { ok: []const u8, failed: []const u8 };

    fn galleryDownload(self: Engine, arena: std.mem.Allocator, url: []const u8, name: []const u8, index: u32, browser: ?assets.CookieBrowser, folder: []const u8) !FileResult {
        const selection = try std.fmt.allocPrint(arena, "{d}", .{index});
        const filename = try std.fmt.allocPrint(arena, "{s}.{{extension}}", .{name});
        const result = try extractors.galleryRun(self.tools, arena, url, browser, &.{
            "--range", selection, "--directory", folder, "--filename", filename,
        }, 30 * 60);
        if (!tool.succeeded(result)) return .{ .failed = tool.failure(result, "gallery-dl could not save the selected item.") };
        var dir = try std.Io.Dir.openDirAbsolute(self.store.io, folder, .{ .iterate = true });
        defer dir.close(self.store.io);
        var iterator = dir.iterate();
        while (try iterator.next(self.store.io)) |entry| {
            if (entry.kind != .file) continue;
            const extension = std.fs.path.extension(entry.name);
            if (std.ascii.eqlIgnoreCase(extension, ".part") or extension.len == 0) continue;
            if (std.mem.eql(u8, entry.name[0 .. entry.name.len - extension.len], name)) {
                return .{ .ok = try std.fs.path.join(arena, &.{ folder, entry.name }) };
            }
        }
        return .{ .failed = "gallery-dl did not save the selected item." };
    }
};
