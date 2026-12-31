const std = @import("std");
const assets = @import("assets.zig");
const Database = @import("queue_db.zig").Database;
const Engine = @import("downloader.zig").Engine;
const Download = @import("downloader.zig").Download;
const profiles = @import("profile.zig");
const storage = @import("store.zig");
const transfer = @import("transfer.zig");

pub const State = enum { queued, running, completed, failed, cancelled, interrupted };

pub const Job = struct {
    id: u64,
    batch: ?u64 = null,
    order: u64,
    source: []const u8,
    platform: assets.Platform,
    item: assets.Item,
    settings: profiles.Profile,
    browser: ?assets.CookieBrowser = null,
    state: State = .queued,
    history_removed: bool = false,
    progress: ?transfer.Progress = null,
    error_text: ?[]const u8 = null,
    record: ?storage.Record = null,
};

const Batch = struct {
    id: u64,
    source: []const u8,
    title: []const u8,
    platform: assets.Platform,
    settings: profiles.Profile,
    playlist: ?storage.Playlist = null,
    error_text: ?[]const u8 = null,
};

pub const Snapshot = struct {
    revision: u64 = 0,
    next_id: u64 = 2,
    paused: bool = false,
    default_profile: ?profiles.Profile = null,
    jobs: []Job = &.{},
    batches: []Batch = &.{},
    submissions: []Submission = &.{},
};

pub const Enqueued = struct { added: usize, job_ids: []const u64 };
pub const Submission = struct { token: []const u8, fingerprint: u64, result: Enqueued };

fn fingerprint(request: assets.Request) !u64 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var normalized = request;
    normalized.id = 0;
    normalized.token = null;
    return std.hash.Wyhash.hash(0, try std.json.Stringify.valueAlloc(arena.allocator(), normalized, .{}));
}

pub fn submission(state: Snapshot, request: assets.Request) !?Enqueued {
    const token = request.token orelse return null;
    if (token.len == 0 or token.len > 128) return error.InvalidRequestId;
    for (state.submissions) |saved| if (eq(saved.token, token)) {
        if (saved.fingerprint != try fingerprint(request)) return error.RequestIdConflict;
        return saved.result;
    };
    return null;
}

const Active = struct {
    id: u64 = 0,
    control: ?*transfer.Control = null,
    progress: ?transfer.Progress = null,
    intent: enum { none, pause, cancel } = .none,
};
const Context = struct { scheduler: *Scheduler, slot: usize };

