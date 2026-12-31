const std = @import("std");
const win = std.os.windows;
const Io = std.Io;

extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn AssignProcessToJobObject(win.HANDLE, win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn TerminateJobObject(win.HANDLE, u32) callconv(.winapi) win.BOOL;
extern "kernel32" fn ResumeThread(win.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn SetInformationJobObject(win.HANDLE, u32, *const JobLimits, u32) callconv(.winapi) win.BOOL;

const JobLimits = extern struct {
    basic: extern struct {
        process_time: i64 = 0,
        job_time: i64 = 0,
        flags: u32 = 0x2000,
        min_working_set: usize = 0,
        max_working_set: usize = 0,
        active_processes: u32 = 0,
        affinity: usize = 0,
        priority: u32 = 0,
        scheduling: u32 = 0,
    } = .{},
    io_counters: [6]u64 = @splat(0),
    process_memory: usize = 0,
    job_memory: usize = 0,
    peak_process_memory: usize = 0,
    peak_job_memory: usize = 0,
};

pub const Stage = enum { waiting_for_download, resolving, downloading, waiting_for_encoder, converting, tagging };
pub const Progress = struct {
    stage: Stage,
    bytes: u64 = 0,
    total: ?u64 = null,
    estimated: bool = false,
    speed: ?f64 = null,
    eta: ?f64 = null,
    fraction: ?f64 = null,
};
pub const Control = struct {
    cancelled: std.atomic.Value(bool) = .init(false),
    shutting_down: *const std.atomic.Value(bool),
    context: *anyopaque,
    report_fn: *const fn (*anyopaque, Progress) void,
    stage: Stage = .resolving,
    duration_seconds: ?f64 = null,
    output_seconds: ?f64 = null,
    encode_speed: ?f64 = null,

    pub fn report(self: *Control, stage: Stage) void {
        self.stage = stage;
        self.output_seconds = null;
        self.encode_speed = null;
        self.report_fn(self.context, .{ .stage = stage });
    }

    pub fn stopped(self: *Control) bool {
        return self.cancelled.load(.acquire) or self.shutting_down.load(.acquire);
    }

    fn feed(self: *Control, line: []const u8) void {
        if (self.stage == .converting and self.duration_seconds != null) {
            self.feedConversion(std.mem.trimEnd(u8, line, "\r"));
            return;
        }
        if (!std.mem.startsWith(u8, line, "LMM-PROGRESS\t")) return;
        var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), '\t');
        _ = fields.next();
        const bytes = std.fmt.parseInt(u64, fields.next() orelse return, 10) catch 0;
        const total = std.fmt.parseInt(u64, fields.next() orelse return, 10) catch null;
        const estimate = std.fmt.parseInt(u64, fields.next() orelse return, 10) catch null;
        const speed = finite(fields.next() orelse return);
        const eta = finite(fields.next() orelse return);
        self.report_fn(self.context, .{ .stage = self.stage, .bytes = bytes, .total = total orelse estimate, .estimated = total == null and estimate != null, .speed = speed, .eta = eta });
    }

    fn feedConversion(self: *Control, line: []const u8) void {
        const i = std.mem.findScalar(u8, line, '=') orelse return;
        const key = line[0..i];
        const value = std.mem.trim(u8, line[i + 1 ..], " ");
        if (std.mem.eql(u8, key, "out_time_us")) {
            const us = finite(value) orelse return;
            self.output_seconds = us / std.time.us_per_s;
        } else if (std.mem.eql(u8, key, "speed")) {
            self.encode_speed = finite(std.mem.trimEnd(u8, value, "x"));
        } else if (std.mem.eql(u8, key, "progress")) {
            const elapsed = self.output_seconds orelse return;
            const duration = self.duration_seconds.?;
            if (duration <= 0) return;
            const speed = self.encode_speed orelse 0;
            self.report_fn(self.context, .{
                .stage = .converting,
                .fraction = @min(1, elapsed / duration),
                .eta = if (speed > 0) @max(0, duration - elapsed) / speed else null,
            });
        }
    }
};

pub fn finite(value: []const u8) ?f64 {
    const parsed = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(parsed) and parsed >= 0) parsed else null;
}

pub fn timeout(ms: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

pub fn takeSlot(slot: *Io.Semaphore, io: Io, control: *Control) !void {
    while (true) {
        if (control.stopped()) return error.TransferCancelled;
        slot.waitTimeout(io, timeout(250)) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        return;
    }
}

pub fn run(mem: std.mem.Allocator, io: Io, argv: []const []const u8, seconds: i64, control: *Control) !std.process.RunResult {
    if (control.stopped()) return error.TransferCancelled;
    const job = CreateJobObjectW(null, null) orelse return error.ProcessGroupUnavailable;
    defer _ = CloseHandle(job);
    // Engine crashes must kill the old downloader/encoder tree before the next
    // engine retries its persisted jobs against the same partial files.
    const limits: JobLimits = .{};
    if (!SetInformationJobObject(job, 9, &limits, @sizeOf(JobLimits)).toBool()) return error.ProcessGroupUnavailable;
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
        .start_suspended = true,
    });
    defer child.kill(io);
    if (!AssignProcessToJobObject(job, child.id.?).toBool()) return error.ProcessGroupUnavailable;
    if (ResumeThread(child.thread_handle) == 0xffffffff) return error.ProcessStartFailed;
    var buffers: Io.File.MultiReader.Buffer(2) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(mem, io, buffers.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    defer _ = TerminateJobObject(job, 1);
    const started = Io.Clock.awake.now(io).nanoseconds;
    var progress_offset: usize = 0;
    while (true) {
        if (control.stopped()) return error.TransferCancelled;
        if (Io.Clock.awake.now(io).nanoseconds - started > @as(i96, seconds) * std.time.ns_per_s) return error.Timeout;
        reader.fill(4096, timeout(250)) catch |err| switch (err) {
            error.Timeout => continue,
            error.EndOfStream => break,
            else => return err,
        };
        const text = reader.reader(0).buffered();
        if (text.len > 24 * 1024 * 1024 or reader.reader(1).bufferedLen() > 512 * 1024) return error.StreamTooLong;
        while (std.mem.findScalarPos(u8, text, progress_offset, '\n')) |end| {
            control.feed(text[progress_offset..end]);
            progress_offset = end + 1;
        }
    }
    return .{
        .stdout = try mem.dupe(u8, reader.reader(0).buffered()),
        .stderr = try mem.dupe(u8, reader.reader(1).buffered()),
        .term = try child.wait(io),
    };
}
