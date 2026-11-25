const std = @import("std");
const assets = @import("assets.zig");
const profiles = @import("profile.zig");

pub const Record = struct {
    key: []const u8,
    format: assets.Format,
    file: []const u8,
    title: []const u8,
    byline: ?[]const u8,
    kind: assets.Kind,
    duration: ?f64,
    lyrics: ?[]const u8 = null,
    note: ?[]const u8 = null,
    profile: ?profiles.Profile = null,
    actual: ?profiles.Actual = null,
    source_info: ?profiles.Actual = null,
};

pub const Playlist = struct {
    title: []const u8,
    url: []const u8,
    format: assets.Format,
    file: []const u8,
    count: usize,
    profile: ?profiles.Profile = null,
};

pub const Library = struct {
    records: []const Record = &.{},
    playlists: []const Playlist = &.{},
};

pub const Store = struct {
    io: std.Io,
    data: []const u8,
    downloads: []const u8,

    pub fn ensure(self: Store) !void {
        try std.Io.Dir.cwd().createDirPath(self.io, self.data);
        try std.Io.Dir.cwd().createDirPath(self.io, self.downloads);
    }

    fn read(self: Store, comptime T: type, arena: std.mem.Allocator, file: []const u8) !T {
        const path = try std.fs.path.join(arena, &.{ self.data, file });
        const contents = try std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(48 * 1024 * 1024));
        return std.json.parseFromSliceLeaky(T, arena, contents, .{ .ignore_unknown_fields = true });
    }

    fn write(self: Store, arena: std.mem.Allocator, file: []const u8, value: anytype) !void {
        try self.ensure();
        const path = try std.fs.path.join(arena, &.{ self.data, file });
        const contents = try std.json.Stringify.valueAlloc(arena, value, .{});
        try atomicWrite(self.io, arena, path, contents);
    }

    pub fn load(self: Store, arena: std.mem.Allocator) !Library {
        return self.read(Library, arena, "library.json") catch |err| switch (err) {
            error.FileNotFound => .{},
            else => return err,
        };
    }

    pub fn save(self: Store, arena: std.mem.Allocator, library: Library) !void {
        try self.write(arena, "library.json", library);
    }

    pub fn live(self: Store, arena: std.mem.Allocator) !Library {
        const folder = std.Io.Dir.openDirAbsolute(self.io, self.downloads, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer folder.close(self.io);
        const saved = try self.load(arena);
        var indexed: std.StringHashMapUnmanaged(Record) = .empty;
        var indexed_playlists: std.StringHashMapUnmanaged(Playlist) = .empty;
        for (saved.records) |record| try indexed.put(arena, record.file, record);
        for (saved.playlists) |playlist_record| try indexed_playlists.put(arena, playlist_record.file, playlist_record);

        var records: std.ArrayList(Record) = .empty;
        var playlists: std.ArrayList(Playlist) = .empty;
        var paths: std.StringHashMapUnmanaged(void) = .empty;
        var walker = try folder.walkSelectively(arena);
        defer {
            while (walker.stack.items.len != 0) walker.leave(self.io);
            walker.deinit();
        }
        while (true) {
            const entry = (walker.next(self.io) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => continue,
                else => return err,
            }) orelse break;
            if (entry.kind == .directory and !std.ascii.eqlIgnoreCase(entry.basename, ".partials")) {
                walker.enter(self.io, entry) catch |err| switch (err) {
                    error.AccessDenied, error.FileNotFound, error.NotDir => {},
                    else => return err,
                };
            }
            if (entry.kind != .file or !std.unicode.utf8ValidateSlice(entry.path)) continue;
            const extension = std.fs.path.extension(entry.basename);
            const path = try std.fs.path.join(arena, &.{ self.downloads, entry.path });
            const indexed_record = indexed.get(path);
            const kind = if (indexed_record) |record| record.kind else fileKind(extension);
            const is_playlist = extensionIs(extension, &.{ ".m3u", ".m3u8" });
            if (kind == null and !is_playlist) continue;
            if (is_playlist) {
                try playlists.append(arena, indexed_playlists.get(path) orelse .{
                    .title = try arena.dupe(u8, std.fs.path.stem(entry.basename)),
                    .url = "",
                    .format = .video,
                    .file = path,
                    .count = 0,
                });
                continue;
            }
            try paths.put(arena, try std.ascii.allocLowerString(arena, path), {});
            var record = indexed_record orelse Record{
                .key = try std.fmt.allocPrint(arena, "local:{s}", .{entry.path}),
                .format = fileFormat(extension),
                .file = path,
                .title = try arena.dupe(u8, std.fs.path.stem(entry.basename)),
                .byline = null,
                .kind = kind.?,
                .duration = null,
            };
            const sidecar = try std.fmt.allocPrint(arena, "{s}.lrc", .{path[0 .. path.len - extension.len]});
            record.lyrics = if (std.Io.Dir.accessAbsolute(self.io, sidecar, .{})) |_| sidecar else |_| null;
            try records.append(arena, record);
        }
        for (playlists.items) |*entry| entry.count = try self.countPlaylist(arena, entry.file, paths);
        return .{ .records = records.items, .playlists = playlists.items };
    }

    fn countPlaylist(self: Store, arena: std.mem.Allocator, file: []const u8, paths: std.StringHashMapUnmanaged(void)) !usize {
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, file, arena, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return 0,
        };
        var lines = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes, '\n');
        var count: usize = 0;
        while (lines.next()) |line| {
            const entry = std.mem.trim(u8, line, " \t\r");
            if (entry.len == 0 or entry[0] == '#' or std.mem.find(u8, entry, "://") != null) continue;
            const resolved = try std.fs.path.resolve(arena, &.{ std.fs.path.dirname(file).?, entry });
            if (paths.contains(try std.ascii.allocLowerString(arena, resolved))) count += 1;
        }
        return count;
    }

    fn previewFile(arena: std.mem.Allocator, source: []const u8, browser: ?assets.CookieBrowser) ![]const u8 {
        const seed = if (browser) |name| @as(u64, @backingInt(name)) + 1 else 0;
        const slot = std.hash.Wyhash.hash(seed, source) % 32;
        return std.fmt.allocPrint(arena, "preview-{d}.json", .{slot});
    }

    const CachedPreview = struct { browser: ?assets.CookieBrowser, preview: assets.Preview };

    pub fn cache(self: Store, arena: std.mem.Allocator, preview: assets.Preview, browser: ?assets.CookieBrowser) !void {
        const file = try previewFile(arena, preview.source, browser);
        try self.write(arena, file, CachedPreview{ .browser = browser, .preview = preview });
    }

    pub fn cached(self: Store, arena: std.mem.Allocator, source: []const u8, browser: ?assets.CookieBrowser) !assets.Preview {
        const file = try previewFile(arena, source, browser);
        const entry = self.read(CachedPreview, arena, file) catch |err| switch (err) {
            error.FileNotFound => return error.PreviewRequired,
            else => return err,
        };
        if (entry.browser != browser or !std.mem.eql(u8, entry.preview.source, source)) return error.PreviewRequired;
        return entry.preview;
    }

    pub fn existing(self: Store, library: Library, key: []const u8, format: assets.Format) ?Record {
        for (library.records) |record| {
            if (record.format != format or !std.mem.eql(u8, record.key, key)) continue;
            std.Io.Dir.accessAbsolute(self.io, record.file, .{}) catch continue;
            return record;
        }
        return null;
    }

    pub fn addRecord(self: Store, arena: std.mem.Allocator, library: *Library, new: Record) !void {
        var records: std.ArrayList(Record) = .empty;
        try records.appendSlice(arena, library.records);
        for (records.items) |*record| {
            if (record.format == new.format and std.mem.eql(u8, record.key, new.key)) {
                record.* = new;
                library.records = records.items;
                return self.save(arena, library.*);
            }
        }
        try records.append(arena, new);
        library.records = records.items;
        try self.save(arena, library.*);
    }

    pub fn playlist(self: Store, arena: std.mem.Allocator, library: *Library, preview: assets.Preview, format: assets.Format, settings: ?profiles.Profile) !Playlist {
        const folder = try std.fs.path.join(arena, &.{ self.downloads, "Playlists" });
        try std.Io.Dir.cwd().createDirPath(self.io, folder);
        const identity = if (settings) |profile| try profile.identity(arena, preview.source) else preview.source;
        const prefix = try stem(arena, preview.title, identity);
        const filename = try std.fmt.allocPrint(arena, "{s}-{s}.m3u8", .{ prefix, @tagName(format) });
        const file = try std.fs.path.join(arena, &.{ folder, filename });
        var output: std.ArrayList(u8) = .empty;
        try output.appendSlice(arena, "#EXTM3U\r\n");
        var count: usize = 0;
        for (preview.items) |item| {
            const record = self.existing(library.*, item.key, item.effectiveFormat(format)) orelse continue;
            const seconds: i64 = if (record.duration) |duration| @intFromFloat(@min(1e12, @max(0, duration))) else -1;
            const title = try cleanTitle(arena, record.title);
            const line = try std.fmt.allocPrint(arena, "#EXTINF:{d},{s}\r\n..\\{s}\r\n", .{ seconds, title, std.fs.path.basename(record.file) });
            try output.appendSlice(arena, line);
            count += 1;
        }
        try atomicWrite(self.io, arena, file, output.items);
        const saved: Playlist = .{ .title = preview.title, .url = preview.source, .format = format, .file = file, .count = count, .profile = settings };
        var playlists: std.ArrayList(Playlist) = .empty;
        try playlists.appendSlice(arena, library.playlists);
        for (playlists.items) |*old| {
            if (old.format == format and std.mem.eql(u8, old.url, saved.url) and std.mem.eql(u8, old.file, saved.file)) {
                old.* = saved;
                library.playlists = playlists.items;
                try self.save(arena, library.*);
                return saved;
            }
        }
        try playlists.append(arena, saved);
        library.playlists = playlists.items;
        try self.save(arena, library.*);
        return saved;
    }

    pub fn playback(self: Store, arena: std.mem.Allocator, record: Record) ![]const u8 {
        const extension = std.fs.path.extension(record.file);
        const stat = try std.Io.Dir.cwd().statFile(self.io, record.file, .{});
        var hash = std.hash.Wyhash.init(0);
        hash.update(record.file);
        hash.update(std.mem.asBytes(&stat.inode));
        hash.update(std.mem.asBytes(&stat.size));
        hash.update(std.mem.asBytes(&stat.mtime.nanoseconds));
        const leaf = try std.fmt.allocPrint(arena, "{x}{s}", .{ hash.final(), extension });
        const dir = try std.fs.path.join(arena, &.{ self.data, "playback" });
        const path = try std.fs.path.join(arena, &.{ dir, leaf });
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(self.io, dir);
        cwd.hardLink(record.file, cwd, path, self.io, .{}) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => try std.Io.Dir.copyFileAbsolute(record.file, path, self.io, .{}),
        };
        return std.fmt.allocPrint(arena, "appdata://playback/{s}", .{leaf});
    }
};