pub const Scheduler = struct {
    db: Database,
    engine: Engine,
    lock_file: std.Io.File,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    network: std.Io.Semaphore = .{ .permits = 2 },
    encode: std.Io.Semaphore = .{ .permits = 1 },
    closing: std.atomic.Value(bool) = .init(false),
    active: [3]Active = @splat(.{}),
    threads: [3]?std.Thread = @splat(null),

    pub fn init(self: *Scheduler, engine: Engine) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const mem = arena.allocator();
        try engine.store.ensure();
        const lock_path = try std.fs.path.join(mem, &.{ engine.store.data, "queue.lock" });
        const file = try std.Io.Dir.cwd().createFile(engine.store.io, lock_path, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
        errdefer file.close(engine.store.io);
        const path = try mem.dupeSentinel(u8, try std.fs.path.join(mem, &.{ engine.store.data, "downloads.sqlite" }), 0);
        var db = try Database.open(path);
        errdefer db.close();
        self.* = .{ .db = db, .engine = engine, .lock_file = file };
        var state = try self.db.load(Snapshot, mem);
        var changed = false;
        for (state.jobs) |*job| {
            if (job.state == .running) {
                job.state = .queued;
                job.error_text = null;
                changed = true;
            }
        }
        if (changed) try self.save(mem, &state);
        errdefer self.stopWorkers();
        for (&self.threads, 0..) |*thread, slot| thread.* = try std.Thread.spawn(.{}, worker, .{ self, slot });
    }

    pub fn deinit(self: *Scheduler) void {
        self.stopWorkers();
        self.mutex.lockUncancelable(self.engine.store.io);
        defer self.mutex.unlock(self.engine.store.io);
        self.db.close();
        self.lock_file.close(self.engine.store.io);
    }

    fn stopWorkers(self: *Scheduler) void {
        const io = self.engine.store.io;
        self.mutex.lockUncancelable(io);
        self.closing.store(true, .release);
        self.wake.broadcast(io);
        self.mutex.unlock(io);
        for (self.threads) |thread| if (thread) |value| value.join();
    }

    fn save(self: *Scheduler, mem: std.mem.Allocator, value: *Snapshot) !void {
        value.revision += 1;
        try self.db.save(mem, value.*);
    }

    pub fn snapshot(self: *Scheduler, mem: std.mem.Allocator) !Snapshot {
        const io = self.engine.store.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing.load(.acquire)) return error.QueueClosing;
        var value = try self.db.load(Snapshot, mem);
        if (value.jobs.len == 0) return value;
        for (self.active) |slot| {
            if (jobById(&value, slot.id)) |job| job.progress = slot.progress;
        }
        return value;
    }

    pub fn enqueue(self: *Scheduler, mem: std.mem.Allocator, request: assets.Request, preview: assets.Preview) !Enqueued {
        const io = self.engine.store.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing.load(.acquire)) return error.QueueClosing;
        var state = try self.db.load(Snapshot, mem);
        if (try submission(state, request)) |saved| return saved;
        const default = request.profile orelse state.default_profile orelse profiles.Profile.fromLegacy(request.format);
        if (request.action == .sync and (!preview.collection or preview.platform == .instagram)) return error.NotPlaylist;
        const batch_id = if (request.action == .sync) state.next_id else null;
        if (batch_id) |id| {
            state.next_id += 1;
            const batch: Batch = .{ .id = id, .source = preview.source, .title = preview.title, .platform = preview.platform, .settings = default };
            state.batches = try std.mem.concat(mem, Batch, &.{ state.batches, &.{batch} });
        }
        var jobs: std.ArrayList(Job) = .empty;
        try jobs.appendSlice(mem, state.jobs);
        var added: usize = 0;
        var job_ids: std.ArrayList(u64) = .empty;
        for (preview.items) |item| {
            const selection = for (request.selection) |value| {
                if (eq(value.key, item.key)) break value;
            } else null;
            if (batch_id == null and selection == null and request.action != .add) continue;
            var settings = if (selection) |value| value.profile orelse default else default;
            if (item.kind == .photo and settings.kind != .image) settings = .{ .kind = .image };
            if (item.kind == .track and settings.kind != .audio) settings = profiles.Profile.fromLegacy(.mp3);
            try settings.validate(item);
            const identity = try settings.identity(mem, item.key);
            if (batch_id == null) {
                var existing: ?u64 = null;
                for (jobs.items) |pending| {
                    if (pending.state != .queued and pending.state != .running) continue;
                    if (eq(try pending.settings.identity(mem, pending.item.key), identity)) {
                        existing = pending.id;
                        break;
                    }
                }
                if (existing) |pending_id| {
                    try job_ids.append(mem, pending_id);
                    continue;
                }
            }
            const id = state.next_id;
            state.next_id += 1;
            try jobs.append(mem, .{
                .id = id,
                .order = id,
                .batch = batch_id,
                .source = preview.source,
                .platform = preview.platform,
                .item = item,
                .settings = settings,
                .browser = request.browser,
            });
            added += 1;
            try job_ids.append(mem, id);
        }
        const result: Enqueued = .{ .added = added, .job_ids = job_ids.items };
        if (request.token) |token| {
            const saved: Submission = .{ .token = token, .fingerprint = try fingerprint(request), .result = result };
            state.submissions = try std.mem.concat(mem, Submission, &.{ state.submissions, &.{saved} });
        } else if (added == 0) return result;
        state.jobs = jobs.items;
        try self.save(mem, &state);
        self.wake.broadcast(io);
        return result;
    }

    pub fn command(self: *Scheduler, mem: std.mem.Allocator, request: assets.Request) !void {
        const io = self.engine.store.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing.load(.acquire)) return error.QueueClosing;
        var state = try self.db.load(Snapshot, mem);
        switch (request.action) {
            .job_remove_history => {
                const job = jobById(&state, request.job) orelse return;
                if (job.state != .completed and job.state != .cancelled) return error.HistoryEntryRequired;
                if (!job.history_removed) {
                    job.history_removed = true;
                    try self.save(mem, &state);
                }
                return;
            },
            .queue_profile => {
                var profile = request.profile orelse return error.InvalidProfile;
                profile.video_id = "";
                profile.audio_id = "";
                profile.source_url = "";
                state.default_profile = profile;
            },
            .queue_toggle, .queue_pause, .queue_resume => {
                state.paused = switch (request.action) {
                    .queue_pause => true,
                    .queue_resume => false,
                    else => !state.paused,
                };
                if (state.paused) for (&self.active) |*slot| {
                    if (slot.control == null or slot.intent == .cancel) continue;
                    slot.intent = .pause;
                    slot.control.?.cancelled.store(true, .release);
                };
            },
            .job_cancel, .job_reorder, .job_retry => {
                const ids: []const u64 = if (request.jobs.len > 0) request.jobs else &.{request.job};
                for (ids) |job_id| {
                    const job = jobById(&state, job_id) orelse return error.InvalidItem;
                    switch (request.action) {
                        .job_cancel => switch (job.state) {
                            .queued => job.state = .cancelled,
                            .running => if (self.slotFor(job.id)) |slot| {
                                slot.intent = .cancel;
                                slot.control.?.cancelled.store(true, .release);
                            },
                            else => {},
                        },
                        .job_reorder => {
                            if (job.state != .queued) return error.JobAlreadyStarted;
                            var neighbor: ?*Job = null;
                            for (state.jobs) |*other| {
                                if (other.state != .queued or other.id == job.id) continue;
                                if (request.direction < 0 and other.order < job.order and (neighbor == null or other.order > neighbor.?.order)) neighbor = other;
                                if (request.direction > 0 and other.order > job.order and (neighbor == null or other.order < neighbor.?.order)) neighbor = other;
                            }
                            if (neighbor) |other| std.mem.swap(u64, &job.order, &other.order);
                        },
                        .job_retry => {
                            if (job.state == .queued or job.state == .running or job.state == .completed) return error.JobAlreadyStarted;
                            if (request.profile) |settings| {
                                try settings.validate(job.item);
                                job.settings = settings;
                                job.browser = request.browser;
                            }
                            job.state = .queued;
                            job.history_removed = false;
                            job.error_text = null;
                            if (job.batch) |batch_id| {
                                for (state.batches) |*batch| if (batch.id == batch_id) {
                                    batch.playlist = null;
                                    batch.error_text = null;
                                };
                            }
                        },
                        else => unreachable,
                    }
                }
            },
            else => return error.InvalidQueueCommand,
        }
        try self.finalizeBatches(mem, &state);
        try self.save(mem, &state);
        self.wake.broadcast(io);
    }

    fn slotFor(self: *Scheduler, id: u64) ?*Active {
        for (&self.active) |*slot| {
            if (slot.id == id) return slot;
        }
        return null;
    }

    fn selectWork(self: *Scheduler, mem: std.mem.Allocator, slot: usize, control: *transfer.Control) !?Job {
        const io = self.engine.store.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.closing.load(.acquire)) {
            var query = std.heap.ArenaAllocator.init(mem);
            defer query.deinit();
            const temp = query.allocator();
            var state = try self.db.load(Snapshot, temp);
            if (state.paused) {
                self.wake.waitUncancelable(io, &self.mutex);
                continue;
            }
            var selected: ?*Job = null;
            for (state.jobs) |*job| {
                if (job.state != .queued) continue;
                const key = try job.settings.identity(temp, job.item.key);
                if (try hasRunning(temp, state.jobs, key)) continue;
                if (selected == null or job.order < selected.?.order) selected = job;
            }
            if (selected) |job| {
                job.state = .running;
                try self.save(temp, &state);
                self.active[slot] = .{ .id = job.id, .control = control, .progress = .{ .stage = .waiting_for_download } };
                const json = try std.json.Stringify.valueAlloc(temp, job.*, .{});
                return try std.json.parseFromSliceLeaky(Job, mem, json, .{ .allocate = .alloc_always });
            }
            self.wake.waitUncancelable(io, &self.mutex);
        }
        return null;
    }

    fn runJob(self: *Scheduler, mem: std.mem.Allocator, job: Job, control: *transfer.Control) !Download {
        const library = try self.engine.store.load(mem);
        const identity = try job.settings.identity(mem, job.item.key);
        if (self.engine.store.existing(library, identity, job.settings.legacy())) |record| return .{ .ok = record };
        var worker_engine = self.engine;
        worker_engine.tools.control = control;
        return worker_engine.acquire(mem, job.source, job.item, job.settings, job.browser, control, &self.network, &self.encode);
    }

    fn complete(self: *Scheduler, mem: std.mem.Allocator, slot: usize, id: u64, result: Download) !void {
        const io = self.engine.store.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const intent = self.active[slot].intent;
        defer {
            self.active[slot] = .{};
            self.wake.broadcast(io);
        }
        var state = try self.db.load(Snapshot, mem);
        const job = jobById(&state, id) orelse return;
        switch (result) {
            .ok => |record| {
                var library = try self.engine.store.load(mem);
                if (self.engine.store.addRecord(mem, &library, record)) |_| {
                    job.state = .completed;
                    job.record = record;
                } else |_| {
                    job.state = .failed;
                    job.error_text = "The file was saved, but the local library could not be updated.";
                }
            },
            .failed => |failure| {
                switch (intent) {
                    .pause => job.state = .queued,
                    .cancel => job.state = .cancelled,
                    .none => {
                        job.state = if (self.closing.load(.acquire)) .interrupted else .failed;
                        job.error_text = failure;
                    },
                }
            },
        }
        if (!self.closing.load(.acquire)) try self.finalizeBatches(mem, &state);
        try self.save(mem, &state);
    }

    fn finalizeBatches(self: *Scheduler, mem: std.mem.Allocator, state: *Snapshot) !void {
        for (state.batches) |*batch| {
            if (batch.playlist != null or batch.error_text != null) continue;
            var items: std.ArrayList(assets.Item) = .empty;
            var pending = false;
            for (state.jobs) |job| {
                if (job.batch != batch.id) continue;
                if (job.state == .queued or job.state == .running or job.state == .interrupted) {
                    pending = true;
                    break;
                }
                if (job.state != .completed) continue;
                const key = try job.settings.identity(mem, job.item.key);
                var item = job.item;
                item.key = key;
                try items.append(mem, item);
            }
            if (pending or items.items.len == 0) continue;
            var library = try self.engine.store.load(mem);
            const preview: assets.Preview = .{ .source = batch.source, .title = batch.title, .platform = batch.platform, .collection = true, .items = items.items };
            batch.playlist = self.engine.store.playlist(mem, &library, preview, batch.settings.legacy(), batch.settings) catch {
                batch.error_text = "Could not write the M3U8 playlist.";
                continue;
            };
        }
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn jobById(state: *Snapshot, id: u64) ?*Job {
    for (state.jobs) |*job| {
        if (job.id == id) return job;
    }
    return null;
}

fn hasRunning(mem: std.mem.Allocator, jobs: []const Job, key: []const u8) !bool {
    for (jobs) |job| {
        if (job.state != .running) continue;
        if (eq(try job.settings.identity(mem, job.item.key), key)) return true;
    }
    return false;
}

fn report(context: *anyopaque, value: transfer.Progress) void {
    const view: *Context = @ptrCast(@alignCast(context));
    const self = view.scheduler;
    const io = self.engine.store.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    self.active[view.slot].progress = value;
}

fn worker(self: *Scheduler, slot: usize) void {
    var context: Context = .{ .scheduler = self, .slot = slot };
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const mem = arena.allocator();
        var control: transfer.Control = .{ .context = &context, .report_fn = report, .shutting_down = &self.closing };
        const job = self.selectWork(mem, slot, &control) catch |err| {
            std.log.err("Cannot select download: {s}", .{@errorName(err)});
            return;
        } orelse return;
        const result: Download = self.runJob(mem, job, &control) catch |err| .{ .failed = switch (err) {
            error.TransferCancelled => "Transfer interrupted. Retry to use the partial file where available.",
            error.FileNotFound => "A required executable was not found. Check yt-dlp, FFmpeg, gallery-dl or spotDL.",
            error.InvalidProfile, error.InvalidStream => "The selected codecs or stream IDs are invalid.",
            error.Timeout => "The provider or encoder timed out.",
            else => std.fmt.allocPrint(mem, "Job failed: {s}", .{@errorName(err)}) catch "The job failed.",
        } };
        self.complete(mem, slot, job.id, result) catch |err| std.log.err("Cannot finish download: {s}", .{@errorName(err)});
    }
}
