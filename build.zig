const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.option([]const u8, "electrobun-sdk", "Electrobun Zig SDK path") orelse
        @panic("Build through Hutch to resolve the Electrobun SDK");
    const electrobun = b.createModule(.{
        .root_source_file = .{ .cwd_relative = sdk },
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{
        .name = "main",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "electrobun", .module = electrobun }},
        }),
    });
    b.installArtifact(exe);
    const automation = b.step("automation", "Build the console client and background engine");
    inline for (.{ .{ "lmm", "src/cli.zig" }, .{ "lmm-engine", "src/engine_main.zig" } }) |entry| {
        const tool = b.addExecutable(.{
            .name = entry[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(entry[1]),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "electrobun", .module = electrobun }},
            }),
        });
        tool.root_module.linkSystemLibrary("advapi32", .{});
        const install = b.addInstallArtifact(tool, .{});
        b.getInstallStep().dependOn(&install.step);
        automation.dependOn(&install.step);
    }
    exe.root_module.linkSystemLibrary("advapi32", .{});
}
