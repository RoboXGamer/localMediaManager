const std = @import("std");
const assets = @import("assets.zig");
const client = @import("engine_client.zig");
const Config = @import("runtime_paths.zig").Config;
const Reply = @import("application.zig").Reply;
const Snapshot = @import("queue.zig").Snapshot;
const Profile = @import("profile.zig").Profile;
const pipe = @import("pipe.zig");

const help =
    \\Local Media Manager CLI 0.0.1
    \\Usage:
    \\  lmm add URL [--format video|mp3|m4a|flac] [--height N] [--wait]
    \\  lmm sync URL [--format ...] [--wait]
    \\  lmm resolve URL
    \\  lmm queue list|pause|resume
    \\  lmm queue drain [--wait]
    \\  lmm job retry|cancel ID [--wait]
    \\  lmm library list
    \\Options:
    \\  --json                    Machine-readable result on stdout
    \\  --browser chrome|edge|firefox
    \\  --request-id ID           Durable idempotency key for add/sync (1-128 bytes)
    \\  --data-dir DIR            Override shared state directory
    \\  --downloads-dir DIR       Parent of the Local Media Manager output folder
    \\  --help, --version
    \\The engine starts automatically. Closing the CLI/GUI does not cancel jobs.
    \\--wait waits for submitted jobs; queue drain waits for all pending jobs.
    \\Drain preserves a manual pause. Exit 3 means paused with unfinished work.
    \\Exit codes: 0 success, 1 request/download failure, 2 usage, 3 paused.
    \\
;

const Command = enum { add, sync, resolve, list, pause, resume_queue, drain, retry, cancel, library };
const Options = struct {
    command: Command,
    url: []const u8 = "",
    job: u64 = 0,
    json: bool = false,
    wait: bool = false,
    format: ?assets.Format = null,
    height: ?u32 = null,
    browser: ?assets.CookieBrowser = null,
    request_id: ?[]const u8 = null,
    data: ?[]const u8 = null,
    downloads: ?[]const u8 = null,
};

fn parse(args: []const []const u8, mem: std.mem.Allocator) !Options {
    var words: std.ArrayList([]const u8) = .empty;
    var options: Options = .{ .command = .list };
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--json")) options.json = true else if (std.mem.eql(u8, arg, "--wait")) options.wait = true else if (std.mem.startsWith(u8, arg, "--")) {
            index += 1;
            if (index >= args.len) return error.MissingOptionValue;
            const value = args[index];
            if (std.mem.eql(u8, arg, "--data-dir")) options.data = value else if (std.mem.eql(u8, arg, "--downloads-dir")) options.downloads = value else if (std.mem.eql(u8, arg, "--request-id")) options.request_id = value else if (std.mem.eql(u8, arg, "--format")) options.format = std.meta.stringToEnum(assets.Format, value) orelse return error.InvalidFormat else if (std.mem.eql(u8, arg, "--browser")) options.browser = std.meta.stringToEnum(assets.CookieBrowser, value) orelse return error.InvalidBrowser else if (std.mem.eql(u8, arg, "--height")) {
                const height = try std.fmt.parseInt(u32, value, 10);
                if (height == 0 or height > 8640) return error.InvalidHeight;
                options.height = height;
            } else return error.UnknownOption;
        } else try words.append(mem, arg);
    }
    const pos = words.items;
    if (pos.len < 2) return error.MissingCommand;
    if (std.mem.eql(u8, pos[0], "add") or std.mem.eql(u8, pos[0], "sync") or std.mem.eql(u8, pos[0], "resolve")) {
        if (pos.len != 2) return error.UnexpectedArgument;
        options.command = std.meta.stringToEnum(Command, pos[0]).?;
        options.url = pos[1];
    } else if (std.mem.eql(u8, pos[0], "queue")) {
        if (pos.len != 2) return error.UnexpectedArgument;
        options.command = if (std.mem.eql(u8, pos[1], "resume")) .resume_queue else std.meta.stringToEnum(Command, pos[1]) orelse return error.InvalidCommand;
        switch (options.command) {
            .list, .pause, .resume_queue, .drain => {},
            else => return error.InvalidCommand,
        }
    } else if (std.mem.eql(u8, pos[0], "job")) {
        if (pos.len != 3) return error.MissingJobId;
        options.command = if (std.mem.eql(u8, pos[1], "retry")) .retry else if (std.mem.eql(u8, pos[1], "cancel")) .cancel else return error.InvalidCommand;
        options.job = try std.fmt.parseInt(u64, pos[2], 10);
        if (options.job == 0) return error.InvalidJobId;
    } else if (std.mem.eql(u8, pos[0], "library") and std.mem.eql(u8, pos[1], "list") and pos.len == 2) options.command = .library else return error.InvalidCommand;
    const submitting = options.command == .add or options.command == .sync;
    if (!submitting and (options.format != null or options.height != null or options.request_id != null)) return error.OptionNotApplicable;
    if (options.browser != null and !submitting and options.command != .resolve) return error.OptionNotApplicable;
    if (options.wait and !submitting and options.command != .drain and options.command != .retry) return error.OptionNotApplicable;
    if (options.request_id) |id| if (id.len == 0 or id.len > 128) return error.InvalidRequestId;
    if (options.height != null and options.format != null and options.format.? != .video) return error.HeightRequiresVideo;
    return options;
}

