const std = @import("std");
const win = std.os.windows;
const Io = std.Io;

extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn AssignProcessToJobObject(win.HANDLE, win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn TerminateJobObject(win.HANDLE, u32) callconv(.winapi) win.BOOL;
extern "kernel32" fn ResumeThread(win.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) win.BOOL;

pub const Stage = enum { waiting_for_download, resolving, downloading, waiting_for_encoder, converting, tagging };
pub const Progress = struct { stage: Stage, bytes: u64 = 0, total: ?u64 = null, estimated: bool = false, speed: ?f64 = null, eta: ?f64 = null };
pub const Control = struct {
    cancelled: std.atomic.Value(bool) = .init(false),
    shutting_down: *const std.atomic.Value(bool),
    context: *anyopaque,
    report_fn: *const fn (*anyopaque, Progress) void,
    stage: Stage = .resolving,

    pub fn report(self: *Control, stage: Stage) void {
        self.stage = stage;
        self.report_fn(self.context, .{ .stage = stage });
    }

    pub fn stopped(self: *Control) bool {
        return self.cancelled.load(.acquire) or self.shutting_down.load(.acquire);
    }

    fn feed(self: *Control, line: []const u8) void {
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
};

fn finite(value: []const u8) ?f64 {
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
