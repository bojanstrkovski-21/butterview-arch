const std = @import("std");

pub fn build(b: *std.Build) void {
    // Baseline x86-64 unless told otherwise: a binary built here must run
    // on every machine it is copied to, not only this one's CPU.
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "strip debug info from the binary") orelse (optimize != .debug);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });

    // SDL3 normally comes from the system's -dev packages. -Dlocal-sdl uses
    // the same Debian packages unpacked into .deps/ next to the source, so
    // it builds and runs without installing anything.
    const local = b.option(bool, "local-sdl", "use SDL3 unpacked in .deps/") orelse false;

    // The C headers in src/c.h become the "c" module, found the same way.
    const c_hdr = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (local) c_hdr.addIncludePath(b.path(".deps/usr/include"));
    for ([_][]const u8{ "SDL3", "SDL3_image", "SDL3_ttf", "turbojpeg" }) |lib| {
        c_hdr.linkSystemLibrary(lib, .{ .use_pkg_config = if (local) .no else .yes });
    }
    c_hdr.linkSystemLibrary("dbus-1", .{ .use_pkg_config = .yes });
    mod.addImport("c", c_hdr.createModule());

    if (local) {
        mod.addIncludePath(b.path(".deps/usr/include"));
        mod.addLibraryPath(b.path(".deps/usr/lib/x86_64-linux-gnu"));
        mod.addRPath(b.path(".deps/usr/lib/x86_64-linux-gnu"));
    }
    mod.linkSystemLibrary("SDL3", .{ .use_pkg_config = if (local) .no else .yes });
    mod.linkSystemLibrary("SDL3_image", .{ .use_pkg_config = if (local) .no else .yes });
    mod.linkSystemLibrary("SDL3_ttf", .{ .use_pkg_config = if (local) .no else .yes });
    mod.linkSystemLibrary("turbojpeg", .{ .use_pkg_config = if (local) .no else .yes });
    // The desktop portal (color scheme, accent, set the wallpaper) is a
    // D-Bus call; libdbus is the library every desktop already has.
    mod.linkSystemLibrary("dbus-1", .{ .use_pkg_config = .yes });

    // The version the binary reports (--version, ? help, window metadata).
    // Package builds pass -Dversion=<tag>; local builds ask git describe and
    // fall back to the current release line when built outside git.
    const version = b.option([]const u8, "version", "version string reported by --version") orelse blk: {
        var code: u8 = 0;
        if (b.runAllowFail(&.{ "git", "describe", "--tags", "--dirty" }, &code, .ignore)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                break :blk if (trimmed[0] == 'v') trimmed[1..] else trimmed;
            }
        } else |_| {}
        break :blk "0.6.3-dev";
    };
    const opts = b.addOptions();
    opts.addOption([:0]const u8, "version", b.allocator.dupeSentinel(u8, version, 0) catch @panic("oom"));
    mod.addOptions("build_options", opts);

    const exe = b.addExecutable(.{ .name = "butterview", .root_module = mod });
    // Position-independent, as Debian expects of every binary (hardening).
    exe.pie = true;
    b.installArtifact(exe);
}