fn output(io: std.Io, bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}

fn printResult(io: std.Io, mem: std.mem.Allocator, reply: Reply, json: bool) !void {
    if (json) {
        try output(io, try std.json.Stringify.valueAlloc(mem, reply, .{}));
        try output(io, "\n");
        return;
    }
    if (reply.failure) |failure| {
        try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(mem, "{s}\n", .{failure}));
        return;
    }
    if (reply.added) |count| try output(io, try std.fmt.allocPrint(mem, "Accepted: {d} new job(s). Job IDs: {any}\n", .{ count, reply.job_ids }));
    if (reply.queue_state) |state| {
        try output(io, if (state.paused) "Queue: paused\n" else "Queue: active\n");
        for (state.jobs) |job| {
            if (job.history_removed) continue;
            try output(io, try std.fmt.allocPrint(mem, "{d}\t{s}\t{s}\n", .{ job.id, @tagName(job.state), job.item.title }));
            if (job.error_text) |message| try output(io, try std.fmt.allocPrint(mem, "  {s}\n", .{message}));
        }
    }
    if (reply.preview) |preview| {
        try output(io, try std.fmt.allocPrint(mem, "{s}\n", .{preview.title}));
        for (preview.items) |item| try output(io, try std.fmt.allocPrint(mem, "{s}\t{s}\n", .{ item.key, item.title }));
    }
    if (reply.library) |library| for (library.records) |record| {
        try output(io, try std.fmt.allocPrint(mem, "{s}\t{s}\n", .{ record.title, record.file }));
    };
}

// null = still pending. Drain observes the whole queue; --wait observes ONLY
// the submitted IDs, so unrelated jobs never turn a successful download red.
fn completion(state: Snapshot, ids: ?[]const u64) ?u8 {
    var pending = false;
    var failed = false;
    for (state.jobs) |job| {
        if (ids) |selected| if (std.mem.findScalar(u64, selected, job.id) == null) continue;
        switch (job.state) {
            .queued, .running => pending = true,
            .failed, .cancelled, .interrupted => failed = true,
            .completed => {},
        }
    }
    if (pending) return if (state.paused) 3 else null;
    return if (failed) 1 else 0;
}

