const std = @import("std");
const assets = @import("assets.zig");
const storage = @import("store.zig");
const router = @import("router.zig");
const profiles = @import("profile.zig");
const queue = @import("queue.zig");
const downloader = @import("downloader.zig");
pub const Reply = struct {
    id: u32,
    engine_pid: ?u32 = null,
    preview: ?assets.Preview = null,
    library: ?storage.Library = null,
    playback: ?Playback = null,
    queue_state: ?queue.Snapshot = null,
    capabilities: ?profiles.Capabilities = null,
    added: ?usize = null,
    job_ids: []const u64 = &.{},
    destination: ?[]const u8 = null,
    failure: ?[]const u8 = null,
};
const Playback = struct { url: []const u8, lyrics: ?[]const u8 };

pub const Application = struct {
    engine: downloader.Engine,
    scheduler: queue.Scheduler = undefined,

    pub fn execute(self: *Application, request: assets.Request, mem: std.mem.Allocator) Reply {
        return self.perform(request, mem) catch |err| .{
            .id = request.id,
            .failure = switch (err) {
                error.FileNotFound => "A required provider tool was not found. Install yt-dlp, gallery-dl or spotDL.",
                error.Timeout => "The provider request timed out.",
                error.PreviewRequired => "Preview the source link again before downloading.",
                error.RequestIdConflict => "This request ID was already used with different arguments.",
                error.InvalidRequestId => "Request IDs must contain 1 to 128 bytes.",
                error.InvalidProfile, error.InvalidStream => "The selected output profile or streams are incompatible.",
                error.JobAlreadyStarted => "This action requires a waiting or failed job.",
                error.NotPlaylist => "Sync requires a supported playlist or album.",
                else => @errorName(err),
            },
        };
    }

    fn accepted(self: *Application, request: assets.Request, result: queue.Enqueued, mem: std.mem.Allocator) !Reply {
        return .{ .id = request.id, .added = result.added, .job_ids = result.job_ids, .queue_state = try self.scheduler.snapshot(mem) };
    }
    pub fn perform(self: *Application, request: assets.Request, mem: std.mem.Allocator) !Reply {
        const id = request.id;
        const store = self.engine.store;
        switch (request.action) {
            .queue_snapshot => return .{ .id = id, .queue_state = try self.scheduler.snapshot(mem) },
            .queue_toggle, .queue_pause, .queue_resume, .queue_profile, .job_cancel, .job_retry, .job_reorder, .job_remove_history => {
                try self.scheduler.command(mem, request);
                return .{ .id = id, .queue_state = try self.scheduler.snapshot(mem) };
            },
            else => {},
        }
        if (request.action == .add or request.action == .enqueue or request.action == .sync) {
            if (try queue.submission(try self.scheduler.snapshot(mem), request)) |saved|
                return self.accepted(request, saved, mem);
        }
        if (request.action == .library) {
            return .{ .id = id, .library = try store.live(mem), .destination = store.downloads };
        }
        if (request.action == .playback) {
            const library = try store.live(mem);
            const record = store.existing(library, request.key, request.format) orelse
                return .{ .id = id, .failure = "This file is missing from the download folder." };
            const lyrics = if (record.lyrics) |file|
                std.Io.Dir.cwd().readFileAlloc(store.io, file, mem, .limited(512 * 1024)) catch null
            else
                null;
            return .{ .id = id, .playback = .{ .url = try store.playback(mem, record), .lyrics = lyrics } };
        }
        if (request.action == .inspect and request.job != 0) {
            const state = try self.scheduler.snapshot(mem);
            const saved = for (state.jobs) |item| {
                if (item.id == request.job) break item;
            } else return error.InvalidItem;
            return switch (try self.engine.inspect(mem, saved.source, saved.item, request.browser)) {
                .failed => |failure| .{ .id = id, .failure = failure },
                .ok => |capabilities| .{ .id = id, .capabilities = capabilities },
            };
        }
        const source = try router.route(mem, request.url) orelse return .{
            .id = id,
            .failure = "Paste a YouTube, YouTube Music, Spotify, or Instagram media link.",
        };
        if (request.action == .enqueue or request.action == .inspect) {
            const current = try store.cached(mem, source.url, request.browser);
            if (request.action == .enqueue) return self.accepted(request, try self.scheduler.enqueue(mem, request, current), mem);
            const item = for (current.items) |item| {
                if (std.mem.eql(u8, item.key, request.key)) break item;
            } else return error.InvalidItem;
            if (current.capabilities) |capabilities| return .{ .id = id, .capabilities = capabilities };
            return switch (try self.engine.inspect(mem, source.url, item, request.browser)) {
                .failed => |failure| .{ .id = id, .failure = failure },
                .ok => |capabilities| .{ .id = id, .capabilities = capabilities },
            };
        }
        const resolved = self.engine.resolve(mem, source, request.browser) catch |err| switch (err) {
            error.FileNotFound => return .{
                .id = id,
                .failure = if (source.platform == .spotify)
                    "spotDL was not found. Install spotDL locally and reopen the app."
                else
                    "yt-dlp was not found. Install yt-dlp locally and reopen the app.",
            },
            else => return err,
        };
        const preview = switch (resolved) {
            .failed => |failure| return .{ .id = id, .failure = failure },
            .ok => |value| value,
        };
        if (request.action == .resolve) {
            try store.cache(mem, preview, request.browser);
            return .{ .id = id, .preview = preview };
        }
        return self.accepted(request, try self.scheduler.enqueue(mem, request, preview), mem);
    }
};
