const assets = @import("assets.zig");
const application = @import("application.zig");

// Bump when incompatible changes are made. The same release packages all clients.
const current_version: u32 = 1;
pub const version = current_version;
pub const Request = struct { version: u32 = current_version, downloads: []const u8, request: assets.Request };
pub const Response = struct { version: u32 = current_version, reply: application.Reply };