fn run(init: std.process.Init, options: Options) !u8 {
    const mem = init.arena.allocator();
    var config = try Config.defaults(mem);
    if (options.data) |data| config.data = data;
    if (options.downloads) |downloads| config.downloads = downloads;
    config = try config.absolute(init.io, mem);
    var request: assets.Request = .{ .id = 1, .action = switch (options.command) {
        .add => .add,
        .sync => .sync,
        .resolve => .resolve,
        .pause => .queue_pause,
        .resume_queue => .queue_resume,
        .retry => .job_retry,
        .cancel => .job_cancel,
        .library => .library,
        .list, .drain => .queue_snapshot,
    }, .url = options.url, .job = options.job, .browser = options.browser };
    if (options.command == .add or options.command == .sync) {
        request.token = options.request_id orelse try client.token(init.io, mem);
        if (options.format != null or options.height != null) {
            var profile = Profile.fromLegacy(options.format orelse .video);
            if (options.height) |height| {
                if (profile.kind != .video) return error.HeightRequiresVideo;
                profile.max_height = height;
            }
            request.profile = profile;
        }
    }
    const reply = try client.call(init.io, mem, config, request);
    if (reply.failure != null) {
        try printResult(init.io, mem, reply, options.json);
        return 1;
    }
    if (!options.wait) {
        try printResult(init.io, mem, reply, options.json);
        return 0;
    }
    const ids: ?[]const u64 = if (options.command == .drain) null else if (options.command == .retry) &.{options.job} else reply.job_ids;
    // Historical failures are not part of a new drain operation. Capture the
    // current unfinished IDs, including jobs added while drain is waiting.
    var observed: std.ArrayList(u64) = .empty;
    const state = reply.queue_state orelse return error.MissingQueueState;
    if (ids == null) for (state.jobs) |job| {
        if (job.state == .queued or job.state == .running) try observed.append(mem, job.id);
    };
    if (completion(state, ids orelse observed.items)) |code| {
        try printResult(init.io, mem, reply, options.json);
        return code;
    }
    return waitFor(init, config, ids, &observed, reply, options.json);
}

fn waitFor(init: std.process.Init, config: Config, ids: ?[]const u64, observed: *std.ArrayList(u64), accepted: Reply, json: bool) !u8 {
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const mem = arena.allocator();
        var reply = try client.call(init.io, mem, config, .{ .id = 1, .action = .queue_snapshot });
        if (reply.failure != null) {
            try printResult(init.io, mem, reply, json);
            return 1;
        }
        const state = reply.queue_state orelse return error.MissingQueueState;
        if (ids == null) for (state.jobs) |job| {
            if ((job.state == .queued or job.state == .running) and std.mem.findScalar(u64, observed.items, job.id) == null)
                try observed.append(init.arena.allocator(), job.id);
        };
        if (completion(state, ids orelse observed.items)) |code| {
            reply.added = accepted.added;
            reply.job_ids = accepted.job_ids;
            try printResult(init.io, mem, reply, json);
            return code;
        }
        pipe.pause(500);
    }
}

pub fn main(init: std.process.Init) !void {
    const mem = init.arena.allocator();
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, mem);
    _ = iterator.skip();
    var args: std.ArrayList([]const u8) = .empty;
    while (iterator.next()) |arg| try args.append(mem, arg);
    if (args.items.len == 0 or (args.items.len == 1 and std.mem.eql(u8, args.items[0], "--help"))) {
        try output(init.io, help);
        return;
    }
    if (args.items.len == 1 and std.mem.eql(u8, args.items[0], "--version")) {
        try output(init.io, "0.0.1\n");
        return;
    }
    const options = parse(args.items, mem) catch |err| {
        const json = for (args.items) |arg| {
            if (std.mem.eql(u8, arg, "--json")) break true;
        } else false;
        try printResult(init.io, mem, .{ .id = 1, .failure = @errorName(err) }, json);
        std.process.exit(2);
    };
    const code = run(init, options) catch |err| {
        const reply: Reply = .{ .id = 1, .failure = switch (err) {
            error.EngineStartFailed => "The engine could not start. Close older app versions using this queue, then retry.",
            error.FileNotFound => "lmm-engine.exe is missing. Extract the complete application package.",
            error.EngineVersionMismatch => "The running engine belongs to another app version. Let its queue finish before updating.",
            error.RequestOutcomeUnknown => "The connection was lost. Inspect the shared queue before repeating this command.",
            else => @errorName(err),
        } };
        try printResult(init.io, mem, reply, options.json);
        std.process.exit(1);
    };
    if (code != 0) std.process.exit(code);
}
