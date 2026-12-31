pub const Platform = enum { youtube, youtube_music, instagram, spotify };
pub const Format = enum { video, mp3, m4a, flac };
pub const Kind = enum { video, photo, track };
pub const CookieBrowser = enum { chrome, edge, firefox };
pub const Action = enum { resolve, inspect, enqueue, add, library, sync, playback, queue_snapshot, queue_toggle, queue_pause, queue_resume, queue_profile, job_cancel, job_retry, job_reorder, job_remove_history };
pub const Selection = struct {
    key: []const u8,
    profile: ?@import("profile.zig").Profile = null,
};

pub const Request = struct {
    id: u32,
    token: ?[]const u8 = null,
    action: Action,
    url: []const u8 = "",
    key: []const u8 = "",
    format: Format = .video,
    browser: ?CookieBrowser = null,
    job: u64 = 0,
    jobs: []const u64 = &.{},
    direction: i32 = 0,
    profile: ?@import("profile.zig").Profile = null,
    selection: []const Selection = &.{},
};

pub const Track = struct {
    artist: []const u8,
    album: ?[]const u8 = null,
    album_artist: ?[]const u8 = null,
    genres: []const []const u8 = &.{},
    date: ?[]const u8 = null,
    track_number: ?u32 = null,
    track_total: ?u32 = null,
    disc_number: ?u32 = null,
    disc_total: ?u32 = null,
    isrc: ?[]const u8 = null,
};

pub const Item = struct {
    key: []const u8,
    title: []const u8,
    kind: Kind = .video,
    byline: ?[]const u8 = null,
    thumbnail: ?[]const u8 = null,
    duration: ?f64 = null,
    url: ?[]const u8 = null,
    index: ?u32 = null,
    gallery: bool = false,
    track: ?Track = null,

    pub fn effectiveFormat(item: Item, format: Format) Format {
        if (item.kind == .photo or item.gallery) return .video;
        if (item.kind == .track and format == .video) return .mp3;
        return format;
    }
};

pub const Preview = struct {
    title: []const u8,
    platform: Platform,
    source: []const u8,
    collection: bool = false,
    items: []const Item,
    capabilities: ?@import("profile.zig").Capabilities = null,
};
