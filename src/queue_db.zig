const std = @import("std");

const Handle = opaque {};
const Statement = opaque {};
const win = std.os.windows;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?win.HANDLE, u32) callconv(.winapi) ?win.HMODULE;
extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?win.FARPROC;
extern "kernel32" fn FreeLibrary(win.HMODULE) callconv(.winapi) win.BOOL;

const Library = struct {
    module: win.HMODULE,

    fn open() !Library {
        return .{ .module = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("winsqlite3.dll"), null, 0x800) orelse return error.SqliteUnavailable };
    }

    fn lookup(self: Library, comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(GetProcAddress(self.module, name.ptr) orelse return null);
    }

    fn close(self: Library) void {
        _ = FreeLibrary(self.module);
    }
};

pub const Database = struct {
    library: Library,
    handle: *Handle,
    close_fn: *const fn (*Handle) callconv(.c) c_int,
    prepare: *const fn (*Handle, [*:0]const u8, c_int, *?*Statement, ?*?[*:0]const u8) callconv(.c) c_int,
    step: *const fn (*Statement) callconv(.c) c_int,
    finalize: *const fn (*Statement) callconv(.c) c_int,
    bind_blob: *const fn (*Statement, c_int, [*]const u8, c_int, ?*const fn (?*anyopaque) callconv(.c) void) callconv(.c) c_int,
    column_blob: *const fn (*Statement, c_int) callconv(.c) ?[*]const u8,
    column_bytes: *const fn (*Statement, c_int) callconv(.c) c_int,

    pub fn open(path: [:0]const u8) !Database {
        const library = try Library.open();
        errdefer library.close();
        const open_fn = library.lookup(*const fn ([*:0]const u8, *?*Handle, c_int, ?[*:0]const u8) callconv(.c) c_int, "sqlite3_open_v2") orelse return error.SqliteUnavailable;
        const closer = library.lookup(@FieldType(Database, "close_fn"), "sqlite3_close") orelse return error.SqliteUnavailable;
        var handle: ?*Handle = null;
        const status = open_fn(path.ptr, &handle, 6, null);
        errdefer if (handle) |db| {
            _ = closer(db);
        };
        if (status != 0 or handle == null) return error.QueueDatabaseOpen;
        var db: Database = .{
            .library = library,
            .handle = handle.?,
            .close_fn = closer,
            .prepare = library.lookup(@FieldType(Database, "prepare"), "sqlite3_prepare_v2") orelse return error.SqliteUnavailable,
            .step = library.lookup(@FieldType(Database, "step"), "sqlite3_step") orelse return error.SqliteUnavailable,
            .finalize = library.lookup(@FieldType(Database, "finalize"), "sqlite3_finalize") orelse return error.SqliteUnavailable,
            .bind_blob = library.lookup(@FieldType(Database, "bind_blob"), "sqlite3_bind_blob") orelse return error.SqliteUnavailable,
            .column_blob = library.lookup(@FieldType(Database, "column_blob"), "sqlite3_column_blob") orelse return error.SqliteUnavailable,
            .column_bytes = library.lookup(@FieldType(Database, "column_bytes"), "sqlite3_column_bytes") orelse return error.SqliteUnavailable,
        };
        try db.command("PRAGMA busy_timeout=5000");
        try db.command("PRAGMA journal_mode=WAL");
        try db.command("PRAGMA synchronous=FULL");
        try db.command("CREATE TABLE IF NOT EXISTS scheduler (id INTEGER PRIMARY KEY CHECK (id=1), payload BLOB NOT NULL)");
        return db;
    }

    pub fn close(self: *Database) void {
        _ = self.close_fn(self.handle);
        self.library.close();
    }

    fn statement(self: *Database, sql: [:0]const u8) !*Statement {
        var stmt: ?*Statement = null;
        if (self.prepare(self.handle, sql.ptr, -1, &stmt, null) != 0) return error.QueueDatabaseStatement;
        return stmt orelse error.QueueDatabaseStatement;
    }

    fn command(self: *Database, sql: [:0]const u8) !void {
        const stmt = try self.statement(sql);
        defer _ = self.finalize(stmt);
        while (true) switch (self.step(stmt)) {
            100 => {},
            101 => return,
            else => return error.QueueDatabaseWrite,
        };
    }

    pub fn load(self: *Database, comptime T: type, mem: std.mem.Allocator) !T {
        const stmt = try self.statement("SELECT payload FROM scheduler WHERE id=1");
        defer _ = self.finalize(stmt);
        switch (self.step(stmt)) {
            101 => return .{},
            100 => {
                const data = self.column_blob(stmt, 0) orelse return error.QueueDatabaseRead;
                return std.json.parseFromSliceLeaky(T, mem, data[0..@intCast(self.column_bytes(stmt, 0))], .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
            },
            else => return error.QueueDatabaseRead,
        }
    }

    pub fn save(self: *Database, mem: std.mem.Allocator, value: anytype) !void {
        const payload = try std.json.Stringify.valueAlloc(mem, value, .{});
        const stmt = try self.statement("INSERT OR REPLACE INTO scheduler(id, payload) VALUES (1, ?1)");
        defer _ = self.finalize(stmt);
        if (self.bind_blob(stmt, 1, payload.ptr, @intCast(payload.len), null) != 0 or self.step(stmt) != 101) return error.QueueDatabaseWrite;
    }
};
