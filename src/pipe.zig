//! Bounded length-prefixed JSON over a current-user-only, local Windows pipe.
//! Nonblocking handles keep disconnected/stalled peers from holding threads forever.
const std = @import("std");
const win = std.os.windows;
pub const Handle = win.HANDLE;
const invalid: Handle = @ptrFromInt(std.math.maxInt(usize));
extern "kernel32" fn CreateNamedPipeW([*:0]const u16, u32, u32, u32, u32, u32, u32, ?*const SecurityAttributes) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn SetNamedPipeHandleState(Handle, ?*const u32, ?*const u32, ?*const u32) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn PeekNamedPipe(Handle, ?*anyopaque, u32, ?*u32, ?*u32, ?*u32) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(Handle, u32, ?*anyopaque, u32, *u32) callconv(.winapi) i32;
extern "advapi32" fn ConvertSidToStringSidW(*anyopaque, *[*:0]u16) callconv(.winapi) i32;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW([*:0]const u16, u32, *?*anyopaque, ?*u32) callconv(.winapi) i32;

const SecurityAttributes = extern struct { length: u32 = @sizeOf(SecurityAttributes), descriptor: ?*anyopaque, inherit: i32 = 0 };
pub const Security = struct {
    attrs: SecurityAttributes,

    pub fn init(mem: std.mem.Allocator) !Security {
        var token: Handle = undefined;
        if (OpenProcessToken(GetCurrentProcess(), 8, &token) == 0) return error.PipeSecurity;
        defer close(token);
        var size: u32 = 0;
        _ = GetTokenInformation(token, 1, null, 0, &size);
        const bytes = try mem.alignedAlloc(u8, .of(usize), size);
        defer mem.free(bytes);
        if (GetTokenInformation(token, 1, bytes.ptr, size, &size) == 0) return error.PipeSecurity;
        const sid: *anyopaque = @as(*const extern struct { sid: *anyopaque, attributes: u32 }, @ptrCast(bytes.ptr)).sid;
        var sid_text: [*:0]u16 = undefined;
        if (ConvertSidToStringSidW(sid, &sid_text) == 0) return error.PipeSecurity;
        defer _ = LocalFree(@ptrCast(sid_text));
        const text = try std.unicode.utf16LeToUtf8Alloc(mem, std.mem.span(sid_text));
        defer mem.free(text);
        const sddl = try std.fmt.allocPrint(mem, "D:P(A;;GA;;;{s})", .{text});
        defer mem.free(sddl);
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(mem, sddl);
        defer mem.free(wide);
        var descriptor: ?*anyopaque = null;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(wide, 1, &descriptor, null) == 0) return error.PipeSecurity;
        return .{ .attrs = .{ .descriptor = descriptor } };
    }

    pub fn deinit(self: Security) void {
        _ = LocalFree(self.attrs.descriptor);
    }
};

pub fn now() u64 {
    return GetTickCount64();
}
pub fn processId() u32 {
    return GetCurrentProcessId();
}
pub fn pause(ms: u32) void {
    Sleep(ms);
}
pub fn close(handle: Handle) void {
    _ = CloseHandle(handle);
}

pub fn name(mem: std.mem.Allocator, data: []const u8) ![:0]u16 {
    const normalized = try mem.dupe(u8, data);
    defer mem.free(normalized);
    for (normalized) |*c| {
        c.* = std.ascii.toLower(c.*);
        if (c.* == '/') c.* = '\\';
    }
    const text = try std.fmt.allocPrint(mem, "\\\\.\\pipe\\LocalMediaManager-{x}", .{std.hash.Wyhash.hash(0, normalized)});
    defer mem.free(text);
    return std.unicode.utf8ToUtf16LeAllocZ(mem, text);
}

pub fn listen(path: [:0]const u16, security: *const Security, first: bool) !Handle {
    // PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE; PIPE_NOWAIT |
    // PIPE_REJECT_REMOTE_CLIENTS. ACL is explicit, never the default Everyone ACL.
    const handle = CreateNamedPipeW(path, 3 | (if (first) @as(u32, 0x80000) else 0), 1 | 8, 64, 65536, 65536, 0, &security.attrs);
    if (handle == invalid) return error.PipeListen;
    return handle;
}

pub fn accept(handle: Handle) !bool {
    if (ConnectNamedPipe(handle, null) != 0) return true;
    return switch (GetLastError()) {
        535 => true, // ERROR_PIPE_CONNECTED
        536 => false, // ERROR_PIPE_LISTENING
        else => error.PipeAccept,
    };
}

pub fn connect(path: [:0]const u16) !Handle {
    const handle = CreateFileW(path, 0xc0000000, 0, null, 3, 0, null);
    if (handle == invalid) return switch (GetLastError()) {
        2, 231 => error.EngineUnavailable,
        5 => error.PipeAccessDenied,
        else => error.PipeConnect,
    };
    errdefer close(handle);
    const mode: u32 = 1;
    if (SetNamedPipeHandleState(handle, &mode, null, null) == 0) return error.PipeMode;
    return handle;
}

fn transfer(handle: Handle, bytes: []u8, writing: bool, deadline: u64) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (now() >= deadline) return error.PipeTimeout;
        var count: u32 = 0;
        const length: u32 = @intCast(@min(bytes.len - offset, 65536));
        const ok = if (writing) WriteFile(handle, bytes[offset..].ptr, length, &count, null) else ReadFile(handle, bytes[offset..].ptr, length, &count, null);
        if (ok == 0) switch (GetLastError()) {
            232 => {
                // NOWAIT ReadFile also reports NO_DATA after a peer closes.
                // Peek distinguishes that from a live peer with an empty buffer.
                if (PeekNamedPipe(handle, null, 0, null, null, null) == 0) return error.PipeDisconnected;
            },
            else => return error.PipeDisconnected,
        };
        offset += count;
        if (count == 0) pause(10);
    }
}

pub fn send(handle: Handle, bytes: []const u8, deadline: u64) !void {
    if (bytes.len > 64 * 1024 * 1024) return error.PacketTooLarge;
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(bytes.len), .little);
    try transfer(handle, &header, true, deadline);
    try transfer(handle, @constCast(bytes), true, deadline);
}

pub fn receive(handle: Handle, mem: std.mem.Allocator, limit: usize, deadline: u64) ![]u8 {
    var header: [4]u8 = undefined;
    try transfer(handle, &header, false, deadline);
    const size = std.mem.readInt(u32, &header, .little);
    if (size == 0 or size > limit) return error.PacketTooLarge;
    const bytes = try mem.alloc(u8, size);
    errdefer mem.free(bytes);
    try transfer(handle, bytes, false, deadline);
    return bytes;
}