fn extensionIs(extension: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.ascii.eqlIgnoreCase(extension, choice)) return true;
    return false;
}

fn fileKind(extension: []const u8) ?assets.Kind {
    if (extensionIs(extension, &.{ ".mp3", ".m4a", ".aac", ".flac", ".wav", ".ogg", ".opus" })) return .track;
    if (extensionIs(extension, &.{ ".mp4", ".mov", ".webm", ".mkv", ".m4v" })) return .video;
    if (extensionIs(extension, &.{ ".jpg", ".jpeg", ".png", ".webp", ".gif", ".avif", ".bmp" })) return .photo;
    return null;
}

fn fileFormat(extension: []const u8) assets.Format {
    if (std.ascii.eqlIgnoreCase(extension, ".m4a")) return .m4a;
    if (std.ascii.eqlIgnoreCase(extension, ".flac")) return .flac;
    if (std.ascii.eqlIgnoreCase(extension, ".mp3")) return .mp3;
    return .video;
}

pub fn cleanTitle(arena: std.mem.Allocator, title: []const u8) ![]const u8 {
    const max = @min(title.len, 100);
    var length = max;
    while (length < title.len and length > 0 and (title[length] & 0xc0) == 0x80) length -= 1;
    const value = try arena.dupe(u8, title[0..length]);
    for (value) |*byte| {
        if (byte.* < 32 or std.mem.findScalar(u8, "<>:\"/\\|?*%{}#", byte.*) != null) byte.* = '_';
    }
    const trimmed = std.mem.trim(u8, value, " .");
    return if (trimmed.len == 0) "media" else trimmed;
}

pub fn stem(arena: std.mem.Allocator, title: []const u8, key: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} [{x}]", .{ try cleanTitle(arena, title), std.hash.Wyhash.hash(0, key) });
}

pub fn atomicWrite(io: std.Io, arena: std.mem.Allocator, path: []const u8, contents: []const u8) !void {
    const temporary = try std.fmt.allocPrint(arena, "{s}.{x}.tmp", .{ path, std.Io.Clock.awake.now(io).nanoseconds });
    defer std.Io.Dir.cwd().deleteFile(io, temporary) catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = temporary, .data = contents });
    try std.Io.Dir.renameAbsolute(temporary, path, io);
}
