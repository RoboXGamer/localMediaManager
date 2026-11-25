const std = @import("std");
const win = std.os.windows;

extern "kernel32" fn CreateEventW(?*anyopaque, win.BOOL, win.BOOL, ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn SetEvent(win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const win.HANDLE, win.BOOL, u32) callconv(.winapi) u32;
extern "kernel32" fn FindFirstChangeNotificationW([*:0]const u16, win.BOOL, u32) callconv(.winapi) win.HANDLE;
extern "kernel32" fn FindNextChangeNotification(win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn FindCloseChangeNotification(win.HANDLE) callconv(.winapi) win.BOOL;

const file_names: u32 = 0x01;
const directory_names: u32 = 0x02;
const last_write: u32 = 0x10;
const infinite = std.math.maxInt(u32);

fn open(path: [:0]const u16, subtree: bool, filters: u32) ?win.HANDLE {
    const handle = FindFirstChangeNotificationW(path.ptr, win.BOOL.fromBool(subtree), filters);
    return if (handle == win.INVALID_HANDLE_VALUE) null else handle;
}

pub const Watch = struct {
    stop: win.HANDLE,
    thread: std.Thread,

    pub fn start(path: []const u8, on_change: *const fn () void) !Watch {
        const stop = CreateEventW(null, .TRUE, .FALSE, null) orelse return error.WatchEventUnavailable;
        errdefer _ = CloseHandle(stop);
        return .{ .stop = stop, .thread = try std.Thread.spawn(.{}, monitor, .{ stop, path, on_change }) };
    }

    pub fn deinit(self: Watch) void {
        _ = SetEvent(self.stop);
        self.thread.join();
        _ = CloseHandle(self.stop);
    }
};

fn monitor(stop: win.HANDLE, path: []const u8, on_change: *const fn () void) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const root = std.unicode.wtf8ToWtf16LeAllocZ(mem, path) catch return;
    const parent_path = std.fs.path.dirname(path) orelse return;
    const parent = std.unicode.wtf8ToWtf16LeAllocZ(mem, parent_path) catch return;
    while (true) {
        const tree = open(root, true, file_names | directory_names | last_write);
        defer if (tree) |handle| {
            _ = FindCloseChangeNotification(handle);
        };
        // The subtree handle only reports changes inside the root.
        const outside = open(parent, false, directory_names);
        defer if (outside) |handle| {
            _ = FindCloseChangeNotification(handle);
        };
        var handles: [3]win.HANDLE = undefined;
        handles[0] = stop;
        var len: u32 = 1;
        var tree_index: ?u32 = null;
        if (outside) |handle| {
            handles[len] = handle;
            len += 1;
        }
        if (tree) |handle| {
            tree_index = len;
            handles[len] = handle;
            len += 1;
        }
        on_change();
        while (true) {
            const result = WaitForMultipleObjects(len, &handles, .FALSE, if (len == handles.len) infinite else 3000);
            if (result == 0) return;
            if (result == tree_index) {
                if (!FindNextChangeNotification(tree.?).toBool()) break;
                if (WaitForMultipleObjects(1, &handles, .FALSE, 200) == 0) return;
                on_change();
            } else {
                if (result >= len and WaitForMultipleObjects(1, &handles, .FALSE, 250) == 0) return;
                break;
            }
        }
    }
}
