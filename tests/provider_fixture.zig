//! Offline provider fixture. Tests run the real IPC, scheduler, SQLite, process
//! control and file/library commit paths without making network requests.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const mem = init.arena.allocator();
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, mem);
    _ = iterator.skip();
    var dump = false;
    var target: ?[]const u8 = null;
    var url: []const u8 = "";
    while (iterator.next()) |arg| {
        if (std.mem.eql(u8, arg, "--dump-single-json")) dump = true;
        if (std.mem.eql(u8, arg, "-o")) target = iterator.next();
        url = arg;
    }
    const id = if (std.mem.find(u8, url, "v=")) |at| url[at + 2 ..] else "fixture0001";
    if (dump) {
        const metadata = if (std.mem.find(u8, url, "playlist") != null)
            "{\"title\":\"Offline playlist\",\"entries\":[{\"id\":\"fixture0001\",\"title\":\"Fixture one\"},{\"id\":\"fixture0002\",\"title\":\"Fixture two\"}]}"
        else
            try std.fmt.allocPrint(mem, "{{\"id\":\"{s}\",\"title\":\"Offline {s}\",\"duration\":0.1}}", .{ id, id });
        try std.Io.File.stdout().writeStreamingAll(init.io, metadata);
        return;
    }
    if (target) |template| {
        const delay = try std.fmt.parseInt(u32, init.environ_map.get("LMM_FIXTURE_DELAY_MS") orelse "1500", 10);
        try init.io.sleep(.fromMilliseconds(delay), .awake);
        if (std.mem.startsWith(u8, id, "fail")) {
            try std.Io.File.stderr().writeStreamingAll(init.io, "ERROR: deliberate offline fixture failure\n");
            std.process.exit(1);
        }
        const at = std.mem.find(u8, template, "%(ext)s") orelse return error.BadTemplate;
        const file = try std.fmt.allocPrint(mem, "{s}wav{s}", .{ template[0..at], template[at + 7 ..] });
        try std.Io.Dir.copyFileAbsolute(init.environ_map.get("LMM_FIXTURE_MEDIA") orelse return error.MissingFixture, file, init.io, .{});
        const encoded = try std.json.Stringify.valueAlloc(mem, file, .{});
        try std.Io.File.stdout().writeStreamingAll(init.io, encoded);
        try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
        return;
    }
    // ffprobe is also deterministic: actual file creation is still exercised.
    try std.Io.File.stdout().writeStreamingAll(init.io, "{\"format\":{\"format_name\":\"wav\",\"duration\":\"0.1\"},\"streams\":[{\"codec_type\":\"audio\",\"codec_name\":\"pcm_s16le\"}]}");
}
