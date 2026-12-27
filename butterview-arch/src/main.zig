// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Drew (justaguylinux)

//! butterview: a small image viewer.
//!
//! The image, a strip of the folder's thumbnails across the top, and a status
//! line. SDL3 opens the window, decodes the files and draws; this program is
//! the part in between: which image, how big, where. Decoding happens on
//! worker threads, so moving through a folder never waits on a file.
//!
//!   butterview [file-or-folder]
//!
//! Without a screen (for checking a change):
//!   butterview --shot out.png [--size 1280x800] [--goto N] [--zoom 2] path

const std = @import("std");
const c = @import("c");

extern "c" fn realpath(path: [*:0]const u8, resolved_path: [*]u8) ?[*:0]u8;

fn realPath(path: []const u8, out: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    var zbuf: [std.fs.max_path_bytes:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return null;
    const res = realpath(z.ptr, out) orelse return null;
    return std.mem.span(res);
}

fn eprint(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = c.write(2, s.ptr, s.len);
}

const exif = @import("exif.zig");
const gif = @import("gif.zig");
const theme = @import("theme.zig");
const portal = @import("portal.zig");
// -Dversion=... at build time; the package build passes the release tag.
const version = @import("build_options").version;

const gpa = std.heap.c_allocator;

// ================= colors =================

const Rgb = struct { r: u8, g: u8, b: u8 };

/// Six roles. Anything that themes the desktop can write them to
/// $XDG_CONFIG_HOME/butterview/colors.conf; without that file the GTK
/// theme is read; without one the desktop is asked, over the portal,
/// whether it is dark or light and which accent it uses, and one of the
/// two built-in sets is painted with that accent.
const Palette = struct {
    background: Rgb = .{ .r = 0x22, .g = 0x2b, .b = 0x2b },
    surface: Rgb = .{ .r = 0x2e, .g = 0x39, .b = 0x38 },
    text: Rgb = .{ .r = 0xec, .g = 0xe3, .b = 0xd2 },
    muted: Rgb = .{ .r = 0x5f, .g = 0x6e, .b = 0x6c },
    accent: Rgb = .{ .r = 0xfe, .g = 0xb9, .b = 0x39 },
    border: Rgb = .{ .r = 0x34, .g = 0x40, .b = 0x3f },

    const dark: Palette = .{};
    const light: Palette = .{
        .background = .{ .r = 0xf2, .g = 0xf2, .b = 0xf2 },
        .surface = .{ .r = 0xfb, .g = 0xfb, .b = 0xfb },
        .text = .{ .r = 0x2e, .g = 0x34, .b = 0x36 },
        .muted = .{ .r = 0x8c, .g = 0x8f, .b = 0x94 },
        .accent = .{ .r = 0x35, .g = 0x84, .b = 0xe4 },
        .border = .{ .r = 0xd5, .g = 0xd5, .b = 0xd5 },
    };

    fn eql(a: Palette, b: Palette) bool {
        return std.meta.eql(a, b);
    }

    /// The built-in set the desktop's answer picks, with its accent.
    fn fromAppearance(ap: portal.Appearance) Palette {
        var pal: Palette = if (ap.scheme == .light) light else dark;
        if (ap.accent) |a| pal.accent = .{ .r = a.r, .g = a.g, .b = a.b };
        return pal;
    }
};

/// $XDG_CONFIG_HOME, or ~/.config. Looked up once.
var config_dir: ?[]const u8 = null;
fn configDir() []const u8 {
    if (config_dir) |d| return d;
    const d = blk: {
        if (c.SDL_getenv("XDG_CONFIG_HOME")) |x| {
            const xs = std.mem.span(x);
            if (xs.len > 0 and xs[0] == '/') break :blk gpa.dupe(u8, xs) catch "";
        }
        const home = if (c.SDL_getenv("HOME")) |h| std.mem.span(h) else "";
        break :blk std.fmt.allocPrint(gpa, "{s}/.config", .{home}) catch "";
    };
    config_dir = d;
    return d;
}

fn parseHex(s: []const u8) ?Rgb {
    const t = std.mem.trim(u8, s, " \t\r\"'");
    if (t.len != 7 or t[0] != '#') return null;
    const v = std.fmt.parseInt(u32, t[1..], 16) catch return null;
    return .{ .r = @intCast((v >> 16) & 0xff), .g = @intCast((v >> 8) & 0xff), .b = @intCast(v & 0xff) };
}

/// key = value lines; `names` maps a key in the file to a palette role.
fn loadPaletteFile(path: [:0]const u8, pal: *Palette, names: []const [2][]const u8) bool {
    var size: usize = 0;
    const raw = c.SDL_LoadFile(path.ptr, &size) orelse return false;
    defer c.SDL_free(raw);
    const data = @as([*]const u8, @ptrCast(raw))[0..size];
    var lines = std.mem.splitScalar(u8, data, '\n');
    var found: usize = 0;
    while (lines.next()) |line| {
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const rgb = parseHex(line[eq + 1 ..]) orelse continue;
        for (names) |n| {
            if (!std.mem.eql(u8, key, n[0])) continue;
            inline for (@typeInfo(Palette).@"struct".field_names) |name| {
                if (std.mem.eql(u8, n[1], name)) {
                    @field(pal, name) = rgb;
                    found += 1;
                }
            }
        }
    }
    // a file that names none of the roles says nothing
    return found > 0;
}

/// The shell line for the `wallpaper =` setting: the command with the
/// image's path, "$1", added on the end, or as written when it already
/// says where the path goes (`swaybg -i "$1" &`).
fn wallpaperScript(path: [:0]const u8) ?[:0]u8 {
    var size: usize = 0;
    const raw = c.SDL_LoadFile(path.ptr, &size) orelse return null;
    defer c.SDL_free(raw);
    var lines = std.mem.splitScalar(u8, @as([*]const u8, @ptrCast(raw))[0..size], '\n');
    while (lines.next()) |line| {
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), "wallpaper")) continue;
        const cmd = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
        if (cmd.len == 0) return null;
        if (std.mem.find(u8, cmd, "$1") != null) return gpa.dupeSentinel(u8, cmd, 0) catch null;
        return std.fmt.allocPrintSentinel(gpa, "{s} \"$1\"", .{cmd}, 0) catch null;
    }
    return null;
}

// ================= files =================

const exts = [_][]const u8{ "png", "jpg", "jpeg", "webp", "gif", "bmp", "tif", "tiff", "avif", "jxl", "svg", "qoi", "tga" };

fn isImage(name: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
    const ext = name[dot + 1 ..];
    for (exts) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

/// What the clipboard calls a file of this name; null for the formats
/// that have no type other programs would know.
fn clipType(name: []const u8) ?[:0]const u8 {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
    const ext = name[dot + 1 ..];
    const types = [_]struct { []const u8, [:0]const u8 }{
        .{ "png", "image/png" },   .{ "jpg", "image/jpeg" },    .{ "jpeg", "image/jpeg" },
        .{ "webp", "image/webp" }, .{ "gif", "image/gif" },     .{ "bmp", "image/bmp" },
        .{ "tif", "image/tiff" },  .{ "tiff", "image/tiff" },   .{ "avif", "image/avif" },
        .{ "jxl", "image/jxl" },   .{ "svg", "image/svg+xml" },
    };
    for (types) |t| {
        if (std.ascii.eqlIgnoreCase(ext, t[0])) return t[1];
    }
    return null;
}

/// "img2" before "img10", and case does not matter.
/// Hidden files and folders (dot-names) listed or not. `.` or Ctrl-h
/// flips it; remembered between runs.
var show_hidden: bool = false;

/// How the folder is ordered: by name (naturally: img2 before img10),
/// newest first, or oldest first. `s` cycles; remembered between runs.
const SortMode = enum {
    name,
    newest,
    oldest,
    fn label(m: SortMode) []const u8 {
        return switch (m) {
            .name => "by name",
            .newest => "newest first",
            .oldest => "oldest first",
        };
    }
    fn key(m: SortMode) []const u8 {
        return switch (m) {
            .name => "name",
            .newest => "newest",
            .oldest => "oldest",
        };
    }
};

fn itemLess(mode: SortMode, a: Item, b: Item) bool {
    switch (mode) {
        .name => {},
        .newest => if (a.mtime != b.mtime) return a.mtime > b.mtime,
        .oldest => if (a.mtime != b.mtime) return a.mtime < b.mtime,
    }
    return naturalLess({}, a, b);
}

fn naturalLess(_: void, a: Item, b: Item) bool {
    const x = a.name;
    const y = b.name;
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        if (std.ascii.isDigit(x[i]) and std.ascii.isDigit(y[j])) {
            var ni: u64 = 0;
            var nj: u64 = 0;
            while (i < x.len and std.ascii.isDigit(x[i])) : (i += 1) ni = ni *% 10 +% (x[i] - '0');
            while (j < y.len and std.ascii.isDigit(y[j])) : (j += 1) nj = nj *% 10 +% (y[j] - '0');
            if (ni != nj) return ni < nj;
            continue;
        }
        const ca = std.ascii.toLower(x[i]);
        const cb = std.ascii.toLower(y[j]);
        if (ca != cb) return ca < cb;
        i += 1;
        j += 1;
    }
    return x.len < y.len;
}

const ThumbState = enum(u8) { none, loading, ready, failed };

const Item = struct {
    id: u32,
    /// Absolute path. The workers decode from a copy, so it goes with the
    /// item.
    path: [:0]const u8,
    name: []const u8,
    /// when the file was last written (SDL time), for sorting by date
    mtime: i64 = 0,
    thumb: ?*c.SDL_Texture = null,
    thumb_w: f32 = 0,
    thumb_h: f32 = 0,
    thumb_state: ThumbState = .none,
};

// ================= decoding (worker threads) =================

/// What the head of a JPEG says about itself; empty for anything else.
fn readExif(path: [:0]const u8) exif.Info {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return .{};
    const ext = path[dot + 1 ..];
    if (!std.ascii.eqlIgnoreCase(ext, "jpg") and !std.ascii.eqlIgnoreCase(ext, "jpeg")) return .{};
    const io = c.SDL_IOFromFile(path.ptr, "rb") orelse return .{};
    defer _ = c.SDL_CloseIO(io);
    var buf: [131072]u8 = undefined;
    const n = c.SDL_ReadIO(io, &buf, buf.len);
    return exif.parse(buf[0..n]);
}

/// A copy of `s` turned the way the camera meant. Takes ownership of `s`.
fn orient(s: *c.SDL_Surface, o: u8) *c.SDL_Surface {
    if (o <= 1 or o > 8) return s;
    const w: usize = @intCast(s.w);
    const h: usize = @intCast(s.h);
    const swap = o >= 5;
    const out = c.SDL_CreateSurface(@intCast(if (swap) h else w), @intCast(if (swap) w else h), c.SDL_PIXELFORMAT_RGBA32) orelse return s;
    const sp: [*]const u8 = @ptrCast(s.pixels.?);
    const dp: [*]u8 = @ptrCast(out.*.pixels.?);
    const spitch: usize = @intCast(s.pitch);
    const dpitch: usize = @intCast(out.*.pitch);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const srow: [*]const u32 = @ptrCast(@alignCast(sp + y * spitch));
        var x: usize = 0;
        while (x < w) : (x += 1) {
            var dx: usize = x;
            var dy: usize = y;
            switch (o) {
                2 => dx = w - 1 - x,
                3 => {
                    dx = w - 1 - x;
                    dy = h - 1 - y;
                },
                4 => dy = h - 1 - y,
                5 => {
                    dx = y;
                    dy = x;
                },
                6 => {
                    dx = h - 1 - y;
                    dy = x;
                },
                7 => {
                    dx = h - 1 - y;
                    dy = w - 1 - x;
                },
                8 => {
                    dx = y;
                    dy = w - 1 - x;
                },
                else => {},
            }
            const drow: [*]u32 = @ptrCast(@alignCast(dp + dy * dpitch));
            drow[dx] = srow[x];
        }
    }
    c.SDL_DestroySurface(s);
    return out;
}

/// Scale down to fit inside max_w x max_h, halving first so a big photo
/// does not turn to sand. Takes ownership of `s`; never scales up.
fn shrink(s: *c.SDL_Surface, max_w: c_int, max_h: c_int) *c.SDL_Surface {
    var cur = s;
    while (cur.w >= max_w * 4 and cur.h >= max_h * 4) {
        const half = c.SDL_ScaleSurface(cur, @divTrunc(cur.w, 2), @divTrunc(cur.h, 2), c.SDL_SCALEMODE_LINEAR) orelse break;
        c.SDL_DestroySurface(cur);
        cur = half;
    }
    if (cur.w <= max_w and cur.h <= max_h) return cur;
    const fw = @as(f32, @floatFromInt(max_w)) / @as(f32, @floatFromInt(cur.w));
    const fh = @as(f32, @floatFromInt(max_h)) / @as(f32, @floatFromInt(cur.h));
    const f = @min(fw, fh);
    const nw: c_int = @max(1, @as(c_int, @intFromFloat(@as(f32, @floatFromInt(cur.w)) * f)));
    const nh: c_int = @max(1, @as(c_int, @intFromFloat(@as(f32, @floatFromInt(cur.h)) * f)));
    const out = c.SDL_ScaleSurface(cur, nw, nh, c.SDL_SCALEMODE_LINEAR) orelse return cur;
    c.SDL_DestroySurface(cur);
    return out;
}

const Decoded = struct {
    surface: *c.SDL_Surface,
    /// The image's real size, which the surface may be smaller than.
    src_w: c_int,
    src_h: c_int,
    has_alpha: bool = false,
};

fn isJpeg(path: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return false;
    const ext = path[dot + 1 ..];
    return std.ascii.eqlIgnoreCase(ext, "jpg") or std.ascii.eqlIgnoreCase(ext, "jpeg");
}

fn isSvg(path: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return false;
    return std.ascii.eqlIgnoreCase(path[dot + 1 ..], "svg");
}

fn isWebp(path: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return false;
    return std.ascii.eqlIgnoreCase(path[dot + 1 ..], "webp");
}

/// True if an RGBA32 surface actually contains any translucent pixel.
/// Short-circuits on the first alpha < 255 pixel.
fn surfaceHasAlpha(s: *const c.SDL_Surface) bool {
    const px: [*]const u8 = @ptrCast(s.pixels orelse return false);
    const w: usize = @intCast(s.w);
    const h: usize = @intCast(s.h);
    const pitch: usize = @intCast(s.pitch);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const row = px + y * pitch;
        var x: usize = 0;
        while (x < w) : (x += 1) {
            if (row[x * 4 + 3] < 255) return true;
        }
    }
    return false;
}

/// Map (rot, flip_h) — where source is flipped horizontally then rotated
/// `rot * 90°` CW — to the equivalent EXIF orientation 1..8.
fn xformExif(rot: u2, flip_h: bool) u8 {
    if (!flip_h) return switch (rot) {
        0 => 1,
        1 => 6,
        2 => 3,
        3 => 8,
    };
    return switch (rot) {
        0 => 2,
        1 => 7,
        2 => 4,
        3 => 5,
    };
}

/// Lossless JPEG rotation/flip on DCT blocks via libjpeg-turbo. Only runs when
/// the file has no EXIF rotation of its own (orientation == 1) and its
/// dimensions are MCU-aligned (TJXOPT_PERFECT); otherwise returns false so
/// the caller falls back to full decode + encode with exact dimensions.
fn losslessTransformJpeg(src_path: [:0]const u8, dst_path: [:0]const u8, rot: u2, flip_h: bool) bool {
    if (rot == 0 and !flip_h) return false;
    var size: usize = 0;
    const raw = c.SDL_LoadFile(src_path.ptr, &size) orelse return false;
    defer c.SDL_free(raw);
    const bytes = @as([*]const u8, @ptrCast(raw))[0..@min(size, 131072)];
    if (exif.parse(bytes).orientation != 1) return false;
    const tj = c.tjInitTransform() orelse return false;
    defer _ = c.tjDestroy(tj);
    var xform: c.tjtransform = std.mem.zeroes(c.tjtransform);
    xform.op = if (!flip_h) switch (rot) {
        1 => c.TJXOP_ROT90,
        2 => c.TJXOP_ROT180,
        3 => c.TJXOP_ROT270,
        else => return false,
    } else switch (rot) {
        0 => c.TJXOP_HFLIP,
        1 => c.TJXOP_TRANSVERSE,
        2 => c.TJXOP_VFLIP,
        3 => c.TJXOP_TRANSPOSE,
    };
    xform.options = c.TJXOPT_PERFECT;
    var dst_buf: [*c]u8 = null;
    var dst_size: c_ulong = 0;
    if (c.tjTransform(tj, @ptrCast(raw), @intCast(size), 1, &dst_buf, &dst_size, &xform, 0) != 0) return false;
    defer if (dst_buf != null) c.tjFree(dst_buf);
    if (dst_buf == null or dst_size == 0) return false;
    return c.SDL_SaveFile(dst_path.ptr, dst_buf, @intCast(dst_size));
}

/// A JPEG, decoded no larger than it has to be. libjpeg-turbo can hand back
/// a half, quarter or eighth-size picture for a fraction of the work, which
/// is the difference between a thumbnail of a camera photo taking 3 ms and
/// taking 60. `want` is the long side the caller needs.
fn decodeJpeg(path: [:0]const u8, want: c_int, tj_reuse: ?c.tjhandle, fast: bool) ?Decoded {
    var size: usize = 0;
    const raw = c.SDL_LoadFile(path.ptr, &size) orelse return null;
    defer c.SDL_free(raw);
    const tj = tj_reuse orelse (c.tjInitDecompress() orelse return null);
    defer if (tj_reuse == null) {
        _ = c.tjDestroy(tj);
    };
    var w: c_int = 0;
    var h: c_int = 0;
    var subsamp: c_int = 0;
    var space: c_int = 0;
    if (c.tjDecompressHeader3(tj, @ptrCast(raw), @intCast(size), &w, &h, &subsamp, &space) != 0) return null;

    // the smallest scale whose long side still covers what is wanted
    var out_w = w;
    var out_h = h;
    var n: c_int = 0;
    const factors = c.tjGetScalingFactors(&n);
    if (factors != null) {
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const f = factors[k];
            if (f.num > f.denom) continue;
            const sw = @divTrunc(w * f.num + f.denom - 1, f.denom);
            const sh = @divTrunc(h * f.num + f.denom - 1, f.denom);
            if (@max(sw, sh) >= want and sw < out_w) {
                out_w = sw;
                out_h = sh;
            }
        }
    }
    const surf = c.SDL_CreateSurface(out_w, out_h, c.SDL_PIXELFORMAT_RGBA32) orelse return null;
    const flags: c_int = if (fast) (c.TJFLAG_FASTDCT | c.TJFLAG_FASTUPSAMPLE) else 0;
    if (c.tjDecompress2(tj, @ptrCast(raw), @intCast(size), @ptrCast(surf.*.pixels), out_w, surf.*.pitch, out_h, c.TJPF_RGBA, flags) != 0) {
        c.SDL_DestroySurface(surf);
        return null;
    }
    // Parse EXIF orientation from the buffer already loaded — avoids a second open/read.
    const bytes = @as([*]const u8, @ptrCast(raw))[0..@min(size, 131072)];
    const o = exif.parse(bytes).orientation;
    const oriented = orient(surf, o);
    if (o >= 5) std.mem.swap(c_int, &w, &h);
    return .{ .surface = oriented, .src_w = w, .src_h = h };
}

/// Decode a file into an upright RGBA surface whose long side is at least
/// `want` (or the whole image, when it is smaller than that).
fn decodeEx(path: [:0]const u8, want: c_int, tj_reuse: ?c.tjhandle, fast: bool) ?Decoded {
    if (isJpeg(path)) {
        if (decodeJpeg(path, want, tj_reuse, fast)) |ok| return ok;
    }
    return decodeAny(path, want);
}

fn decode(path: [:0]const u8, want: c_int) ?Decoded {
    return decodeEx(path, want, null, false);
}

/// A GIF's first frame, by the decoder that plays them. SDL_image never
/// gets a GIF: 3.2.4 (Debian 13) crashes on some damaged ones.
fn decodeGif(path: [:0]const u8) ?Decoded {
    var n: usize = 0;
    const file = c.SDL_LoadFile(path.ptr, &n) orelse return null;
    defer c.SDL_free(file);
    var dec = gif.Decoder.init(gpa, @as([*]const u8, @ptrCast(file))[0..n]) catch return null;
    defer dec.deinit();
    _ = dec.next() orelse return null;
    const s: *c.SDL_Surface = c.SDL_CreateSurface(dec.w, dec.h, c.SDL_PIXELFORMAT_RGBA32) orelse return null;
    const px: [*]u8 = @ptrCast(s.pixels.?);
    const pitch: usize = @intCast(s.pitch);
    const row = @as(usize, dec.w) * 4;
    for (0..dec.h) |y| @memcpy(px[y * pitch ..][0..row], dec.canvas[y * row ..][0..row]);
    return .{ .surface = s, .src_w = s.w, .src_h = s.h, .has_alpha = surfaceHasAlpha(s) };
}

/// Whether the file is a GIF by its first bytes, whatever it is called:
/// SDL_image goes by those too.
fn hasGifMagic(path: [:0]const u8) bool {
    const io = c.SDL_IOFromFile(path.ptr, "rb") orelse return false;
    defer _ = c.SDL_CloseIO(io);
    var magic: [3]u8 = undefined;
    return c.SDL_ReadIO(io, &magic, magic.len) == magic.len and std.mem.eql(u8, &magic, "GIF");
}

/// Everything SDL_image reads, at full size (and JPEGs libjpeg-turbo's
/// quick path would not take, CMYK among them). SVGs are rasterized to
/// `want` so icons and vectors stay crisp; animated WebPs fall back to
/// `IMG_LoadAnimation` for their first frame.
fn decodeAny(path: [:0]const u8, want: c_int) ?Decoded {
    if (hasGifMagic(path)) return decodeGif(path);
    const raw: *c.SDL_Surface = blk: {
        if (isSvg(path)) {
            if (c.SDL_IOFromFile(path.ptr, "rb")) |io| {
                defer _ = c.SDL_CloseIO(io);
                const target_w: c_int = std.math.clamp(want, 64, 2048);
                if (c.IMG_LoadSizedSVG_IO(io, target_w, 0)) |svg| break :blk svg;
            }
        }
        if (c.IMG_Load(path.ptr)) |img| break :blk img;
        if (isWebp(path)) {
            var pi: c.SDL_PathInfo = undefined;
            if (c.SDL_GetPathInfo(path.ptr, &pi) and pi.size > 0 and pi.size <= 8 * 1024 * 1024) {
                if (c.IMG_LoadAnimation(path.ptr)) |anim| {
                    defer c.IMG_FreeAnimation(anim);
                    if (anim.*.count > 0 and anim.*.frames != null and anim.*.frames[0] != null) {
                        if (c.SDL_ConvertSurface(anim.*.frames[0], c.SDL_PIXELFORMAT_RGBA32)) |f0| break :blk f0;
                    }
                }
            }
        }
        return null;
    };
    const details = c.SDL_GetPixelFormatDetails(raw.format);
    const maybe_alpha = (details == null or details.*.Amask != 0 or c.SDL_GetSurfacePalette(raw) != null or c.SDL_SurfaceHasColorKey(raw));
    const rgba: *c.SDL_Surface = if (raw.format == c.SDL_PIXELFORMAT_RGBA32) raw else blk: {
        const conv = c.SDL_ConvertSurface(raw, c.SDL_PIXELFORMAT_RGBA32) orelse {
            c.SDL_DestroySurface(raw);
            return null;
        };
        c.SDL_DestroySurface(raw);
        break :blk conv;
    };
    const s: *c.SDL_Surface = if (isJpeg(path)) orient(rgba, readExif(path).orientation) else rgba;
    const has_alpha = maybe_alpha and !isJpeg(path) and surfaceHasAlpha(s);
    return .{ .surface = s, .src_w = s.w, .src_h = s.h, .has_alpha = has_alpha };
}

fn isGif(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    return std.ascii.eqlIgnoreCase(name[dot + 1 ..], "gif");
}

/// A playing GIF: a thread decodes frames a few ahead of what is shown,
/// into a small ring, so a long animation costs a handful of frames of
/// memory rather than all of them, and the first frame is there at once.
const Anim = struct {
    mutex: *c.SDL_Mutex,
    cond: *c.SDL_Condition,
    thread: ?*c.SDL_Thread = null,
    file: *anyopaque,
    dec: gif.Decoder,
    ring: [3][]u8,
    delays: [3]u32 = @splat(0),
    head: usize = 0,
    count: usize = 0,
    produced: usize = 0,
    quit: bool = false,
    /// The thread has stopped (one frame in the file, or no more readable):
    /// nothing comes after what is in the ring.
    single: bool = false,

    fn create(path: [:0]const u8) ?*Anim {
        var n: usize = 0;
        const file = c.SDL_LoadFile(path.ptr, &n) orelse return null;
        const bytes = @as([*]u8, @ptrCast(file))[0..n];
        var dec = gif.Decoder.init(gpa, bytes) catch {
            c.SDL_free(file);
            return null;
        };
        const a = gpa.create(Anim) catch {
            dec.deinit();
            c.SDL_free(file);
            return null;
        };
        const mutex = c.SDL_CreateMutex() orelse {
            dec.deinit();
            c.SDL_free(file);
            gpa.destroy(a);
            return null;
        };
        const cond = c.SDL_CreateCondition() orelse {
            c.SDL_DestroyMutex(mutex);
            dec.deinit();
            c.SDL_free(file);
            gpa.destroy(a);
            return null;
        };
        a.* = .{ .mutex = mutex, .cond = cond, .file = file, .dec = dec, .ring = @splat(&.{}) };
        for (&a.ring) |*r| {
            r.* = gpa.alloc(u8, a.dec.canvas.len) catch {
                a.destroy();
                return null;
            };
        }
        // the first frame now, so the picture is there the moment the
        // slot is filled; the thread takes over from the second
        if (!a.decodeOne()) {
            a.destroy();
            return null;
        }
        a.thread = c.SDL_CreateThreadRuntime(animWorker, "gif", a, null, null);
        return a;
    }

    fn destroy(a: *Anim) void {
        c.SDL_LockMutex(a.mutex);
        a.quit = true;
        _ = c.SDL_BroadcastCondition(a.cond);
        c.SDL_UnlockMutex(a.mutex);
        if (a.thread) |t| c.SDL_WaitThread(t, null);
        c.SDL_DestroyCondition(a.cond);
        c.SDL_DestroyMutex(a.mutex);
        for (a.ring) |r| {
            if (r.len > 0) gpa.free(r);
        }
        a.dec.deinit();
        c.SDL_free(a.file);
        gpa.destroy(a);
    }

    /// Decode the next frame (looping) into the free ring slot. False
    /// when the file holds a single frame, or nothing readable at all.
    fn decodeOne(a: *Anim) bool {
        const slot = (a.head + a.count) % a.ring.len;
        const fr = a.dec.next() orelse blk: {
            if (a.produced <= 1) return false;
            a.dec.rewind();
            break :blk a.dec.next() orelse return false;
        };
        @memcpy(a.ring[slot], a.dec.canvas);
        a.delays[slot] = fr.delay;
        c.SDL_LockMutex(a.mutex);
        a.count += 1;
        a.produced += 1;
        c.SDL_UnlockMutex(a.mutex);
        return true;
    }

    /// The oldest ready frame, to copy into the texture; null when the
    /// thread has not caught up.
    fn peek(a: *Anim) ?usize {
        c.SDL_LockMutex(a.mutex);
        defer c.SDL_UnlockMutex(a.mutex);
        return if (a.count > 0) a.head else null;
    }

    fn release(a: *Anim) void {
        c.SDL_LockMutex(a.mutex);
        a.head = (a.head + 1) % a.ring.len;
        a.count -= 1;
        _ = c.SDL_BroadcastCondition(a.cond);
        c.SDL_UnlockMutex(a.mutex);
    }
};

fn animWorker(data: ?*anyopaque) callconv(.c) c_int {
    const a: *Anim = @ptrCast(@alignCast(data.?));
    while (true) {
        c.SDL_LockMutex(a.mutex);
        while (a.count == a.ring.len and !a.quit) _ = c.SDL_WaitCondition(a.cond, a.mutex);
        if (a.quit) {
            c.SDL_UnlockMutex(a.mutex);
            return 0;
        }
        c.SDL_UnlockMutex(a.mutex);
        if (!a.decodeOne()) {
            c.SDL_LockMutex(a.mutex);
            a.single = true;
            c.SDL_UnlockMutex(a.mutex);
            return 0;
        }
    }
}

const JobKind = enum { full, thumb, count };

const Done = struct {
    kind: JobKind,
    id: u32,
    surface: ?*c.SDL_Surface,
    /// Size of the file's image before any shrinking (full only).
    src_w: c_int = 0,
    src_h: c_int = 0,
    /// A GIF with frames to play; `surface` is then null.
    anim: ?*Anim = null,
    /// True when decoded as a static first frame of a GIF (neighbor prefetch).
    is_gif: bool = false,
    /// True when the image contains transparent pixels.
    has_alpha: bool = false,
};

const CountReq = struct {
    gen: u32,
    path: [:0]u8,
};

const CountDone = struct {
    gen: u32,
    path: []u8,
    count: usize,
};

/// A full image to decode, no larger than `limit` pixels on its long side.
const Want = struct { id: u32 = 0, limit: c_int = 0, play: bool = false };

const thumb_px_h = 144;
const thumb_px_w = 256;
/// Thumbnail textures kept per folder (~25-30 MB), more only when the
/// folder view shows more at once.
const thumb_cache_max: usize = 200;
/// Thumbnails made on each side of the current image / grid center, again
/// more when the folder view shows more.
const thumb_prefetch_radius: usize = 60;

/// Everything the workers share with the main thread, under one mutex.
const Shared = struct {
    mutex: *c.SDL_Mutex,
    cond: *c.SDL_Condition,
    quit: bool = false,
    /// What the main thread would like next: these ids, in this order.
    want_full: [4]Want = @splat(.{}),
    want_full_n: usize = 0,
    /// Thumbnails still to make, nearest the current image first.
    want_thumb: std.ArrayList(u32) = .empty,
    /// Folder image counts queued for Folder View nodes (never stalls UI).
    count_req: std.ArrayList(CountReq) = .empty,
    count_done: std.ArrayList(CountDone) = .empty,
    busy_count: u32 = 0,
    /// id -> the item's path, for the workers, who copy it before letting
    /// go of the mutex. An id leaves here before its item does.
    paths: std.AutoHashMapUnmanaged(u32, [:0]const u8) = .empty,
    /// Being decoded right now, so two workers do not take the same file.
    busy_full: [8]u32 = @splat(0),
    /// Thumbnails being made, so a new wish list does not ask again.
    busy_thumb: [8]u32 = @splat(0),
    done: std.ArrayList(Done) = .empty,
    max_texture: c_int = 8192,
    thumb_w_max: c_int = 192,
    thumb_h_max: c_int = 108,
    wake_event: u32 = 0,

    /// A worker is making this thumbnail, or has made it and it waits in
    /// `done`. Under the mutex.
    fn thumbTaken(sh: *const Shared, id: u32) bool {
        for (sh.busy_thumb) |b| if (b == id) return true;
        for (sh.done.items) |d| if (d.kind == .thumb and d.id == id) return true;
        return false;
    }

    fn clearCounts(sh: *Shared) void {
        for (sh.count_req.items) |r| gpa.free(r.path);
        sh.count_req.clearRetainingCapacity();
    }
};

const Job = struct {
    kind: JobKind,
    id: u32 = 0,
    limit: c_int = 0,
    play: bool = false,
    count_gen: u32 = 0,
    count_path: ?[:0]u8 = null,
};

fn takeJob(sh: *Shared) ?Job {
    var k: usize = 0;
    outer: while (k < sh.want_full_n) : (k += 1) {
        const id = sh.want_full[k].id;
        const limit = sh.want_full[k].limit;
        const play = sh.want_full[k].play;
        for (sh.busy_full) |b| {
            if (b == id) continue :outer;
        }
        for (&sh.busy_full) |*b| {
            if (b.* == 0) {
                b.* = id;
                break;
            }
        }
        // drop it from the wish list; the result or a new wish replaces it
        var m = k;
        while (m + 1 < sh.want_full_n) : (m += 1) sh.want_full[m] = sh.want_full[m + 1];
        sh.want_full_n -= 1;
        return .{ .kind = .full, .id = id, .limit = limit, .play = play };
    }
    if (sh.count_req.items.len > 0) {
        const req = sh.count_req.orderedRemove(0);
        sh.busy_count += 1;
        return .{ .kind = .count, .count_gen = req.gen, .count_path = req.path };
    }
    if (sh.want_thumb.items.len > 0) {
        const id = sh.want_thumb.orderedRemove(0);
        for (&sh.busy_thumb) |*b| {
            if (b.* == 0) {
                b.* = id;
                break;
            }
        }
        return .{ .kind = .thumb, .id = id };
    }
    return null;
}

fn worker(data: ?*anyopaque) callconv(.c) c_int {
    const sh: *Shared = @ptrCast(@alignCast(data.?));
    const tj = c.tjInitDecompress();
    defer if (tj != null) {
        _ = c.tjDestroy(tj);
    };
    while (true) {
        c.SDL_LockMutex(sh.mutex);
        var job = takeJob(sh);
        while (job == null and !sh.quit) {
            _ = c.SDL_WaitCondition(sh.cond, sh.mutex);
            job = takeJob(sh);
        }
        if (sh.quit) {
            c.SDL_UnlockMutex(sh.mutex);
            return 0;
        }
        const j = job.?;
        if (j.kind == .count) {
            c.SDL_UnlockMutex(sh.mutex);
            const cpath = j.count_path.?;
            const cnt = FolderView.countImages(cpath, FolderView.scan_cap);
            const res_path = gpa.dupe(u8, cpath) catch null;
            gpa.free(cpath);
            c.SDL_LockMutex(sh.mutex);
            sh.busy_count -|= 1;
            if (res_path) |rp| {
                sh.count_done.append(gpa, .{ .gen = j.count_gen, .path = rp, .count = cnt }) catch gpa.free(rp);
            }
            c.SDL_UnlockMutex(sh.mutex);
            var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
            ev.type = sh.wake_event;
            _ = c.SDL_PushEvent(&ev);
            continue;
        }
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path: ?[:0]u8 = if (sh.paths.get(j.id)) |p| std.fmt.bufPrintSentinel(&path_buf, "{s}", .{p}, 0) catch null else null;
        const tw_max = sh.thumb_w_max;
        const th_max = sh.thumb_h_max;
        c.SDL_UnlockMutex(sh.mutex);

        var out: Done = .{ .kind = j.kind, .id = j.id, .surface = null };
        if (path) |p| {
            const want: c_int = if (j.kind == .full) j.limit else tw_max;
            const gif_file = isGif(p);
            if (j.kind == .full and j.play and gif_file) out.anim = Anim.create(p);
            if (out.anim) |an| {
                out.src_w = an.dec.w;
                out.src_h = an.dec.h;
                // Check first frame for transparency
                var i: usize = 3;
                while (i < an.dec.canvas.len) : (i += 4) {
                    if (an.dec.canvas[i] < 255) {
                        out.has_alpha = true;
                        break;
                    }
                }
            } else if (decodeEx(p, want, tj, j.kind == .thumb)) |d| {
                out.src_w = d.src_w;
                out.src_h = d.src_h;
                // asked to play and it would not (a PNG named .gif): a still,
                // or plan() would ask for it again forever
                out.is_gif = j.kind == .full and gif_file and !j.play;
                out.has_alpha = d.has_alpha;
                out.surface = switch (j.kind) {
                    .full => shrink(d.surface, j.limit, j.limit),
                    .thumb => shrink(d.surface, tw_max, th_max),
                    .count => unreachable,
                };
            }
        }

        c.SDL_LockMutex(sh.mutex);
        for (if (j.kind == .full) &sh.busy_full else &sh.busy_thumb) |*b| {
            if (b.* == j.id) b.* = 0;
        }
        sh.done.append(gpa, out) catch {
            if (out.surface) |s| c.SDL_DestroySurface(s);
            if (out.anim) |an| an.destroy();
        };
        c.SDL_UnlockMutex(sh.mutex);

        var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
        ev.type = sh.wake_event;
        _ = c.SDL_PushEvent(&ev);
    }
}

// ================= the viewer =================

const Full = struct {
    id: u32 = 0,
    tex: ?*c.SDL_Texture = null,
    /// The file's real size, which the texture may be smaller than.
    w: f32 = 0,
    h: f32 = 0,
    /// The texture's own width, and whether it holds every pixel of the file.
    tex_w: f32 = 0,
    whole: bool = false,
    failed: bool = false,
    /// A playing GIF: `tex` is streamed, and the next frame is due at
    /// `next_at` (SDL ticks).
    anim: ?*Anim = null,
    next_at: u64 = 0,
    /// True when this slot holds a static first frame of a GIF whose animation
    /// was deferred/stopped while off-screen.
    is_gif: bool = false,
    has_alpha: bool = false,
    paused: bool = false,

    fn animated(f: *const Full) bool {
        return f.anim != null;
    }

    /// Stop background GIF decoding while keeping the frame texture in cache.
    fn stopAnim(f: *Full) void {
        if (f.anim) |an| {
            an.destroy();
            f.anim = null;
            f.is_gif = true;
            f.paused = false;
        }
    }

    /// Let go of the textures and become empty.
    fn clear(f: *Full) void {
        if (f.anim) |an| an.destroy();
        if (f.tex) |t| c.SDL_DestroyTexture(t);
        f.* = .{};
    }

    /// Put up whichever frame is due at `now`, true if it changed.
    fn advance(f: *Full, now: u64) bool {
        if (f.paused) return false;
        return f.advanceForce(now);
    }

    /// Upload the next decoded GIF frame immediately (used by advance and frame-step).
    fn advanceForce(f: *Full, now: u64) bool {
        const an = f.anim orelse return false;
        if (!f.paused and now < f.next_at) return false;
        const slot = an.peek() orelse {
            c.SDL_LockMutex(an.mutex);
            const stopped = an.single;
            c.SDL_UnlockMutex(an.mutex);
            if (stopped) {
                // nothing more will come: keep the frame, stop waking
                an.destroy();
                f.anim = null;
                f.is_gif = false;
                return false;
            }
            // the decoder is behind; look again shortly
            f.next_at = now + 5;
            return false;
        };
        _ = c.SDL_UpdateTexture(f.tex, null, an.ring[slot].ptr, @as(c_int, an.dec.w) * 4);
        f.next_at = now + an.delays[slot];
        an.release();
        return true;
    }
};

const CropDrag = enum { none, new, move, n, s, e, w, nw, ne, sw, se };

const crop_bar_labels = [_][]const u8{ "Free", "1:1", "16:9", "16:10", "4:3", "3:2", "21:9", "Flip", "Save", "Cancel" };

const CropRatio = enum {
    free,
    r1_1,
    r16_9,
    r16_10,
    r4_3,
    r3_2,
    r21_9,

    fn pair(cr: CropRatio, portrait: bool) ?[2]u8 {
        const base: [2]u8 = switch (cr) {
            .free => return null,
            .r1_1 => .{ 1, 1 },
            .r16_9 => .{ 16, 9 },
            .r16_10 => .{ 16, 10 },
            .r4_3 => .{ 4, 3 },
            .r3_2 => .{ 3, 2 },
            .r21_9 => .{ 21, 9 },
        };
        return if (portrait) .{ base[1], base[0] } else base;
    }

    fn value(cr: CropRatio, portrait: bool) ?f32 {
        const p = cr.pair(portrait) orelse return null;
        return @as(f32, @floatFromInt(p[0])) / @as(f32, @floatFromInt(p[1]));
    }

    fn next(cr: CropRatio) CropRatio {
        return switch (cr) {
            .free => .r1_1,
            .r1_1 => .r16_9,
            .r16_9 => .r16_10,
            .r16_10 => .r4_3,
            .r4_3 => .r3_2,
            .r3_2 => .r21_9,
            .r21_9 => .free,
        };
    }
};

const CursorKind = enum { default, pointer, crosshair, move, nwse, nesw, ew, ns };

const Cursors = struct {
    cur: CursorKind = .default,
    handles: [8]?*c.SDL_Cursor = @splat(null),

    fn set(cs: *Cursors, kind: CursorKind) void {
        if (cs.cur == kind) return;
        cs.cur = kind;
        const idx = @backingInt(kind);
        if (cs.handles[idx] == null) {
            const sys: c.SDL_SystemCursor = switch (kind) {
                .default => c.SDL_SYSTEM_CURSOR_DEFAULT,
                .pointer => c.SDL_SYSTEM_CURSOR_POINTER,
                .crosshair => c.SDL_SYSTEM_CURSOR_CROSSHAIR,
                .move => c.SDL_SYSTEM_CURSOR_MOVE,
                .nwse => c.SDL_SYSTEM_CURSOR_NWSE_RESIZE,
                .nesw => c.SDL_SYSTEM_CURSOR_NESW_RESIZE,
                .ew => c.SDL_SYSTEM_CURSOR_EW_RESIZE,
                .ns => c.SDL_SYSTEM_CURSOR_NS_RESIZE,
            };
            cs.handles[idx] = c.SDL_CreateSystemCursor(sys);
        }
        if (cs.handles[idx]) |h| _ = c.SDL_SetCursor(h);
    }

    fn deinit(cs: *Cursors) void {
        for (&cs.handles) |*h| {
            if (h.*) |cur| c.SDL_DestroyCursor(cur);
            h.* = null;
        }
    }
};

const HelpRow = struct { key: []const u8 = "", what: []const u8 = "" };

/// The keys, for `?`, as ghee lists them: groups under a heading (a row
/// with no key), in two columns. The --help text says the same.
const help_left = [_]HelpRow{
    .{ .what = "Looking" },
    .{ .key = "wheel  + -", .what = "zoom" },
    .{ .key = "0  1", .what = "fit, actual size" },
    .{ .key = "double-click", .what = "fit or 100%" },
    .{ .key = "drag", .what = "pan" },
    .{ .key = "f  F11", .what = "full screen; Esc leaves it" },
    .{ .key = "t", .what = "thumbnail strip" },
    .{ .key = "i", .what = "image info" },
    .{},
    .{ .what = "Changing" },
    .{ .key = "r  Shift-r", .what = "rotate right, left" },
    .{ .key = "m  Shift-m", .what = "flip horizontal, vertical" },
    .{ .key = "x", .what = "crop (a ratios, Enter saves)" },
    .{ .key = "Ctrl-s", .what = "save a copy" },
    .{ .key = "y  Ctrl-c", .what = "copy to the clipboard" },
    .{ .key = "w", .what = "set as wallpaper" },
    .{ .key = "Del", .what = "move to the trash" },
};
const help_right = [_]HelpRow{
    .{ .what = "Moving" },
    .{ .key = "Left  Right  Space", .what = "previous, next" },
    .{ .key = "Home  End", .what = "first, last" },
    .{ .key = "PgUp  PgDn", .what = "ten at a time" },
    .{ .key = "Backspace  Enter", .what = "folder view; + - size it" },
    .{ .key = "s", .what = "sort: name, newest, oldest" },
    .{ .key = ".  Ctrl-h", .what = "hidden files" },
    .{ .key = "o  Shift-o", .what = "open an image, a folder" },
    .{},
    .{ .what = "Other" },
    .{ .key = "p  ]", .what = "pause GIF, next frame" },
    .{ .key = "right-click", .what = "all of this as a menu" },
    .{ .key = "?  F1", .what = "this list" },
    .{ .key = "q", .what = "quit" },
};
const help_rows = help_left ++ help_right;

const HelpLink = struct { label: []const u8, url: [:0]const u8 };
const help_links = [_]HelpLink{
    .{ .label = "justaguylinux.com", .url = "https://justaguylinux.com" },
    .{ .label = "Butterbian", .url = "https://butterbian.org" },
    .{ .label = "Forum", .url = "https://butterforge.org" },
    .{ .label = "Support", .url = "https://ko-fi.com/justaguylinux" },
};

const InfoRow = struct {
    label: ?*c.SDL_Texture = null,
    value: ?*c.SDL_Texture = null,
    copy_val: ?[:0]u8 = null,
    label_txt: []const u8 = "",
};

const Action = enum { fullscreen, fit, actual, rotate_cw, rotate_ccw, flip_h, flip_v, crop, save, info, thumbs, copy, wallpaper, browse, open, open_folder, folder, trash };

const MenuItem = struct { label: []const u8, hint: []const u8, action: Action };

/// The right-click menu: everything the keys do, for the hand on the mouse.
const menu_items = [_]MenuItem{
    .{ .label = "Full screen", .hint = "f", .action = .fullscreen },
    .{ .label = "Fit to window", .hint = "0", .action = .fit },
    .{ .label = "Actual size", .hint = "1", .action = .actual },
    .{ .label = "Rotate right", .hint = "r", .action = .rotate_cw },
    .{ .label = "Rotate left", .hint = "Shift-r", .action = .rotate_ccw },
    .{ .label = "Flip horizontal", .hint = "m", .action = .flip_h },
    .{ .label = "Crop", .hint = "x", .action = .crop },
    .{ .label = "Save a copy", .hint = "Ctrl-s", .action = .save },
    .{ .label = "Image info", .hint = "i", .action = .info },
    .{ .label = "Thumbnails", .hint = "t", .action = .thumbs },
    .{ .label = "Copy", .hint = "y", .action = .copy },
    .{ .label = "Set as wallpaper", .hint = "w", .action = .wallpaper },
    .{ .label = "Folder view", .hint = "Backspace", .action = .browse },
    .{ .label = "Open an image…", .hint = "o", .action = .open },
    .{ .label = "Open a folder…", .hint = "Shift-o", .action = .open_folder },
    .{ .label = "Show in folder", .hint = "", .action = .folder },
    .{ .label = "Move to trash", .hint = "Del", .action = .trash },
};

const Menu = struct {
    x: f32,
    y: f32,
    w: f32 = 0,
    row_h: f32,
    hover: ?usize = null,
    labels: [menu_items.len]?*c.SDL_Texture = @splat(null),
    hints: [menu_items.len]?*c.SDL_Texture = @splat(null),
};

/// `path` with $HOME as `~`, for showing. A slice of `path` or of a
/// small static buffer.
fn tilde(path: []const u8) []const u8 {
    const S = struct {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
    };
    const home = if (c.SDL_getenv("HOME")) |h| std.mem.span(h) else "";
    if (home.len > 1 and std.mem.startsWith(u8, path, home) and (path.len == home.len or path[home.len] == '/')) {
        const rest = path[home.len..];
        if (rest.len + 1 > S.buf.len) return path;
        S.buf[0] = '~';
        @memcpy(S.buf[1 .. 1 + rest.len], rest);
        return S.buf[0 .. 1 + rest.len];
    }
    return path;
}

/// qimgv's folder view: the folders as a tree down the left, with how
/// many images each holds, and the folder's thumbnails in a grid on the
/// right. The tree is a flat list in display order: expanding a folder
/// inserts its subfolders after it, collapsing removes everything deeper.
const FolderView = struct {
    const Node = struct {
        path: []u8,
        name: []u8,
        depth: u16,
        expanded: bool = false,
        /// images directly inside (counting stops at count_cap)
        count: usize = 0,
        /// false once expanding found no subfolders
        has_sub: bool = true,
        name_tex: ?*c.SDL_Texture = null,
        name_accent: bool = false,
        count_tex: ?*c.SDL_Texture = null,

        fn dropTextures(n: *Node) void {
            if (n.name_tex) |t| c.SDL_DestroyTexture(t);
            if (n.count_tex) |t| c.SDL_DestroyTexture(t);
            n.name_tex = null;
            n.count_tex = null;
        }
    };
    const count_cap: usize = 500;
    /// entries looked at per folder when counting, so a huge folder of
    /// something else does not stall the tree
    const scan_cap: usize = 4000;

    sh: *Shared,
    gen: u32,
    nodes: std.ArrayList(Node) = .empty,
    sel: usize = 0,
    tree_scroll: usize = 0,
    focus: enum { tree, grid } = .tree,
    grid_sel: usize = 0,
    grid_scroll: usize = 0,
    /// Keep the selections in sight; the wheel lets go until the next key.
    follow: bool = true,
    hover_tree: ?usize = null,
    hover_grid: ?usize = null,
    // laid out by drawView, for the mouse and for scrolling
    pane_w: f32 = 0,
    row_h: f32 = 24,
    tree_y: f32 = 0,
    tree_rows: usize = 1,
    grid: c.SDL_FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    cell_w: f32 = 1,
    cell_h: f32 = 1,
    cols: usize = 1,
    grid_rows: usize = 1,
    // cached header & empty-grid text textures so drawView never churns TTF per frame
    head_right_tex: ?*c.SDL_Texture = null,
    head_right_n: usize = std.math.maxInt(usize),
    head_right_sort: SortMode = .name,
    head_dir_tex: ?*c.SDL_Texture = null,
    head_dir_w: f32 = -1,
    head_dir_buf: std.ArrayList(u8) = .empty,
    empty_grid_tex: ?*c.SDL_Texture = null,

    fn dropTextures(v: *FolderView) void {
        for (v.nodes.items) |*n| n.dropTextures();
        if (v.head_right_tex) |t| c.SDL_DestroyTexture(t);
        v.head_right_tex = null;
        v.head_right_n = std.math.maxInt(usize);
        if (v.head_dir_tex) |t| c.SDL_DestroyTexture(t);
        v.head_dir_tex = null;
        v.head_dir_w = -1;
        v.head_dir_buf.clearRetainingCapacity();
        if (v.empty_grid_tex) |t| c.SDL_DestroyTexture(t);
        v.empty_grid_tex = null;
    }

    /// The roots: home, then `/`; the path to `dir` expanded and selected.
    fn init(sh: *Shared, gen: u32, dir: []const u8) ?FolderView {
        var v: FolderView = .{ .sh = sh, .gen = gen };
        const home = if (c.SDL_getenv("HOME")) |h| std.mem.span(h) else "";
        if (home.len > 1) v.addNode(v.nodes.items.len, home, "~", 0) catch return null;
        v.addNode(v.nodes.items.len, "/", "/", 0) catch return null;
        v.reveal(dir);
        c.SDL_LockMutex(sh.mutex);
        _ = c.SDL_BroadcastCondition(sh.cond);
        c.SDL_UnlockMutex(sh.mutex);
        return v;
    }

    fn deinit(v: *FolderView) void {
        v.dropTextures();
        v.head_dir_buf.deinit(gpa);
        for (v.nodes.items) |n| {
            gpa.free(n.path);
            gpa.free(n.name);
        }
        v.nodes.deinit(gpa);
    }

    fn addNode(v: *FolderView, at: usize, path: []const u8, name: []const u8, depth: u16) !void {
        const pth = try gpa.dupe(u8, path);
        errdefer gpa.free(pth);
        const nm = try gpa.dupe(u8, name);
        errdefer gpa.free(nm);
        try v.nodes.insert(gpa, at, .{ .path = pth, .name = nm, .depth = depth, .count = 0 });
        if (gpa.dupeSentinel(u8, pth, 0)) |zp| {
            c.SDL_LockMutex(v.sh.mutex);
            v.sh.count_req.append(gpa, .{ .gen = v.gen, .path = zp }) catch gpa.free(zp);
            c.SDL_UnlockMutex(v.sh.mutex);
        } else |_| {}
    }

    /// Expand `dir`'s ancestors from a root and stand on it.
    fn reveal(v: *FolderView, dir: []const u8) void {
        var root: usize = v.nodes.items.len;
        for (v.nodes.items, 0..) |n, i| {
            if (n.depth == 0 and std.mem.startsWith(u8, dir, n.path) and (dir.len == n.path.len or dir[n.path.len] == '/' or std.mem.eql(u8, n.path, "/"))) {
                root = i;
                break;
            }
        }
        if (root == v.nodes.items.len) return;
        var i = root;
        while (!std.mem.eql(u8, v.nodes.items[i].path, dir)) {
            v.expand(i);
            // the child that is the next step down
            var next: ?usize = null;
            var k = i + 1;
            while (k < v.nodes.items.len and v.nodes.items[k].depth > v.nodes.items[i].depth) : (k += 1) {
                const np = v.nodes.items[k].path;
                if (v.nodes.items[k].depth == v.nodes.items[i].depth + 1 and std.mem.startsWith(u8, dir, np) and (dir.len == np.len or dir[np.len] == '/')) next = k;
            }
            if (next == null) {
                // a hidden folder on the way (the tree leaves those out):
                // it goes in all the same, so the path to here is shown
                const here = v.nodes.items[i].path;
                const rest = if (std.mem.eql(u8, here, "/")) dir[1..] else dir[here.len + 1 ..];
                const end = std.mem.findScalar(u8, rest, '/') orelse rest.len;
                const child = dir[0 .. dir.len - rest.len + end];
                v.nodes.items[i].expanded = true;
                v.nodes.items[i].has_sub = true;
                v.addNode(i + 1, child, rest[0..end], v.nodes.items[i].depth + 1) catch break;
                next = i + 1;
            }
            i = next orelse break;
        }
        v.sel = i;
    }

    fn expand(v: *FolderView, i: usize) void {
        const n = &v.nodes.items[i];
        if (n.expanded or !n.has_sub) return;
        n.expanded = true;
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |x| gpa.free(x);
            names.deinit(gpa);
        }
        const dz = gpa.dupeSentinel(u8, if (std.mem.eql(u8, n.path, "/")) "/." else n.path, 0) catch return;
        defer gpa.free(dz);
        var scan: Scan = .{ .dir = n.path, .names = &names };
        _ = c.SDL_EnumerateDirectory(dz.ptr, scanCb, &scan);
        std.sort.heap([]u8, names.items, {}, nameLess);
        if (names.items.len == 0) {
            v.nodes.items[i].has_sub = false;
            return;
        }
        const depth = v.nodes.items[i].depth + 1;
        for (names.items, 0..) |nm, k| {
            const parent = v.nodes.items[i].path;
            const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ if (std.mem.eql(u8, parent, "/")) "" else parent, nm }) catch return;
            defer gpa.free(full);
            v.addNode(i + 1 + k, full, nm, depth) catch return;
        }
        c.SDL_LockMutex(v.sh.mutex);
        _ = c.SDL_BroadcastCondition(v.sh.cond);
        c.SDL_UnlockMutex(v.sh.mutex);
    }

    fn collapse(v: *FolderView, i: usize) void {
        const depth = v.nodes.items[i].depth;
        v.nodes.items[i].expanded = false;
        while (i + 1 < v.nodes.items.len and v.nodes.items[i + 1].depth > depth) {
            var n = v.nodes.orderedRemove(i + 1);
            n.dropTextures();
            gpa.free(n.path);
            gpa.free(n.name);
        }
        if (v.sel > i) v.sel = i;
    }

    fn toggle(v: *FolderView, i: usize) void {
        if (v.nodes.items[i].expanded) v.collapse(i) else v.expand(i);
    }

    fn parentOf(v: *const FolderView, i: usize) ?usize {
        const depth = v.nodes.items[i].depth;
        if (depth == 0) return null;
        var k = i;
        while (k > 0) : (k -= 1) {
            if (v.nodes.items[k - 1].depth < depth) return k - 1;
        }
        return null;
    }

    fn select(v: *FolderView, i: usize) void {
        if (v.nodes.items.len == 0) return;
        v.sel = @min(i, v.nodes.items.len - 1);
    }

    /// The tree row under the pointer, and whether it is on the arrow.
    fn rowAt(v: *const FolderView, mx: f32, my: f32, ui: f32) ?struct { i: usize, arrow: bool } {
        if (mx >= v.pane_w or my < v.tree_y) return null;
        const r: usize = @intFromFloat(@floor((my - v.tree_y) / v.row_h));
        if (r >= v.tree_rows) return null;
        const i = v.tree_scroll + r;
        if (i >= v.nodes.items.len) return null;
        const indent = @as(f32, @floatFromInt(v.nodes.items[i].depth)) * 16 * ui;
        return .{ .i = i, .arrow = mx < 8 * ui + indent + v.row_h };
    }

    fn cellAt(v: *const FolderView, mx: f32, my: f32, n: usize) ?usize {
        const g = v.grid;
        if (mx < g.x or mx >= g.x + g.w or my < g.y or my >= g.y + g.h) return null;
        const col: usize = @intFromFloat(@floor((mx - g.x) / v.cell_w));
        const row: usize = @intFromFloat(@floor((my - g.y) / v.cell_h));
        if (col >= v.cols or row >= v.grid_rows) return null;
        const i = (v.grid_scroll + row) * v.cols + col;
        return if (i < n) i else null;
    }

    const Scan = struct { dir: []const u8, names: *std.ArrayList([]u8) };

    /// Subfolders of a folder, hidden ones left out unless shown.
    fn scanCb(userdata: ?*anyopaque, dirname: [*c]const u8, fname: [*c]const u8) callconv(.c) c.SDL_EnumerationResult {
        _ = dirname;
        const scan: *Scan = @ptrCast(@alignCast(userdata.?));
        const name = std.mem.span(fname);
        if (name.len == 0 or (name[0] == '.' and !show_hidden)) return c.SDL_ENUM_CONTINUE;
        const full = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ if (std.mem.eql(u8, scan.dir, "/")) "" else scan.dir, name }, 0) catch return c.SDL_ENUM_CONTINUE;
        defer gpa.free(full);
        var info: c.SDL_PathInfo = undefined;
        if (!c.SDL_GetPathInfo(full.ptr, &info) or info.type != c.SDL_PATHTYPE_DIRECTORY) return c.SDL_ENUM_CONTINUE;
        scan.names.append(gpa, gpa.dupe(u8, name) catch return c.SDL_ENUM_CONTINUE) catch {};
        return c.SDL_ENUM_CONTINUE;
    }

    const Count = struct { images: usize = 0, seen: usize = 0, scan: usize };

    /// Images directly in `path`, looking at no more than `scan` entries.
    fn countImages(path: []const u8, scan: usize) usize {
        const z = gpa.dupeSentinel(u8, if (std.mem.eql(u8, path, "/")) "/." else path, 0) catch return 0;
        defer gpa.free(z);
        var cnt: Count = .{ .scan = scan };
        _ = c.SDL_EnumerateDirectory(z.ptr, countCb, &cnt);
        return cnt.images;
    }

    fn countCb(userdata: ?*anyopaque, dirname: [*c]const u8, fname: [*c]const u8) callconv(.c) c.SDL_EnumerationResult {
        _ = dirname;
        const cnt: *Count = @ptrCast(@alignCast(userdata.?));
        const name = std.mem.span(fname);
        cnt.seen += 1;
        if (isImage(name) and (name[0] != '.' or show_hidden)) cnt.images += 1;
        return if (cnt.images >= count_cap or cnt.seen >= cnt.scan) c.SDL_ENUM_SUCCESS else c.SDL_ENUM_CONTINUE;
    }

    fn nameLess(_: void, x: []u8, y: []u8) bool {
        return naturalLess({}, .{ .id = 0, .path = "", .name = x }, .{ .id = 0, .path = "", .name = y });
    }
};

const App = struct {
    /// Null only for the first moments of start-up, while decoding has
    /// already begun and the window is still being made.
    window: ?*c.SDL_Window = null,
    ren: ?*c.SDL_Renderer = null,
    font: ?*c.TTF_Font = null,
    pal: Palette = .{},
    /// Where the colors came from; see findPalette.
    pal_source: enum { none, own, gtk, portal } = .none,
    /// The file that gave them, and its time, so a focus change re-reads
    /// it only when it changed.
    pal_path: ?[]const u8 = null,
    pal_mtime: i64 = 0,
    /// A portal query in flight (appearanceWorker), at most one at a time.
    appearance_pending: bool = false,
    /// The desktop's open dialog is up (openWorker).
    open_pending: bool = false,
    /// The folder view (Backspace), when it is open.
    view: ?FolderView = null,
    /// Thumbnails are fetched outward from here instead of the current
    /// image while the folder view shows a grid of them.
    thumb_center: ?usize = null,
    sort: SortMode = .name,
    /// the grid's thumbnail size, one of thumb_scales
    thumb_scale: f32 = 1,

    items: std.ArrayList(Item) = .empty,
    next_id: u32 = 1,
    cur: usize = 0,
    dir: []const u8 = "",
    /// The name of a file that was asked for but is not an image; the
    /// empty screen says so instead of opening the folder's first image.
    refused: []const u8 = "",
    mtimes_loaded: bool = false,
    minimized: bool = false,
    window_ready: bool = false,
    thumb_count: usize = 0,
    view_gen: u32 = 1,
    last_palette_ms: u64 = 0,
    view_wheel_acc: f32 = 0,
    empty_tex: [3]?*c.SDL_Texture = @splat(null),

    sh: *Shared,
    /// The current image and its immediate neighbors, decoded.
    cache: [3]Full = @splat(.{}),
    /// Reusable scratch buffers for collect() to avoid per-wakeup allocations.
    done_scratch: std.ArrayList(Done) = .empty,
    count_scratch: std.ArrayList(CountDone) = .empty,
    /// The image we have asked every pixel of, 0 for none.
    sharp_id: u32 = 0,

    // view
    fit: bool = true,
    zoom: f32 = 1,
    pan_x: f32 = 0,
    pan_y: f32 = 0,
    dragging: bool = false,
    strip: bool = true,
    // the strip setting to come back to when full screen ends
    strip_before: bool = true,
    strip_scroll: f32 = 0,
    strip_follow: bool = true,

    // sizes, in pixels
    w: f32 = 1280,
    h: f32 = 800,
    density: f32 = 1,
    ui: f32 = 1,

    // status text, re-rendered only when it changes
    status_tex: ?*c.SDL_Texture = null,
    status_text: std.ArrayList(u8) = .empty,
    toast: std.ArrayList(u8) = .empty,
    toast_until: u64 = 0,
    toast_tex: ?*c.SDL_Texture = null,

    dirty: bool = true,

    // tools
    /// Quarter turns clockwise of the image on screen, after optional
    /// horizontal source flip (`flip_h`); the file is untouched until saved.
    rot: u2 = 0,
    flip_h: bool = false,
    info: bool = false,
    info_for: u32 = 0,
    info_hover: ?usize = null,
    info_rows: std.ArrayList(InfoRow) = .empty,
    save_pending: bool = false,
    wallpaper_pending: bool = false,
    menu: ?Menu = null,
    fullscreen: bool = false,
    /// The `?` overlay, and whether the menu or it has ever been opened:
    /// until then the status line says they exist.
    help: bool = false,
    help_tex: [help_rows.len][2]?*c.SDL_Texture = @splat(.{ null, null }),
    help_title: ?*c.SDL_Texture = null,
    help_version: ?*c.SDL_Texture = null,
    help_link_rects: [help_links.len]c.SDL_FRect = @splat(.{ .x = 0, .y = 0, .w = 0, .h = 0 }),
    hover_help_link: ?usize = null,
    hinted: bool = false,
    hint_tex: ?*c.SDL_Texture = null,
    view_hint_tex: ?*c.SDL_Texture = null,
    // where the window was before full screen; SDL moves it to the
    // screen's corner on the way in and leaves it there on the way out
    win_x: c_int = 0,
    win_y: c_int = 0,
    /// Del was pressed; a dialog is up and the next key or click answers it.
    confirm_trash: bool = false,
    /// The picture the question is about.
    confirm_id: u32 = 0,
    confirm_tex: [4]?*c.SDL_Texture = @splat(null),
    confirm_yes: c.SDL_FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    confirm_no: c.SDL_FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// The "Open an image" button of the empty window, for clicks.
    open_btn: c.SDL_FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    crop: bool = false,
    /// The crop rectangle, in pixels of the image as shown (turned or not).
    sel: ?c.SDL_FRect = null,
    sel_anchor: ?[2]f32 = null,
    sel_before: ?c.SDL_FRect = null,
    crop_drag: CropDrag = .none,
    crop_orig: c.SDL_FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    crop_ratio: CropRatio = .free,
    crop_portrait: bool = false,
    crop_bar: c.SDL_FRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    crop_btns: [crop_bar_labels.len]c.SDL_FRect = @splat(.{ .x = 0, .y = 0, .w = 0, .h = 0 }),
    crop_bar_tex: [crop_bar_labels.len]?*c.SDL_Texture = @splat(null),
    crop_bar_hover: ?usize = null,
    cursors: Cursors = .{},
    checker_tex: ?*c.SDL_Texture = null,
    failed_tex: ?*c.SDL_Texture = null,
    failed_for: u32 = 0,

    fn stripH(a: *const App) f32 {
        return if (a.strip and a.items.items.len > 1) @round(92 * a.ui) else 0;
    }
    fn statusH(a: *const App) f32 {
        return if (a.fullscreen) 0 else @round(28 * a.ui);
    }

    // ---------- folder ----------

    /// The folder `it` is in: `a.dir`, unless files from several folders
    /// were named on the command line.
    fn dirOf(it: Item) []const u8 {
        return std.fs.path.dirname(it.path) orelse ".";
    }

    fn addFileEx(a: *App, dir: []const u8, name: []const u8, need_mtime: bool, lock_shared: bool) void {
        if (!isImage(name)) return;
        if (name.len > 0 and name[0] == '.' and !show_hidden) return;
        const path = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, name }, 0) catch return;
        const id = a.next_id;
        a.next_id += 1;
        var mtime: i64 = 0;
        if (need_mtime) {
            var info: c.SDL_PathInfo = undefined;
            if (c.SDL_GetPathInfo(path.ptr, &info)) mtime = info.modify_time;
        }
        a.items.append(gpa, .{ .id = id, .path = path, .name = path[dir.len + 1 ..], .mtime = mtime }) catch {
            gpa.free(path);
            return;
        };
        if (lock_shared) {
            c.SDL_LockMutex(a.sh.mutex);
            a.sh.paths.put(gpa, id, path) catch {};
            c.SDL_UnlockMutex(a.sh.mutex);
        }
    }

    /// A copy has been written: list it, and stand on it if the picture it
    /// was made from is still the one on screen.
    fn saved(a: *App, res: SaveResult) void {
        const src = a.indexOf(res.src_id);
        if (src == null and !std.mem.eql(u8, res.dir, a.dir)) return;
        const here: u32 = if (a.items.items.len > 0) a.items.items[a.cur].id else 0;
        const marked: u32 = if (a.view) |v| (if (v.grid_sel < a.items.items.len) a.items.items[v.grid_sel].id else 0) else 0;
        const stay = a.view != null or a.confirm_trash or src != a.cur;

        const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ res.dir, res.name }) catch return;
        defer gpa.free(full);
        const find = struct {
            fn f(items: []const Item, path: []const u8) ?usize {
                for (items, 0..) |x, i| if (std.mem.eql(u8, x.path, path)) return i;
                return null;
            }
        }.f;
        if (find(a.items.items, full)) |i| {
            // the folder was listed again while the file was half written:
            // forget what was made of that half
            const it = &a.items.items[i];
            if (it.thumb) |t| {
                c.SDL_DestroyTexture(t);
                a.thumb_count -|= 1;
            }
            it.thumb = null;
            it.thumb_state = .none;
            for (&a.cache) |*f| {
                if (f.id == it.id) f.clear();
            }
        } else a.addFile(res.dir, res.name);
        std.sort.heap(Item, a.items.items, a.sort, itemLess);
        if (a.indexOf(here)) |i| a.cur = i;
        if (a.view) |*v| {
            if (a.indexOf(marked)) |i| v.grid_sel = i;
        }
        if (!stay) {
            if (find(a.items.items, full)) |i| a.cur = i;
            a.rot = 0;
            a.flip_h = false;
            a.endCrop();
            a.fit = true;
            a.pan_x = 0;
            a.pan_y = 0;
            a.strip_follow = true;
        }
        a.info_for = 0;
        a.title();
        a.plan();
    }

    fn addFile(a: *App, dir: []const u8, name: []const u8) void {
        a.addFileEx(dir, name, a.mtimes_loaded or a.sort != .name, true);
    }

    fn ensureMtimes(a: *App) void {
        if (a.mtimes_loaded) return;
        for (a.items.items) |*it| {
            var info: c.SDL_PathInfo = undefined;
            it.mtime = if (c.SDL_GetPathInfo(it.path.ptr, &info)) info.modify_time else 0;
        }
        a.mtimes_loaded = true;
    }

    fn enumCb(userdata: ?*anyopaque, dirname: [*c]const u8, fname: [*c]const u8) callconv(.c) c.SDL_EnumerationResult {
        const a: *App = @ptrCast(@alignCast(userdata.?));
        _ = dirname;
        a.addFileEx(a.dir, std.mem.span(fname), a.sort != .name, false);
        return c.SDL_ENUM_CONTINUE;
    }

    /// List the folder of `path` (or `path` itself when it is a folder) and
    /// stand on `path`.
    fn open(a: *App, path: []const u8) void {
        var info: c.SDL_PathInfo = undefined;
        const z = gpa.dupeSentinel(u8, path, 0) catch return;
        defer gpa.free(z);
        const is_dir = c.SDL_GetPathInfo(z.ptr, &info) and info.type == c.SDL_PATHTYPE_DIRECTORY;
        const trimmed = if (path.len > 1) std.mem.trimEnd(u8, path, "/") else path;
        a.dir = gpa.dupe(u8, if (is_dir) trimmed else (std.fs.path.dirname(trimmed) orelse ".")) catch return;
        if (a.refused.len > 0) gpa.free(a.refused);
        a.refused = "";
        a.dropEmpty();
        // A file that is not an image (a PDF double-clicked in a file
        // manager): list nothing, so the empty screen names it.
        if (!is_dir and !isImage(std.fs.path.basename(trimmed))) {
            a.refused = gpa.dupe(u8, std.fs.path.basename(trimmed)) catch "";
            return;
        }
        // SDL trims the trailing slash off the folder it is given, which
        // turns "/" into "" and fails; "/." is the same folder and survives.
        const dz = gpa.dupeSentinel(u8, if (std.mem.eql(u8, a.dir, "/")) "/." else a.dir, 0) catch return;
        defer gpa.free(dz);
        const start_len = a.items.items.len;
        a.mtimes_loaded = a.sort != .name;
        _ = c.SDL_EnumerateDirectory(dz.ptr, enumCb, a);
        // Bulk-register worker paths under one mutex acquisition instead of per-file.
        c.SDL_LockMutex(a.sh.mutex);
        for (a.items.items[start_len..]) |it| {
            a.sh.paths.put(gpa, it.id, it.path) catch {};
        }
        c.SDL_UnlockMutex(a.sh.mutex);
        std.sort.heap(Item, a.items.items, a.sort, itemLess);
        a.cur = 0;
        if (!is_dir) {
            const base = std.fs.path.basename(trimmed);
            for (a.items.items, 0..) |it, i| {
                if (std.mem.eql(u8, it.name, base)) a.cur = i;
            }
        }
    }

    /// Open an explicit list of image files (e.g. multi-selection from a file
    /// manager or `butterview a.jpg b.jpg c.jpg`), preserving command-line order.
    fn openMany(a: *App, paths: []const []const u8) void {
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const start_len = a.items.items.len;
        a.mtimes_loaded = a.sort != .name;
        for (paths) |p| {
            const real = realPath(p, &real_buf) orelse continue;
            const dir = std.fs.path.dirname(real) orelse ".";
            const name = std.fs.path.basename(real);
            if (a.dir.len == 0) a.dir = gpa.dupe(u8, dir) catch "";
            a.addFileEx(dir, name, a.mtimes_loaded, false);
        }
        c.SDL_LockMutex(a.sh.mutex);
        for (a.items.items[start_len..]) |it| {
            a.sh.paths.put(gpa, it.id, it.path) catch {};
        }
        c.SDL_UnlockMutex(a.sh.mutex);
        a.cur = 0;
        // folders, and nothing to show by name: open the first
        if (a.items.items.len == 0) {
            if (a.dir.len > 0) gpa.free(a.dir);
            a.dir = "";
            const first = realPath(paths[0], &real_buf) orelse paths[0];
            a.open(first);
        }
    }

    // ---------- what to decode next ----------

    fn cached(a: *App, id: u32) ?*Full {
        for (&a.cache) |*f| {
            if (f.id == id and (f.tex != null or f.failed)) return f;
        }
        return null;
    }

    /// Thumbnails wanted on each side of the center: all of the folder view
    /// and a row past it.
    fn thumbRadius(a: *const App) usize {
        const v = a.view orelse return thumb_prefetch_radius;
        return @max(thumb_prefetch_radius, (v.grid_rows / 2 + 2) * v.cols);
    }

    /// Keep resident thumbnail textures within `thumb_cache_max`, evicting the
    /// farthest from the current view center.
    fn evictThumbs(a: *App) void {
        const keep = @max(thumb_cache_max, a.thumbRadius() * 2 + 1);
        if (a.thumb_count <= keep) return;
        const n = a.items.items.len;
        if (n == 0) return;
        const center: usize = @min(n - 1, a.thumb_center orelse a.cur);
        while (a.thumb_count > keep) {
            var worst_idx: ?usize = null;
            var worst_dist: usize = 0;
            for (a.items.items, 0..) |it, i| {
                if (it.thumb == null) continue;
                const dist = if (i > center) i - center else center - i;
                if (worst_idx == null or dist > worst_dist) {
                    worst_idx = i;
                    worst_dist = dist;
                }
            }
            const wi = worst_idx orelse break;
            const it = &a.items.items[wi];
            if (it.thumb) |t| c.SDL_DestroyTexture(t);
            it.thumb = null;
            it.thumb_state = .none;
            a.thumb_count -= 1;
        }
    }

    /// Tell the workers what we are looking at: this image first, then the
    /// next and the previous, then the thumbnails nearest to it.
    fn plan(a: *App) void {
        const n = a.items.items.len;
        if (n == 0) return;
        c.SDL_LockMutex(a.sh.mutex);
        defer {
            _ = c.SDL_BroadcastCondition(a.sh.cond);
            c.SDL_UnlockMutex(a.sh.mutex);
        }
        a.sh.want_full_n = 0;
        // Zoomed in past what the screen-sized copy holds: every pixel, now.
        if (a.sharp_id != 0 and a.sharp_id == a.items.items[a.cur].id) {
            a.sh.want_full[0] = .{ .id = a.sharp_id, .limit = a.sh.max_texture, .play = true };
            a.sh.want_full_n = 1;
        }
        // Otherwise a copy the size of the window is all a fitted image
        // needs, and it keeps three decoded photos from costing 300 MB.
        const limit: c_int = @intFromFloat(std.math.clamp(@max(a.w, a.h), 512, @as(f32, @floatFromInt(a.sh.max_texture))));
        // Before the window is created, app.w/h holds full display bounds;
        // decode only the current image now and prefetch neighbors once the
        // actual window size is known.
        const order = if (a.window_ready) &[_]isize{ 0, 1, -1 } else &[_]isize{0};
        for (order) |d| {
            const i = @as(isize, @intCast(a.cur)) + d;
            if (i < 0 or i >= n) continue;
            const id = a.items.items[@intCast(i)].id;
            if (a.cached(id)) |f| {
                // Static GIF frame prefetched earlier: now viewed, start playback.
                if (d == 0 and f.is_gif and !f.animated() and a.sh.want_full_n < a.sh.want_full.len) {
                    a.sh.want_full[a.sh.want_full_n] = .{ .id = id, .limit = limit, .play = true };
                    a.sh.want_full_n += 1;
                }
                continue;
            }
            if (a.sh.want_full_n < a.sh.want_full.len) {
                a.sh.want_full[a.sh.want_full_n] = .{ .id = id, .limit = limit, .play = (d == 0) };
                a.sh.want_full_n += 1;
            }
        }
        // thumbnails: outward from the current one (or the grid's middle),
        // skipped when neither the strip nor the folder view is visible
        a.sh.want_thumb.clearRetainingCapacity();
        if (!a.window_ready) return;
        const thumbs_visible = a.view != null or (a.strip and n > 1);
        if (!thumbs_visible) {
            const it = &a.items.items[a.cur];
            if (a.currentFull() == null and it.thumb_state == .none and !a.sh.thumbTaken(it.id)) {
                a.sh.want_thumb.append(gpa, it.id) catch {};
            }
            return;
        }
        const center: usize = @min(n - 1, a.thumb_center orelse a.cur);
        var step: usize = 0;
        const radius = a.thumbRadius();
        while (step < radius and step < n) : (step += 1) {
            const offs = [_]isize{ @intCast(step), -@as(isize, @intCast(step)) };
            for (offs, 0..) |d, k| {
                if (step == 0 and k == 1) continue;
                const i = @as(isize, @intCast(center)) + d;
                if (i < 0 or i >= n) continue;
                const it = &a.items.items[@intCast(i)];
                if (it.thumb_state == .none and !a.sh.thumbTaken(it.id)) a.sh.want_thumb.append(gpa, it.id) catch {};
            }
        }
    }

    fn indexOf(a: *App, id: u32) ?usize {
        for (a.items.items, 0..) |it, i| {
            if (it.id == id) return i;
        }
        return null;
    }

    /// Take what the workers finished and turn it into textures.
    fn collect(a: *App) void {
        if (a.font == null) {
            c.SDL_LockMutex(a.sh.mutex);
            const f = found_font;
            c.SDL_UnlockMutex(a.sh.mutex);
            if (f) |path| {
                a.font = c.TTF_OpenFont(path.ptr, @round(13 * a.ui));
                a.info_for = 0;
                a.dirty = true;
            }
        }
        c.SDL_LockMutex(a.sh.mutex);
        const ap = found_appearance;
        found_appearance = null;
        const ch = chosen;
        chosen = null;
        const wp_msg = wallpaper_msg;
        wallpaper_msg = null;
        const sr = save_res;
        save_res = null;
        c.SDL_UnlockMutex(a.sh.mutex);
        if (wp_msg) |msg| {
            defer gpa.free(msg);
            a.wallpaper_pending = false;
            a.say("{s}", .{msg});
        }
        if (sr) |res| {
            defer res.deinit();
            a.save_pending = false;
            if (res.ok) {
                a.saved(res);
                if (res.lossless) a.say("Saved {s} (lossless)", .{res.name}) else a.say("Saved {s}", .{res.name});
            } else {
                a.say("Could not save {s}", .{res.name});
            }
        }
        if (ch) |answer| {
            a.open_pending = false;
            switch (answer.status) {
                .chosen => {
                    const p = answer.path orelse "";
                    defer if (answer.path) |x| gpa.free(x);
                    a.reopen(p);
                },
                .canceled => {},
                .unavailable => {
                    if (a.view == null) {
                        a.viewOpen();
                        if (a.view != null) {
                            a.say("No desktop dialog here; showing folder view", .{});
                        } else {
                            a.say("No desktop dialog here; drop an image or folder on the window", .{});
                        }
                    } else {
                        a.say("No desktop dialog here; use the folder tree or drop on the window", .{});
                    }
                },
                .failed => a.say("The desktop's open dialog failed", .{}),
            }
        }
        if (ap) |answer| {
            a.appearance_pending = false;
            // a file may have appeared meanwhile; only the portal's answer
            // paints when nothing else does
            if (a.pal_source == .portal) {
                a.applyPalette(Palette.fromAppearance(answer));
                mark("palette: desktop portal");
            }
        }
        a.done_scratch.clearRetainingCapacity();
        a.count_scratch.clearRetainingCapacity();
        c.SDL_LockMutex(a.sh.mutex);
        a.done_scratch.appendSlice(gpa, a.sh.done.items) catch {};
        a.sh.done.clearRetainingCapacity();
        a.count_scratch.appendSlice(gpa, a.sh.count_done.items) catch {};
        a.sh.count_done.clearRetainingCapacity();
        c.SDL_UnlockMutex(a.sh.mutex);

        for (a.count_scratch.items) |cd| {
            defer gpa.free(cd.path);
            if (cd.gen != a.view_gen) continue;
            if (a.view) |*v| {
                for (v.nodes.items) |*node| {
                    if (std.mem.eql(u8, node.path, cd.path)) {
                        node.count = cd.count;
                        if (node.count_tex) |t| c.SDL_DestroyTexture(t);
                        node.count_tex = null;
                        a.dirty = true;
                        break;
                    }
                }
            }
        }

        var had_full = false;
        for (a.done_scratch.items) |d| {
            var keep_anim = false;
            defer {
                if (d.surface) |s| c.SDL_DestroySurface(s);
                if (!keep_anim) if (d.anim) |an| an.destroy();
            }
            const idx = a.indexOf(d.id) orelse continue;
            const it = &a.items.items[idx];
            switch (d.kind) {
                .count => {},
                .thumb => {
                    if (d.surface) |s| {
                        if (it.thumb) |old| {
                            c.SDL_DestroyTexture(old);
                            a.thumb_count -|= 1;
                        }
                        it.thumb = c.SDL_CreateTextureFromSurface(a.ren, s);
                        it.thumb_w = @floatFromInt(s.w);
                        it.thumb_h = @floatFromInt(s.h);
                        if (it.thumb != null) {
                            it.thumb_state = .ready;
                            a.thumb_count += 1;
                            a.evictThumbs();
                        } else it.thumb_state = .failed;
                    } else it.thumb_state = .failed;
                },
                .full => {
                    had_full = true;
                    // the slot this image already has (a sharper copy
                    // arriving), else an empty one, else the one farthest
                    // from where we are
                    var slot: ?*Full = null;
                    for (&a.cache) |*f| {
                        if (f.id == d.id) slot = f;
                    }
                    if (slot == null) {
                        for (&a.cache) |*f| {
                            if (f.id == 0) slot = f;
                        }
                    }
                    if (slot == null) {
                        var worst: usize = 0;
                        for (&a.cache) |*f| {
                            const fi = a.indexOf(f.id) orelse {
                                slot = f;
                                break;
                            };
                            const dist = if (fi > a.cur) fi - a.cur else a.cur - fi;
                            if (dist >= worst) {
                                worst = dist;
                                slot = f;
                            }
                        }
                    }
                    const sl = slot orelse &a.cache[0];
                    // a second copy of what is already playing (two workers
                    // took the same file at start-up): keep the first
                    if (sl.id == d.id and sl.anim != null and d.anim != null) {
                        continue;
                    }
                    sl.clear();
                    sl.id = d.id;
                    if (d.anim) |an| {
                        const w: c_int = an.dec.w;
                        const h: c_int = an.dec.h;
                        const tex = if (w <= a.sh.max_texture and h <= a.sh.max_texture)
                            c.SDL_CreateTexture(a.ren, c.SDL_PIXELFORMAT_RGBA32, c.SDL_TEXTUREACCESS_STREAMING, w, h)
                        else
                            null;
                        if (tex) |t| {
                            sl.anim = an;
                            keep_anim = true;
                            sl.tex = t;
                            sl.w = @floatFromInt(w);
                            sl.h = @floatFromInt(h);
                            sl.tex_w = sl.w;
                            sl.whole = true;
                            sl.is_gif = true;
                            sl.has_alpha = d.has_alpha;
                            _ = sl.advance(c.SDL_GetTicks());
                        }
                    } else if (d.surface) |s| {
                        sl.tex = c.SDL_CreateTextureFromSurface(a.ren, s);
                        sl.w = @floatFromInt(d.src_w);
                        sl.h = @floatFromInt(d.src_h);
                        sl.tex_w = @floatFromInt(s.w);
                        sl.whole = s.w == d.src_w;
                        sl.is_gif = d.is_gif;
                        sl.has_alpha = d.has_alpha;
                    }
                    sl.failed = sl.tex == null;
                    if (a.sharp_id == d.id and sl.whole) a.sharp_id = 0;
                    a.info_for = 0;
                },
            }
            a.dirty = true;
        }
        // Decoding a full photo passes through buffers of tens of megabytes;
        // hand them back instead of letting the allocator sit on them.
        if (had_full) _ = c.malloc_trim(0);
        // Only re-plan when a full image landed or the thumbnail queue ran dry.
        if (had_full or (a.done_scratch.items.len > 0 and blk: {
            c.SDL_LockMutex(a.sh.mutex);
            defer c.SDL_UnlockMutex(a.sh.mutex);
            break :blk a.sh.want_thumb.items.len == 0;
        })) a.plan();
    }

    // ---------- moving ----------

    fn go(a: *App, to: isize) void {
        const n: isize = @intCast(a.items.items.len);
        if (n == 0) return;
        const t: usize = @intCast(std.math.clamp(to, 0, n - 1));
        if (t == a.cur) return;
        a.cancelTrash();
        // An every-pixel copy is only worth its memory while it is on screen;
        // stop background GIF playback too while keeping its frame cached.
        if (a.currentFull()) |f| {
            if (f.whole and f.tex_w > @max(a.w, a.h)) f.clear() else f.stopAnim();
        }
        a.sharp_id = 0;
        a.rot = 0;
        a.flip_h = false;
        a.endCrop();
        a.cur = t;
        a.fit = true;
        a.pan_x = 0;
        a.pan_y = 0;
        a.strip_follow = true;
        a.dirty = true;
        a.plan();
    }

    fn infoW(a: *const App) f32 {
        return if (a.info) @round(320 * a.ui) else 0;
    }

    fn viewRect(a: *const App) c.SDL_FRect {
        return .{ .x = 0, .y = a.stripH(), .w = @max(1, a.w - a.infoW()), .h = @max(1, a.h - a.stripH() - a.statusH()) };
    }

    fn fitZoom(a: *const App, iw: f32, ih: f32) f32 {
        const v = a.viewRect();
        // never blow a small image up just because there is room
        return @min(1, @min(v.w / iw, v.h / ih));
    }

    /// The image's size as shown: width and height trade places on a
    /// quarter turn.
    fn shown(a: *const App, f: *const Full) [2]f32 {
        return if (a.rot % 2 == 1) .{ f.h, f.w } else .{ f.w, f.h };
    }

    /// Where the image sits on screen right now.
    fn imageRect(a: *App) ?c.SDL_FRect {
        const f = a.currentFull() orelse return null;
        if (f.tex == null) return null;
        const z = a.effectiveZoom();
        const sz = a.shown(f);
        const v = a.viewRect();
        return .{ .x = v.x + (v.w - sz[0] * z) / 2 + a.pan_x, .y = v.y + (v.h - sz[1] * z) / 2 + a.pan_y, .w = sz[0] * z, .h = sz[1] * z };
    }

    fn currentFull(a: *App) ?*Full {
        if (a.items.items.len == 0) return null;
        return a.cached(a.items.items[a.cur].id);
    }

    fn effectiveZoom(a: *App) f32 {
        const f = a.currentFull() orelse return 1;
        if (f.tex == null) return 1;
        const sz = a.shown(f);
        return if (a.fit) a.fitZoom(sz[0], sz[1]) else a.zoom;
    }

    /// Zoom by `factor`, keeping the point under (mx, my) where it is.
    fn zoomAt(a: *App, factor: f32, mx: f32, my: f32) void {
        const f = a.currentFull() orelse return;
        if (f.tex == null) return;
        const old = a.effectiveZoom();
        const new = std.math.clamp(old * factor, 0.02, 32);
        const v = a.viewRect();
        const cx = v.x + v.w / 2 + a.pan_x;
        const cy = v.y + v.h / 2 + a.pan_y;
        // image-space point under the cursor stays put
        const ix = (mx - cx) / old;
        const iy = (my - cy) / old;
        a.pan_x = mx - ix * new - (v.x + v.w / 2);
        a.pan_y = my - iy * new - (v.y + v.h / 2);
        a.zoom = new;
        a.fit = false;
        a.clampPan();
        a.dirty = true;
    }

    fn clampPan(a: *App) void {
        const f = a.currentFull() orelse return;
        const z = a.effectiveZoom();
        const v = a.viewRect();
        const sz = a.shown(f);
        const mx = @max(0, (sz[0] * z - v.w) / 2);
        const my = @max(0, (sz[1] * z - v.h) / 2);
        a.pan_x = std.math.clamp(a.pan_x, -mx, mx);
        a.pan_y = std.math.clamp(a.pan_y, -my, my);
    }

    // ---------- small actions ----------

    fn say(a: *App, comptime fmt: []const u8, args: anytype) void {
        a.toast.clearRetainingCapacity();
        a.toast.print(gpa, fmt, args) catch {};
        // with BUTTERVIEW_TIMING the toasts go to the terminal too, for
        // checking a change without a screen
        if (timing_on) eprint("        say: {s}\n", .{a.toast.items});
        const dur: u64 = if (a.toast.items.len > 45) 4500 else 2200;
        a.toast_until = c.SDL_GetTicks() + dur;
        if (a.toast_tex) |t| c.SDL_DestroyTexture(t);
        a.toast_tex = null;
        a.dirty = true;
    }

    /// Run a command and wait for it; true when it exited 0.
    fn run(argv: []const ?[*:0]const u8) bool {
        const p = c.SDL_CreateProcess(@ptrCast(argv.ptr), false) orelse return false;
        defer c.SDL_DestroyProcess(p);
        var code: c_int = 1;
        _ = c.SDL_WaitProcess(p, true, &code);
        return code == 0;
    }

    /// Ask first, in the middle of the window where it cannot be missed. It
    /// is only the trash, but one stray key should not be able to send a
    /// picture there.
    fn askTrash(a: *App) void {
        if (a.items.items.len == 0) return;
        a.closeMenu();
        a.freeConfirm();
        a.confirm_trash = true;
        a.confirm_id = a.items.items[a.cur].id;
        a.confirm_tex[0] = a.textTexture("Move to the trash?", a.pal.text);
        a.confirm_tex[1] = a.textTexture(a.items.items[a.cur].name, a.pal.accent);
        a.confirm_tex[2] = a.textTexture("Move to trash   Enter", a.pal.background);
        a.confirm_tex[3] = a.textTexture("Keep   Esc", a.pal.text);
        a.dirty = true;
    }

    fn freeConfirm(a: *App) void {
        for (&a.confirm_tex) |*t| {
            if (t.*) |tex| c.SDL_DestroyTexture(tex);
            t.* = null;
        }
    }

    fn cancelTrash(a: *App) void {
        if (!a.confirm_trash) return;
        a.confirm_trash = false;
        a.freeConfirm();
        a.dirty = true;
    }

    /// The answer, from a key or a click.
    fn answerTrash(a: *App, yes: bool) void {
        if (!a.confirm_trash) return;
        a.confirm_trash = false;
        a.freeConfirm();
        // the picture that was asked about, wherever we stand by now
        a.cur = a.indexOf(a.confirm_id) orelse {
            a.dirty = true;
            return;
        };
        if (yes) {
            a.trash();
        } else {
            a.say("Kept {s}", .{if (a.items.items.len > 0) a.items.items[a.cur].name else ""});
        }
        a.dirty = true;
    }

    fn drawConfirm(a: *App) void {
        if (!a.confirm_trash) return;
        // everything behind the question steps back
        _ = c.SDL_SetRenderDrawColor(a.ren, 0, 0, 0, 140);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 0, .y = 0, .w = a.w, .h = a.h });

        var tw: [4]f32 = @splat(0);
        var th: [4]f32 = @splat(0);
        for (a.confirm_tex, 0..) |t, i| {
            if (t) |tex| _ = c.SDL_GetTextureSize(tex, &tw[i], &th[i]);
        }
        const pad = @round(22 * a.ui);
        const gap = @round(12 * a.ui);
        const btn_h = @round(34 * a.ui);
        const btn_pad = @round(16 * a.ui);
        const yes_w = tw[2] + btn_pad * 2;
        const no_w = tw[3] + btn_pad * 2;
        const name_w = @min(tw[1], a.w * 0.6);
        const inner = @max(@max(tw[0], name_w), yes_w + gap + no_w);
        const bw = inner + pad * 2;
        const bh = pad + th[0] + gap + th[1] + pad + btn_h + pad;
        const bx = @round((a.w - bw) / 2);
        const by = @round((a.h - bh) / 2);

        a.setColor(a.pal.accent, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx - 2, .y = by - 2, .w = bw + 4, .h = bh + 4 });
        a.setColor(a.pal.surface, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx, .y = by, .w = bw, .h = bh });

        if (a.confirm_tex[0]) |t| a.drawTexture(t, bx + (bw - tw[0]) / 2, by + pad);
        if (a.confirm_tex[1]) |t| {
            // a long file name is cut, not squeezed
            _ = c.SDL_RenderTexture(a.ren, t, &.{ .x = 0, .y = 0, .w = name_w, .h = th[1] }, &.{ .x = @round(bx + (bw - name_w) / 2), .y = @round(by + pad + th[0] + gap), .w = name_w, .h = th[1] });
        }
        const row_y = by + bh - pad - btn_h;
        const row_x = bx + (bw - (yes_w + gap + no_w)) / 2;
        a.confirm_yes = .{ .x = @round(row_x), .y = @round(row_y), .w = yes_w, .h = btn_h };
        a.confirm_no = .{ .x = @round(row_x + yes_w + gap), .y = @round(row_y), .w = no_w, .h = btn_h };
        a.setColor(a.pal.accent, 255);
        _ = c.SDL_RenderFillRect(a.ren, &a.confirm_yes);
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderFillRect(a.ren, &a.confirm_no);
        if (a.confirm_tex[2]) |t| a.drawTexture(t, a.confirm_yes.x + btn_pad, a.confirm_yes.y + (btn_h - th[2]) / 2);
        if (a.confirm_tex[3]) |t| a.drawTexture(t, a.confirm_no.x + btn_pad, a.confirm_no.y + (btn_h - th[3]) / 2);
    }

    fn trash(a: *App) void {
        if (a.items.items.len == 0) return;
        const it = a.items.items[a.cur];
        if (!run(&.{ "gio", "trash", "--", it.path.ptr, null })) {
            a.say("Could not move {s} to the trash", .{it.name});
            return;
        }
        a.say("Moved {s} to the trash", .{it.name});
        if (it.thumb) |t| {
            c.SDL_DestroyTexture(t);
            a.thumb_count -|= 1;
        }
        c.SDL_LockMutex(a.sh.mutex);
        _ = a.sh.paths.remove(it.id);
        c.SDL_UnlockMutex(a.sh.mutex);
        gpa.free(it.path);
        // the picture that slides in starts fresh, as it does after moving
        for (&a.cache) |*f| {
            if (f.id == it.id) f.clear();
        }
        a.sharp_id = 0;
        a.rot = 0;
        a.flip_h = false;
        a.endCrop();
        _ = a.items.orderedRemove(a.cur);
        if (a.cur >= a.items.items.len and a.cur > 0) a.cur -= 1;
        if (a.view) |*v| {
            v.grid_sel = @min(v.grid_sel, a.items.items.len -| 1);
            v.hover_grid = null;
        }
        a.fit = true;
        a.pan_x = 0;
        a.pan_y = 0;
        a.plan();
    }

    fn copy(a: *App) void {
        if (a.items.items.len == 0) return;
        const it = a.items.items[a.cur];
        // the file's own bytes go on the clipboard, so they must be called
        // what they are: a JPEG offered as image/png pastes as nothing
        const mime = clipType(it.name) orelse {
            a.say("Cannot copy {s}: no clipboard type for it", .{it.name});
            return;
        };
        const wayland = c.SDL_getenv("WAYLAND_DISPLAY") != null;
        const script: [*:0]const u8 = if (wayland)
            "wl-copy --type \"$2\" < \"$1\""
        else
            "xclip -selection clipboard -t \"$2\" -i \"$1\"";
        if (run(&.{ "sh", "-c", script, "sh", it.path.ptr, mime.ptr, null })) {
            a.say("Copied {s}", .{it.name});
        } else {
            a.say("Could not copy (is {s} installed?)", .{if (wayland) "wl-clipboard" else "xclip"});
        }
    }

    /// Set the image as the wallpaper with the user's own command, the
    /// `wallpaper =` line of $XDG_CONFIG_HOME/butterview/butterview.conf.
    /// Runs on a worker thread so slow wallpaper scripts never stall the UI.
    fn wallpaper(a: *App) void {
        if (a.items.items.len == 0) return;
        if (a.wallpaper_pending) {
            a.say("Wallpaper command already running", .{});
            return;
        }
        const it = a.items.items[a.cur];
        const conf = std.fmt.allocPrintSentinel(gpa, "{s}/butterview/butterview.conf", .{configDir()}, 0) catch return;
        defer gpa.free(conf);
        const script = wallpaperScript(conf) orelse {
            a.say("No wallpaper command: add a line like  wallpaper = awww img  to {s}", .{conf});
            return;
        };
        const job = gpa.create(WallpaperJob) catch {
            gpa.free(script);
            return;
        };
        job.* = .{
            .sh = a.sh,
            .script = script,
            .path = gpa.dupeSentinel(u8, it.path, 0) catch {
                gpa.free(script);
                gpa.destroy(job);
                return;
            },
            .name = gpa.dupe(u8, it.name) catch {
                gpa.free(job.path);
                gpa.free(script);
                gpa.destroy(job);
                return;
            },
        };
        const t = c.SDL_CreateThreadRuntime(wallpaperWorker, "wallpaper", job, null, null) orelse {
            job.deinit();
            return;
        };
        c.SDL_DetachThread(t);
        a.wallpaper_pending = true;
    }

    /// The portal's name for our window, so the desktop's dialog is placed
    /// over it: `x11:<id>` or `wayland:<exported handle>`, else empty.
    fn portalParent(a: *App) ?[:0]u8 {
        const win = a.window orelse return null;
        const props = c.SDL_GetWindowProperties(win);
        if (props == 0) return null;
        const xid = c.SDL_GetNumberProperty(props, c.SDL_PROP_WINDOW_X11_WINDOW_NUMBER, 0);
        if (xid != 0) return std.fmt.allocPrintSentinel(gpa, "x11:{x}", .{@as(u64, @intCast(xid))}, 0) catch null;
        const h = c.SDL_GetStringProperty(props, c.SDL_PROP_WINDOW_WAYLAND_XDG_TOPLEVEL_EXPORT_HANDLE_STRING, null);
        if (h != null and std.mem.span(h).len > 0) return std.fmt.allocPrintSentinel(gpa, "wayland:{s}", .{std.mem.span(h)}, 0) catch null;
        return null;
    }

    /// SDL before 3.4 can lose the window's size coming out of full screen
    /// on X11. A window manager that puts the frame back before it drops
    /// the full-screen state (xfwm4 does) has SDL waiting for a frame that
    /// already came, ignoring every resize and move meanwhile: the window
    /// is back to its size and SDL still says it is the screen. If SDL and
    /// the X server disagree once everything sent has been read, SDL is
    /// handed what it missed, as events to our own window: the frame (it
    /// stops waiting), the geometry it believes (clears its record of the
    /// last one, and says nothing), the real one. Nothing about the window
    /// changes. Wayland, and SDL that was right, return early.
    // TODO: drop when the oldest SDL3 shipped is 3.4 (forky)
    fn x11Unstick(a: *App) void {
        const win = a.window orelse return;
        const props = c.SDL_GetWindowProperties(win);
        if (props == 0) return;
        const dpy = c.SDL_GetPointerProperty(props, c.SDL_PROP_WINDOW_X11_DISPLAY_POINTER, null) orelse return;
        const xid: c_ulong = @intCast(c.SDL_GetNumberProperty(props, c.SDL_PROP_WINDOW_X11_WINDOW_NUMBER, 0));
        if (xid == 0) return;
        const x = Xlib.get() orelse return;

        _ = x.sync(dpy, 0);
        c.SDL_PumpEvents();

        var root: c_ulong = 0;
        var px: c_int = 0;
        var py: c_int = 0;
        var gw: c_uint = 0;
        var gh: c_uint = 0;
        var bw: c_uint = 0;
        var depth: c_uint = 0;
        if (x.getGeometry(dpy, xid, &root, &px, &py, &gw, &gh, &bw, &depth) == 0) return;
        var rx: c_int = 0;
        var ry: c_int = 0;
        var child: c_ulong = 0;
        if (x.translateCoordinates(dpy, xid, root, 0, 0, &rx, &ry, &child) == 0) return;

        var sx: c_int = 0;
        var sy: c_int = 0;
        var sw: c_int = 0;
        var sh: c_int = 0;
        _ = c.SDL_GetWindowPosition(win, &sx, &sy);
        _ = c.SDL_GetWindowSize(win, &sw, &sh);
        const w: c_int = @intCast(gw);
        const h: c_int = @intCast(gh);
        // X places a window by the outside of its border, as SDL keeps it;
        // window managers that draw the border there (bspwm, dwm) make
        // that differ from where the picture starts
        const b: c_int = @intCast(bw);
        rx -= b;
        ry -= b;
        if (sw == w and sh == h and sx == rx and sy == ry) return;
        if (timing_on) eprint("        sdl lost the window: {d}x{d}+{d}+{d}, really {d}x{d}+{d}+{d}\n", .{ sw, sh, sx, sy, w, h, rx, ry });

        var ev: Xlib.Event = .{ .pad = @splat(0) };
        ev.property = .{ .type = Xlib.PropertyNotify, .display = dpy, .window = xid, .atom = x.internAtom(dpy, "_NET_FRAME_EXTENTS", 0), .state = Xlib.PropertyNewValue };
        _ = x.sendEvent(dpy, xid, 0, Xlib.PropertyChangeMask, &ev);
        ev = .{ .pad = @splat(0) };
        ev.configure = .{ .type = Xlib.ConfigureNotify, .display = dpy, .event = xid, .window = xid, .x = sx, .y = sy, .width = sw, .height = sh, .border_width = b };
        _ = x.sendEvent(dpy, xid, 0, Xlib.StructureNotifyMask, &ev);
        ev.configure.x = rx;
        ev.configure.y = ry;
        ev.configure.width = w;
        ev.configure.height = h;
        _ = x.sendEvent(dpy, xid, 0, Xlib.StructureNotifyMask, &ev);
        _ = x.flush(dpy);
    }

    // ---------- tools ----------

    fn act(a: *App, action: Action) void {
        const v = a.viewRect();
        switch (action) {
            .fullscreen => {
                // Full screen is the picture alone: the strip and the status
                // line go, and come back with the window (t still shows the
                // strip). The window manager does the rest; one that only
                // pretends (dwm with fakefullscreen) leaves SDL believing
                // the window is the screen, and that is left alone here.
                a.fullscreen = !a.fullscreen;
                if (a.fullscreen) {
                    a.strip_before = a.strip;
                    a.strip = false;
                    _ = c.SDL_GetWindowPosition(a.window, &a.win_x, &a.win_y);
                    _ = c.SDL_SetWindowFullscreen(a.window, true);
                } else {
                    a.strip = a.strip_before;
                    _ = c.SDL_SetWindowFullscreen(a.window, false);
                    _ = c.SDL_SyncWindow(a.window);
                    _ = c.SDL_SetWindowPosition(a.window, a.win_x, a.win_y);
                }
                a.clampPan();
                a.dirty = true;
                a.plan();
            },
            .fit => {
                a.fit = true;
                a.pan_x = 0;
                a.pan_y = 0;
                a.dirty = true;
            },
            .actual => a.zoomAt(1 / a.effectiveZoom(), v.x + v.w / 2, v.y + v.h / 2),
            .rotate_cw => a.turn(1),
            .rotate_ccw => a.turn(3),
            .flip_h => a.flip(false),
            .flip_v => a.flip(true),
            .crop => {
                if (a.crop) {
                    a.cancelCrop();
                    return;
                }
                const f = a.currentFull() orelse return;
                if (f.tex == null) return;
                // start with a rectangle already there, so crop mode is
                // unmistakable; handles resize, inside moves, bar picks ratios
                const sz = a.shown(f);
                a.crop = true;
                a.crop_ratio = .free;
                a.crop_portrait = false;
                a.crop_bar_hover = null;
                a.sel = .{ .x = @round(sz[0] * 0.2), .y = @round(sz[1] * 0.2), .w = @round(sz[0] * 0.6), .h = @round(sz[1] * 0.6) };
                a.dirty = true;
            },
            .save => a.saveCopy(),
            .browse => a.viewOpen(),
            .open => a.openDialog(.file),
            .open_folder => a.openDialog(.folder),
            .info => {
                a.info = !a.info;
                a.clampPan();
                a.dirty = true;
            },
            .thumbs => {
                a.strip = !a.strip;
                a.clampPan();
                a.dirty = true;
                a.plan();
                if (!a.fullscreen) a.saveState();
            },
            .copy => a.copy(),
            .wallpaper => a.wallpaper(),
            .trash => a.askTrash(),
            .folder => {
                const z = gpa.dupeSentinel(u8, a.dir, 0) catch return;
                defer gpa.free(z);
                // in the background: some file managers stay in the
                // foreground until their window closes, and run() waits
                if (!run(&.{ "sh", "-c", "command -v xdg-open >/dev/null && { xdg-open \"$1\" >/dev/null 2>&1 & }", "sh", z.ptr, null }))
                    a.say("Could not open the folder (is xdg-utils installed?)", .{});
            },
        }
    }

    /// Turn the picture on screen. Nothing is written until a copy is saved.
    fn turn(a: *App, quarters: u2) void {
        if (a.imageRect() == null) return;
        a.rot +%= quarters;
        a.fit = true;
        a.pan_x = 0;
        a.pan_y = 0;
        a.endCrop();
        if (a.rot != 0 or a.flip_h) a.say("Turned on screen only  ·  Ctrl-s saves a copy", .{}) else a.dirty = true;
    }

    /// Mirror the picture horizontally or vertically on screen.
    fn flip(a: *App, vertical: bool) void {
        if (a.imageRect() == null) return;
        a.flip_h = !a.flip_h;
        if ((vertical and a.rot % 2 == 0) or (!vertical and a.rot % 2 == 1)) a.rot +%= 2;
        a.fit = true;
        a.pan_x = 0;
        a.pan_y = 0;
        a.endCrop();
        if (a.rot != 0 or a.flip_h) a.say("Flipped on screen only  ·  Ctrl-s saves a copy", .{}) else a.dirty = true;
    }

    /// Write what is on screen (turned, flipped, cropped, or any combination)
    /// next to the original, under a new name, on a background thread so
    /// saving large images never stalls the window.
    fn saveCopy(a: *App) void {
        if (a.items.items.len == 0) return;
        if (a.save_pending) {
            a.say("Already saving…", .{});
            return;
        }
        const it = a.items.items[a.cur];
        const cropped = a.crop and a.sel != null;
        const transformed = a.rot != 0 or a.flip_h;
        if (!transformed and !cropped) {
            a.say("Nothing to save: rotate, flip or crop first", .{});
            return;
        }

        // photo.jpg -> photo-cropped.jpg, then -2, -3 if that is taken
        const dot = std.mem.findScalarLast(u8, it.name, '.') orelse it.name.len;
        const stem = it.name[0..dot];
        const ext = if (dot < it.name.len) it.name[dot + 1 ..] else "";
        const jpeg = std.ascii.eqlIgnoreCase(ext, "jpg") or std.ascii.eqlIgnoreCase(ext, "jpeg");
        const out_ext: []const u8 = if (jpeg) "jpg" else "png";
        const what: []const u8 = if (cropped and transformed) "edited" else if (cropped) "cropped" else if (a.flip_h and a.rot == 0) "flipped" else "rotated";
        var name_buf: [512]u8 = undefined;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var name: []const u8 = "";
        var path: [:0]const u8 = "";
        var n: u32 = 1;
        const free = while (n < 100) : (n += 1) {
            name = (if (n == 1)
                std.fmt.bufPrint(&name_buf, "{s}-{s}.{s}", .{ stem, what, out_ext })
            else
                std.fmt.bufPrint(&name_buf, "{s}-{s}-{d}.{s}", .{ stem, what, n, out_ext })) catch return;
            path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ dirOf(it), name }, 0) catch return;
            var pi: c.SDL_PathInfo = undefined;
            if (!c.SDL_GetPathInfo(path.ptr, &pi)) break true;
        } else false;
        if (!free) {
            a.say("Not saved: {s}-{s} up to -99 are all taken", .{ stem, what });
            return;
        }

        const job = gpa.create(SaveJob) catch return;
        job.* = .{
            .sh = a.sh,
            .src_id = it.id,
            .src_path = gpa.dupeSentinel(u8, it.path, 0) catch {
                gpa.destroy(job);
                return;
            },
            .dst_path = gpa.dupeSentinel(u8, path, 0) catch {
                gpa.free(job.src_path);
                gpa.destroy(job);
                return;
            },
            .dir = gpa.dupe(u8, dirOf(it)) catch {
                gpa.free(job.dst_path);
                gpa.free(job.src_path);
                gpa.destroy(job);
                return;
            },
            .name = gpa.dupe(u8, name) catch {
                gpa.free(job.dir);
                gpa.free(job.dst_path);
                gpa.free(job.src_path);
                gpa.destroy(job);
                return;
            },
            .rot = a.rot,
            .flip_h = a.flip_h,
            .jpeg = jpeg,
            .cropped = cropped,
            .sel = a.sel orelse .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        };
        const t = c.SDL_CreateThreadRuntime(saveWorker, "save", job, null, null) orelse {
            job.deinit();
            return;
        };
        c.SDL_DetachThread(t);
        a.save_pending = true;
    }

    // ---------- info panel ----------

    fn freeInfo(a: *App) void {
        for (a.info_rows.items) |r| {
            if (r.label) |t| c.SDL_DestroyTexture(t);
            if (r.value) |t| c.SDL_DestroyTexture(t);
            if (r.copy_val) |s| gpa.free(s);
        }
        a.info_rows.clearRetainingCapacity();
        a.info_hover = null;
    }

    fn addInfoCopy(a: *App, label: []const u8, display: []const u8, full_copy: []const u8) void {
        if (display.len == 0) return;
        const room = a.infoW() - @round(14 * a.ui) * 2 - @round(96 * a.ui);
        var clipped: []const u8 = display;
        var out_buf: [264]u8 = undefined;
        if (a.font) |f| {
            var tw: c_int = 0;
            var th: c_int = 0;
            _ = c.TTF_GetStringSize(f, display.ptr, display.len, &tw, &th);
            if (@as(f32, @floatFromInt(tw)) > room) {
                var end = display.len;
                while (end > 1) {
                    end -= 1;
                    // stay on UTF-8 codepoint boundaries
                    while (end > 1 and (display[end] & 0xC0) == 0x80) end -= 1;
                    const cand = std.fmt.bufPrint(&out_buf, "{s}\u{2026}", .{display[0..end]}) catch break;
                    _ = c.TTF_GetStringSize(f, cand.ptr, cand.len, &tw, &th);
                    if (@as(f32, @floatFromInt(tw)) <= room) {
                        clipped = cand;
                        break;
                    }
                }
            }
        }
        a.info_rows.append(gpa, .{
            .label = a.textTexture(label, a.pal.muted),
            .value = a.textTexture(clipped, a.pal.text),
            .copy_val = gpa.dupeSentinel(u8, full_copy, 0) catch null,
            .label_txt = label,
        }) catch {};
    }

    fn addInfo(a: *App, label: []const u8, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const value = std.fmt.bufPrint(&buf, fmt, args) catch return;
        a.addInfoCopy(label, value, value);
    }

    fn addInfoPath(a: *App, label: []const u8, raw_path: []const u8) void {
        const room = a.infoW() - @round(14 * a.ui) * 2 - @round(96 * a.ui);
        var head = tilde(raw_path);
        var cut = false;
        if (a.font) |f| {
            var tw: c_int = 0;
            var th: c_int = 0;
            while (head.len > 1) {
                _ = c.TTF_GetStringSize(f, head.ptr, head.len, &tw, &th);
                if (@as(f32, @floatFromInt(tw)) + (if (cut) 12 * a.ui else 0) <= room) break;
                const slash = std.mem.findScalar(u8, head[1..], '/') orelse break;
                head = head[slash + 1 ..];
                cut = true;
            }
        }
        var pbuf: [std.fs.max_path_bytes + 8]u8 = undefined;
        const display = if (cut) (std.fmt.bufPrint(&pbuf, "\u{2026}{s}", .{head}) catch head) else head;
        a.addInfoCopy(label, display, raw_path);
    }

    fn buildInfo(a: *App) void {
        a.freeInfo();
        if (a.items.items.len == 0) return;
        const it = a.items.items[a.cur];
        a.info_for = it.id;
        a.addInfo("Name", "{s}", .{it.name});
        a.addInfoPath("Folder", dirOf(it));
        if (std.mem.findScalarLast(u8, it.name, '.')) |dot| {
            var fbuf: [32]u8 = undefined;
            const ext = it.name[dot + 1 ..];
            const n = @min(ext.len, 16);
            for (0..n) |k| fbuf[k] = std.ascii.toUpper(ext[k]);
            const anim_tag: []const u8 = if (a.currentFull()) |f| (if (f.animated()) "  (animated)" else "") else "";
            a.addInfo("Format", "{s}{s}", .{ fbuf[0..n], anim_tag });
        }
        if (a.currentFull()) |f| {
            if (!f.failed) a.addInfo("Size", "{d} × {d}  ·  {d:.1} MP", .{ @as(u32, @intFromFloat(f.w)), @as(u32, @intFromFloat(f.h)), f.w * f.h / 1_000_000 });
        }
        var pi: c.SDL_PathInfo = undefined;
        if (c.SDL_GetPathInfo(it.path.ptr, &pi)) {
            const bytes: f64 = @floatFromInt(pi.size);
            if (bytes >= 1048576) a.addInfo("On disk", "{d:.1} MB", .{bytes / 1048576}) else a.addInfo("On disk", "{d:.0} KB", .{@max(1, bytes / 1024)});
            var dt: c.SDL_DateTime = undefined;
            if (c.SDL_TimeToDateTime(pi.modify_time, &dt, true)) {
                a.addInfo("Changed", "{d}-{d:0>2}-{d:0>2}  {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(dt.year)), @as(u32, @intCast(dt.month)), @as(u32, @intCast(dt.day)), @as(u32, @intCast(dt.hour)), @as(u32, @intCast(dt.minute)) });
            }
        }
        const e = readExif(it.path);
        if (!e.found) return;
        // "2026:10:06 14:22:31" reads better with dashes in the date
        if (e.taken.len >= 16) {
            const t = e.taken.get();
            a.addInfo("Taken", "{s}-{s}-{s}  {s}", .{ t[0..4], t[5..7], t[8..10], t[11..16] });
        }
        const make = e.make.get();
        const model = e.model.get();
        if (model.len > 0 and std.ascii.startsWithIgnoreCase(model, make)) {
            a.addInfo("Camera", "{s}", .{model});
        } else if (make.len + model.len > 0) {
            a.addInfo("Camera", "{s} {s}", .{ make, model });
        }
        a.addInfo("Lens", "{s}", .{e.lens.get()});
        if (e.exposure.den != 0 and e.exposure.num != 0) {
            const secs = e.exposure.value();
            if (secs < 1) a.addInfo("Shutter", "1/{d:.0} s", .{1 / secs}) else a.addInfo("Shutter", "{d:.1} s", .{secs});
        }
        if (e.fnumber.den != 0) a.addInfo("Aperture", "f/{d:.1}", .{e.fnumber.value()});
        if (e.iso != 0) a.addInfo("ISO", "{d}", .{e.iso});
        if (e.focal.den != 0) a.addInfo("Focal length", "{d:.0} mm", .{e.focal.value()});
        if (e.has_gps) a.addInfo("Where", "{d:.5}, {d:.5}", .{ e.lat, e.lon });
    }

    fn infoRowAt(a: *const App, mx: f32, my: f32) ?usize {
        if (!a.info) return null;
        const pw = a.infoW();
        const x = a.w - pw;
        const top = a.stripH() + @round(14 * a.ui);
        const row_h = @round(26 * a.ui);
        if (mx < x or mx >= a.w or my < top or my >= a.h - a.statusH()) return null;
        const idx: usize = @intFromFloat(@floor((my - top) / row_h));
        return if (idx < a.info_rows.items.len) idx else null;
    }

    fn copyInfoRow(a: *App, idx: usize) void {
        if (idx >= a.info_rows.items.len) return;
        const r = a.info_rows.items[idx];
        const val = r.copy_val orelse return;
        if (c.SDL_SetClipboardText(val.ptr)) {
            a.say("Copied {s}", .{r.label_txt});
        }
    }

    fn drawInfo(a: *App) void {
        if (!a.info) return;
        if (a.items.items.len > 0 and a.info_for != a.items.items[a.cur].id) a.buildInfo();
        const pw = a.infoW();
        const x = a.w - pw;
        const y = a.stripH();
        const h = a.h - a.stripH() - a.statusH();
        a.setColor(a.pal.surface, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = x, .y = y, .w = pw, .h = h });
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = x, .y = y, .w = 1, .h = h });

        const pad = @round(14 * a.ui);
        const label_w = @round(96 * a.ui);
        const row_h = @round(26 * a.ui);
        var ry = y + pad;
        for (a.info_rows.items, 0..) |r, i| {
            if (a.info_hover != null and a.info_hover.? == i) {
                a.setColor(a.pal.accent, 25);
                _ = c.SDL_RenderFillRect(a.ren, &.{ .x = x + @round(6 * a.ui), .y = ry - @round(4 * a.ui), .w = pw - @round(12 * a.ui), .h = row_h });
            }
            if (r.label) |t| a.drawTexture(t, x + pad, ry);
            if (r.value) |t| {
                // a long value is cut at the panel's edge, not squeezed
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                const room = pw - pad * 2 - label_w;
                const vw = @min(tw, room);
                _ = c.SDL_RenderTexture(a.ren, t, &.{ .x = 0, .y = 0, .w = vw, .h = th }, &.{ .x = @round(x + pad + label_w), .y = @round(ry), .w = vw, .h = th });
            }
            ry += row_h;
        }
    }

    // ---------- right-click menu ----------

    fn closeMenu(a: *App) void {
        if (a.menu) |m| {
            for (m.labels) |t| {
                if (t) |tex| c.SDL_DestroyTexture(tex);
            }
            for (m.hints) |t| {
                if (t) |tex| c.SDL_DestroyTexture(tex);
            }
            a.menu = null;
            a.dirty = true;
        }
    }

    fn menuDivAfter(i: usize) bool {
        // Logical groups: View (0..2) | Edit (3..7) | Panels (8..9) | File (10..15) | Trash (16)
        return i == 2 or i == 7 or i == 9 or i == 15;
    }

    fn menuRowY(m: Menu, i: usize, ui: f32) f32 {
        const pad = @round(4 * ui);
        const div_h = @round(9 * ui);
        var y = m.y + pad;
        var k: usize = 0;
        while (k < i) : (k += 1) {
            y += m.row_h;
            if (menuDivAfter(k)) y += div_h;
        }
        return y;
    }

    fn menuHeight(m: Menu, ui: f32) f32 {
        const pad = @round(4 * ui);
        return menuRowY(m, menu_items.len, ui) - m.y + pad;
    }

    fn openMenu(a: *App, mx: f32, my: f32) void {
        a.closeMenu();
        a.hinted = true;
        var m: Menu = .{ .x = mx, .y = my, .row_h = @round(28 * a.ui) };
        var widest: f32 = 0;
        for (menu_items, 0..) |it, i| {
            m.labels[i] = a.textTexture(it.label, a.pal.text);
            // Render hints in white so drawMenu can tint muted vs full text on hover.
            m.hints[i] = a.textTexture(it.hint, .{ .r = 255, .g = 255, .b = 255 });
            var lw: f32 = 0;
            var hw: f32 = 0;
            var th: f32 = 0;
            if (m.labels[i]) |t| _ = c.SDL_GetTextureSize(t, &lw, &th);
            if (m.hints[i]) |t| _ = c.SDL_GetTextureSize(t, &hw, &th);
            widest = @max(widest, lw + hw);
        }
        m.w = widest + @round(64 * a.ui);
        const h = menuHeight(m, a.ui);
        m.x = std.math.clamp(mx, 0, @max(0, a.w - m.w));
        m.y = std.math.clamp(my, 0, @max(0, a.h - h));
        a.menu = m;
        a.dirty = true;
    }

    fn menuRowAt(a: *const App, mx: f32, my: f32) ?usize {
        const m = a.menu orelse return null;
        if (mx < m.x or mx > m.x + m.w) return null;
        for (0..menu_items.len) |i| {
            const ry = menuRowY(m, i, a.ui);
            if (my >= ry and my < ry + m.row_h) return i;
        }
        return null;
    }

    fn toggleHelp(a: *App) void {
        a.help = !a.help;
        a.hinted = true;
        a.closeMenu();
        a.dirty = true;
    }

    fn dropHelp(a: *App) void {
        if (a.help_title) |t| c.SDL_DestroyTexture(t);
        a.help_title = null;
        if (a.help_version) |t| c.SDL_DestroyTexture(t);
        a.help_version = null;
        for (&a.help_tex) |*row| {
            for (row) |*t| {
                if (t.*) |tex| c.SDL_DestroyTexture(tex);
                t.* = null;
            }
        }
    }

    fn drawHelp(a: *App) void {
        if (!a.help) return;
        if (a.help_title == null) {
            a.help_title = a.textTexture("Keys", a.pal.text);
            a.help_version = a.textTexture("butterview " ++ version, a.pal.muted);
            const desc_col: Rgb = .{
                .r = @intFromFloat(@as(f32, @floatFromInt(a.pal.text.r)) * 0.72 + @as(f32, @floatFromInt(a.pal.muted.r)) * 0.28),
                .g = @intFromFloat(@as(f32, @floatFromInt(a.pal.text.g)) * 0.72 + @as(f32, @floatFromInt(a.pal.muted.g)) * 0.28),
                .b = @intFromFloat(@as(f32, @floatFromInt(a.pal.text.b)) * 0.72 + @as(f32, @floatFromInt(a.pal.muted.b)) * 0.28),
            };
            for (help_rows, 0..) |r, i| {
                if (r.key.len == 0) {
                    if (r.what.len > 0) a.help_tex[i][1] = a.textTexture(r.what, a.pal.accent);
                    continue;
                }
                a.help_tex[i][0] = a.textTexture(r.key, a.pal.text);
                a.help_tex[i][1] = a.textTexture(r.what, desc_col);
            }
        }
        // per column: the key part as wide as its widest key, rows a line apart
        var key_w: [2]f32 = .{ 0, 0 };
        var col_w: [2]f32 = .{ 0, 0 };
        var row_h: f32 = @round(20 * a.ui);
        const indent = @round(16 * a.ui);
        const gap = @round(20 * a.ui);
        for (a.help_tex, 0..) |row, i| {
            const col: usize = if (i < help_left.len) 0 else 1;
            var tw: f32 = 0;
            var th: f32 = 0;
            if (row[0]) |t| {
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                key_w[col] = @max(key_w[col], tw);
                row_h = @max(row_h, @round(th * 1.5));
            }
        }
        for (a.help_tex, 0..) |row, i| {
            const col: usize = if (i < help_left.len) 0 else 1;
            var tw: f32 = 0;
            var th: f32 = 0;
            if (row[1]) |t| {
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                col_w[col] = @max(col_w[col], if (row[0] == null) tw else indent + key_w[col] + gap + tw);
            }
        }
        const pad = @round(24 * a.ui);
        const col_gap = @round(48 * a.ui);
        const head_h = row_h * 1.5;
        const foot_h = row_h * 1.45;
        const rows: f32 = @floatFromInt(@max(help_left.len, help_right.len));
        const body_h = row_h * rows;
        const bw = pad * 2 + col_w[0] + col_gap + col_w[1];
        const bh = pad * 2 + head_h + body_h + foot_h;
        const bx = @round((a.w - bw) / 2);
        const by = @round((a.h - bh) / 2);
        _ = c.SDL_SetRenderDrawColor(a.ren, 0, 0, 0, 140);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 0, .y = 0, .w = a.w, .h = a.h });
        a.setColor(a.pal.surface, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx, .y = by, .w = bw, .h = bh });
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderRect(a.ren, &.{ .x = bx, .y = by, .w = bw, .h = bh });
        if (a.help_title) |t| {
            var tw: f32 = 0;
            var th: f32 = 0;
            _ = c.SDL_GetTextureSize(t, &tw, &th);
            a.drawTexture(t, bx + pad, by + pad + (row_h - th) / 2);
        }
        // the version on the right of the title, for bug reports
        if (a.help_version) |t| {
            var tw: f32 = 0;
            var th: f32 = 0;
            _ = c.SDL_GetTextureSize(t, &tw, &th);
            a.drawTexture(t, bx + bw - pad - tw, by + pad + (row_h - th) / 2);
        }
        // the rule under the title, as ghee draws it
        a.setColor(a.pal.muted, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx + pad, .y = @round(by + pad + row_h), .w = bw - pad * 2, .h = @max(1, @round(a.ui)) });
        for (a.help_tex, 0..) |row, i| {
            const col: usize = if (i < help_left.len) 0 else 1;
            const n = if (col == 0) i else i - help_left.len;
            const x = bx + pad + if (col == 0) 0 else col_w[0] + col_gap;
            const y = by + pad + head_h + row_h * @as(f32, @floatFromInt(n));
            if (row[0]) |t| {
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                const kp = @round(5 * a.ui);
                const pill_h = @round(th + 4 * a.ui);
                a.setColor(a.pal.background, 180);
                _ = c.SDL_RenderFillRect(a.ren, &.{ .x = @round(x + indent - kp), .y = @round(y + (row_h - pill_h) / 2), .w = @round(tw + kp * 2), .h = pill_h });
                a.drawTexture(t, x + indent, y + (row_h - th) / 2);
            }
            if (row[1]) |t| {
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                a.drawTexture(t, if (row[0] == null) x else x + indent + key_w[col] + gap, y + (row_h - th) / 2);
            }
        }

        // Quiet single-line footer: license on the left, clickable links on the right
        const fy = @round(by + pad + head_h + body_h + @round(8 * a.ui));
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx + pad, .y = fy, .w = bw - pad * 2, .h = @max(1, @round(a.ui)) });
        const frow_y = fy + @round(8 * a.ui);
        const frow_h = @max(row_h, by + bh - pad - frow_y);
        if (a.textTexture("GPL-3.0-or-later \u{00b7} JustAGuyLinux", a.pal.muted)) |lt| {
            defer c.SDL_DestroyTexture(lt);
            var tw: f32 = 0;
            var th: f32 = 0;
            _ = c.SDL_GetTextureSize(lt, &tw, &th);
            a.drawTexture(lt, bx + pad, frow_y + (frow_h - th) / 2);
        }
        const sep_txt = "  \u{00b7}  ";
        var sep_w_i: c_int = 0;
        if (a.font) |f| _ = c.TTF_GetStringSize(f, sep_txt.ptr, sep_txt.len, &sep_w_i, null);
        const sep_w: f32 = @floatFromInt(sep_w_i);
        var rx = bx + bw - pad;
        var li = help_links.len;
        while (li > 0) {
            li -= 1;
            const lbl = help_links[li].label;
            var lw_i: c_int = 0;
            if (a.font) |f| _ = c.TTF_GetStringSize(f, lbl.ptr, lbl.len, &lw_i, null);
            const lw: f32 = @floatFromInt(lw_i);
            rx -= lw;
            const lr: c.SDL_FRect = .{ .x = @round(rx), .y = @round(frow_y), .w = @round(lw), .h = @round(frow_h) };
            a.help_link_rects[li] = lr;
            const hovered = a.hover_help_link == li;
            if (a.textTexture(lbl, if (hovered) a.pal.accent else a.pal.muted)) |lt| {
                defer c.SDL_DestroyTexture(lt);
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(lt, &tw, &th);
                a.drawTexture(lt, lr.x, lr.y + (lr.h - th) / 2);
            }
            if (hovered) {
                a.setColor(a.pal.accent, 220);
                _ = c.SDL_RenderFillRect(a.ren, &.{ .x = lr.x, .y = @round(lr.y + lr.h - @round(4 * a.ui)), .w = lr.w, .h = @max(1, @round(a.ui)) });
            }
            if (li > 0) {
                rx -= sep_w;
                if (a.textTexture(sep_txt, a.pal.muted)) |st| {
                    defer c.SDL_DestroyTexture(st);
                    var tw: f32 = 0;
                    var th: f32 = 0;
                    _ = c.SDL_GetTextureSize(st, &tw, &th);
                    a.drawTexture(st, @round(rx), frow_y + (frow_h - th) / 2);
                }
            }
        }
    }

    fn helpLinkAt(a: *const App, mx: f32, my: f32) ?usize {
        if (!a.help) return null;
        for (a.help_link_rects, 0..) |r, i| {
            if (mx >= r.x and mx < r.x + r.w and my >= r.y and my < r.y + r.h) return i;
        }
        return null;
    }

    fn drawMenu(a: *App) void {
        const m = a.menu orelse return;
        const pad = @round(4 * a.ui);
        const div_h = @round(9 * a.ui);
        const h = menuHeight(m, a.ui);
        // subtle soft shadow so the menu lifts cleanly off dark images
        _ = c.SDL_SetRenderDrawColor(a.ren, 0, 0, 0, 45);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = m.x + @round(4 * a.ui), .y = m.y + @round(6 * a.ui), .w = m.w + 2, .h = h + 2 });
        _ = c.SDL_SetRenderDrawColor(a.ren, 0, 0, 0, 75);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = m.x + @round(2 * a.ui), .y = m.y + @round(3 * a.ui), .w = m.w + 1, .h = h + 1 });
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = m.x - 1, .y = m.y - 1, .w = m.w + 2, .h = h + 2 });
        a.setColor(a.pal.surface, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = m.x, .y = m.y, .w = m.w, .h = h });
        for (menu_items, 0..) |_, i| {
            const ry = menuRowY(m, i, a.ui);
            const hovered = m.hover != null and m.hover.? == i;
            if (hovered) {
                a.setColor(a.pal.accent, 65);
                _ = c.SDL_RenderFillRect(a.ren, &.{ .x = m.x + pad, .y = ry, .w = m.w - pad * 2, .h = m.row_h });
            }
            var tw: f32 = 0;
            var th: f32 = 0;
            if (m.labels[i]) |t| {
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                a.drawTexture(t, m.x + @round(14 * a.ui), ry + (m.row_h - th) / 2);
            }
            if (m.hints[i]) |t| {
                const hc = if (hovered) a.pal.text else a.pal.muted;
                _ = c.SDL_SetTextureColorMod(t, hc.r, hc.g, hc.b);
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                a.drawTexture(t, m.x + m.w - tw - @round(14 * a.ui), ry + (m.row_h - th) / 2);
            }
            if (menuDivAfter(i)) {
                a.setColor(a.pal.border, 255);
                _ = c.SDL_RenderFillRect(a.ren, &.{ .x = m.x + @round(10 * a.ui), .y = @round(ry + m.row_h + div_h / 2), .w = m.w - @round(20 * a.ui), .h = 1 });
            }
        }
    }

    // ---------- crop ----------

    /// A point on screen, as a pixel of the image as shown.
    fn toImage(a: *App, mx: f32, my: f32) ?[2]f32 {
        const r = a.imageRect() orelse return null;
        const f = a.currentFull() orelse return null;
        const z = a.effectiveZoom();
        const sz = a.shown(f);
        return .{ std.math.clamp((mx - r.x) / z, 0, sz[0]), std.math.clamp((my - r.y) / z, 0, sz[1]) };
    }

    /// Screen rectangle of the current crop selection, if any.
    fn cropBox(a: *App) ?c.SDL_FRect {
        const r = a.imageRect() orelse return null;
        const sel = a.sel orelse return null;
        const z = a.effectiveZoom();
        return .{ .x = @round(r.x + sel.x * z), .y = @round(r.y + sel.y * z), .w = @round(sel.w * z), .h = @round(sel.h * z) };
    }

    /// Which handle, edge, or interior of the crop rectangle `(mx, my)` hits.
    fn cropHit(a: *App, mx: f32, my: f32) CropDrag {
        const b = a.cropBox() orelse return .new;
        const hit = @max(8, @round(10 * a.ui));
        const near_l = @abs(mx - b.x) <= hit;
        const near_r = @abs(mx - (b.x + b.w)) <= hit;
        const near_t = @abs(my - b.y) <= hit;
        const near_b = @abs(my - (b.y + b.h)) <= hit;
        const in_x = mx >= b.x - hit and mx <= b.x + b.w + hit;
        const in_y = my >= b.y - hit and my <= b.y + b.h + hit;
        if (near_t and near_l) return .nw;
        if (near_t and near_r) return .ne;
        if (near_b and near_l) return .sw;
        if (near_b and near_r) return .se;
        if (near_t and in_x) return .n;
        if (near_b and in_x) return .s;
        if (near_l and in_y) return .w;
        if (near_r and in_y) return .e;
        if (mx >= b.x and mx <= b.x + b.w and my >= b.y and my <= b.y + b.h) return .move;
        return .new;
    }

    fn beginCropDrag(a: *App, mx: f32, my: f32) void {
        const p = a.toImage(mx, my) orelse return;
        const mode = a.cropHit(mx, my);
        a.sel_before = a.sel;
        a.sel_anchor = p;
        a.crop_drag = mode;
        if (a.sel) |s| a.crop_orig = s;
        if (mode == .new) a.sel = .{ .x = p[0], .y = p[1], .w = 0, .h = 0 };
        a.dirty = true;
    }

    /// Fit the current crop rectangle to `crop_ratio` / `crop_portrait`,
    /// keeping its center inside the image.
    fn fitCropRatio(a: *App) void {
        const f = a.currentFull() orelse return;
        const sz = a.shown(f);
        const r = a.crop_ratio.value(a.crop_portrait) orelse return;
        const s = a.sel orelse c.SDL_FRect{ .x = sz[0] * 0.1, .y = sz[1] * 0.1, .w = sz[0] * 0.8, .h = sz[1] * 0.8 };
        const cx = s.x + s.w / 2;
        const cy = s.y + s.h / 2;
        var nw = @max(s.w, s.h * r);
        var nh = nw / r;
        if (nw > sz[0]) {
            nw = sz[0];
            nh = nw / r;
        }
        if (nh > sz[1]) {
            nh = sz[1];
            nw = nh * r;
        }
        const nx = std.math.clamp(cx - nw / 2, 0, @max(0, sz[0] - nw));
        const ny = std.math.clamp(cy - nh / 2, 0, @max(0, sz[1] - nh));
        a.sel = .{ .x = @round(nx), .y = @round(ny), .w = @min(sz[0], @max(4, @round(nw))), .h = @min(sz[1], @max(4, @round(nh))) };
        a.dirty = true;
    }

    fn cycleCropRatio(a: *App, flip_orientation: bool) void {
        if (!a.crop) return;
        if (flip_orientation) {
            if (a.crop_ratio == .free or a.crop_ratio == .r1_1) return;
            a.crop_portrait = !a.crop_portrait;
        } else {
            a.crop_ratio = a.crop_ratio.next();
            a.crop_portrait = false;
        }
        if (a.crop_ratio.pair(a.crop_portrait)) |p| {
            a.fitCropRatio();
            a.say("Crop ratio {d}:{d}  ·  Shift-a flips", .{ p[0], p[1] });
        } else {
            a.say("Crop ratio free", .{});
        }
        a.dirty = true;
    }

    /// `x` between `lo` and `hi`; `hi` wins where a picture is too small
    /// for both.
    fn within(x: f32, lo: f32, hi: f32) f32 {
        return @min(hi, @max(lo, x));
    }

    fn dragCrop(a: *App, mx: f32, my: f32, shift: bool) void {
        const anchor = a.sel_anchor orelse return;
        const f = a.currentFull() orelse return;
        const sz = a.shown(f);
        const p = a.toImage(mx, my) orelse return;
        const o = a.crop_orig;
        const min_sz: f32 = 4;
        const lock_r: ?f32 = a.crop_ratio.value(a.crop_portrait) orelse (if (shift) @as(f32, 1.0) else null);
        switch (a.crop_drag) {
            .none => return,
            .new => {
                var dx = p[0] - anchor[0];
                var dy = p[1] - anchor[1];
                if (lock_r) |r| {
                    const max_w = if (dx >= 0) sz[0] - anchor[0] else anchor[0];
                    const max_h = if (dy >= 0) sz[1] - anchor[1] else anchor[1];
                    const max_eff_w = @min(max_w, max_h * r);
                    const w = @min(max_eff_w, @min(@abs(dx), @abs(dy) * r));
                    const h = w / r;
                    dx = if (dx < 0) -w else w;
                    dy = if (dy < 0) -h else h;
                }
                const ex = std.math.clamp(anchor[0] + dx, 0, sz[0]);
                const ey = std.math.clamp(anchor[1] + dy, 0, sz[1]);
                a.sel = .{ .x = @min(anchor[0], ex), .y = @min(anchor[1], ey), .w = @abs(ex - anchor[0]), .h = @abs(ey - anchor[1]) };
            },
            .move => {
                const nx = std.math.clamp(o.x + (p[0] - anchor[0]), 0, @max(0, sz[0] - o.w));
                const ny = std.math.clamp(o.y + (p[1] - anchor[1]), 0, @max(0, sz[1] - o.h));
                a.sel = .{ .x = nx, .y = ny, .w = o.w, .h = o.h };
            },
            .nw, .ne, .sw, .se => {
                const west = a.crop_drag == .nw or a.crop_drag == .sw;
                const north = a.crop_drag == .nw or a.crop_drag == .ne;
                const fx = if (west) o.x + o.w else o.x;
                const fy = if (north) o.y + o.h else o.y;
                if (lock_r) |r| {
                    const max_w = if (west) fx else sz[0] - fx;
                    const max_h = if (north) fy else sz[1] - fy;
                    const max_eff_w = @min(max_w, max_h * r);
                    const want_w = if (west) fx - p[0] else p[0] - fx;
                    const want_h = if (north) fy - p[1] else p[1] - fy;
                    var w = within(@min(want_w, want_h * r), min_sz, max_eff_w);
                    var h = w / r;
                    if (h < min_sz) {
                        w = @min(max_eff_w, min_sz * r);
                        h = w / r;
                    }
                    const x0 = if (west) fx - w else fx;
                    const y0 = if (north) fy - h else fy;
                    a.sel = .{ .x = x0, .y = y0, .w = w, .h = h };
                } else {
                    const x0 = if (west) within(p[0], 0, @max(0, fx - min_sz)) else fx;
                    const x1 = if (west) fx else within(p[0], fx + min_sz, sz[0]);
                    const y0 = if (north) within(p[1], 0, @max(0, fy - min_sz)) else fy;
                    const y1 = if (north) fy else within(p[1], fy + min_sz, sz[1]);
                    a.sel = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
                }
            },
            .n, .s => {
                const north = a.crop_drag == .n;
                const fy = if (north) o.y + o.h else o.y;
                const max_h = if (north) fy else sz[1] - fy;
                var h = within(if (north) fy - p[1] else p[1] - fy, min_sz, max_h);
                var x0 = o.x;
                var w = o.w;
                if (lock_r) |r| {
                    h = @min(h, sz[0] / r);
                    w = h * r;
                    const cx = o.x + o.w / 2;
                    x0 = std.math.clamp(cx - w / 2, 0, @max(0, sz[0] - w));
                }
                const y0 = if (north) fy - h else fy;
                a.sel = .{ .x = x0, .y = y0, .w = w, .h = h };
            },
            .e, .w => {
                const west = a.crop_drag == .w;
                const fx = if (west) o.x + o.w else o.x;
                const max_w = if (west) fx else sz[0] - fx;
                var w = within(if (west) fx - p[0] else p[0] - fx, min_sz, max_w);
                var y0 = o.y;
                var h = o.h;
                if (lock_r) |r| {
                    w = @min(w, sz[1] * r);
                    h = w / r;
                    const cy = o.y + o.h / 2;
                    y0 = std.math.clamp(cy - h / 2, 0, @max(0, sz[1] - h));
                }
                const x0 = if (west) fx - w else fx;
                a.sel = .{ .x = x0, .y = y0, .w = w, .h = h };
            },
        }
        a.dirty = true;
    }

    /// Out of crop mode, letting go of a drag still under way: the next
    /// picture may be smaller than the rectangle being dragged.
    fn endCrop(a: *App) void {
        a.crop = false;
        a.sel = null;
        a.sel_anchor = null;
        a.crop_drag = .none;
    }

    fn cancelCrop(a: *App) void {
        a.endCrop();
        a.crop_ratio = .free;
        a.crop_portrait = false;
        a.crop_bar_hover = null;
        a.dirty = true;
    }

    fn dropCropBar(a: *App) void {
        for (&a.crop_bar_tex) |*t| {
            if (t.*) |tex| c.SDL_DestroyTexture(tex);
            t.* = null;
        }
    }

    fn cropBarAt(a: *const App, mx: f32, my: f32) ?usize {
        if (!a.crop) return null;
        const bar = a.crop_bar;
        if (mx < bar.x or mx >= bar.x + bar.w or my < bar.y or my >= bar.y + bar.h) return null;
        for (a.crop_btns, 0..) |b, i| {
            if (mx >= b.x and mx < b.x + b.w and my >= b.y and my < b.y + b.h) return i;
        }
        return null;
    }

    fn cropBarHitBar(a: *const App, mx: f32, my: f32) bool {
        if (!a.crop) return false;
        const bar = a.crop_bar;
        return mx >= bar.x and mx < bar.x + bar.w and my >= bar.y and my < bar.y + bar.h;
    }

    fn clickCropBar(a: *App, idx: usize) void {
        const ratios = [_]CropRatio{ .free, .r1_1, .r16_9, .r16_10, .r4_3, .r3_2, .r21_9 };
        if (idx < ratios.len) {
            const target = ratios[idx];
            if (target == a.crop_ratio and target != .free and target != .r1_1) {
                a.crop_portrait = !a.crop_portrait;
            } else {
                a.crop_ratio = target;
                a.crop_portrait = false;
            }
            if (a.crop_ratio != .free) a.fitCropRatio();
            a.dirty = true;
        } else if (idx == 7) {
            a.cycleCropRatio(true);
        } else if (idx == 8) {
            a.saveCopy();
        } else if (idx == 9) {
            a.cancelCrop();
        }
    }

    fn drawCrop(a: *App) void {
        if (!a.crop) return;
        const box = a.cropBox() orelse return;
        const v = a.viewRect();
        // Clip only the dimmed exterior to the viewport; keep the border and
        // 8 handles unclipped so edge handles never get sliced in half.
        _ = c.SDL_SetRenderClipRect(a.ren, &.{ .x = @intFromFloat(v.x), .y = @intFromFloat(v.y), .w = @intFromFloat(v.w), .h = @intFromFloat(v.h) });
        _ = c.SDL_SetRenderDrawColor(a.ren, 0, 0, 0, 150);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = v.x, .y = v.y, .w = v.w, .h = box.y - v.y });
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = v.x, .y = box.y + box.h, .w = v.w, .h = v.y + v.h - box.y - box.h });
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = v.x, .y = box.y, .w = box.x - v.x, .h = box.h });
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = box.x + box.w, .y = box.y, .w = v.x + v.w - box.x - box.w, .h = box.h });
        // subtle rule-of-thirds guides while dragging
        if (a.crop_drag != .none and box.w >= 24 and box.h >= 24) {
            _ = c.SDL_SetRenderDrawColor(a.ren, 255, 255, 255, 70);
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = @round(box.x + box.w / 3), .y = box.y, .w = 1, .h = box.h });
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = @round(box.x + box.w * 2 / 3), .y = box.y, .w = 1, .h = box.h });
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = box.x, .y = @round(box.y + box.h / 3), .w = box.w, .h = 1 });
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = box.x, .y = @round(box.y + box.h * 2 / 3), .w = box.w, .h = 1 });
        }
        _ = c.SDL_SetRenderClipRect(a.ren, null);
        a.setColor(a.pal.accent, 255);
        _ = c.SDL_RenderRect(a.ren, &box);
        _ = c.SDL_RenderRect(a.ren, &.{ .x = box.x - 1, .y = box.y - 1, .w = box.w + 2, .h = box.h + 2 });
        // crisp corner & edge midpoint handles
        const hs = @max(6, @round(8 * a.ui));
        const half = hs / 2;
        const pts = [_][2]f32{
            .{ box.x, box.y },
            .{ box.x + box.w, box.y },
            .{ box.x, box.y + box.h },
            .{ box.x + box.w, box.y + box.h },
            .{ box.x + box.w / 2, box.y },
            .{ box.x + box.w / 2, box.y + box.h },
            .{ box.x, box.y + box.h / 2 },
            .{ box.x + box.w, box.y + box.h / 2 },
        };
        for (pts) |pt| {
            const hx = @round(pt[0] - half);
            const hy = @round(pt[1] - half);
            _ = c.SDL_SetRenderDrawColor(a.ren, 0, 0, 0, 180);
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = hx - 1, .y = hy - 1, .w = hs + 2, .h = hs + 2 });
            a.setColor(a.pal.accent, 255);
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = hx, .y = hy, .w = hs, .h = hs });
        }

        // Minimal floating crop toolbar at the bottom of the canvas (only visible in crop mode).
        if (a.font == null) return;
        var tws: [crop_bar_labels.len]f32 = @splat(0);
        var ths: [crop_bar_labels.len]f32 = @splat(0);
        for (crop_bar_labels, 0..) |lbl, i| {
            if (a.crop_bar_tex[i] == null) a.crop_bar_tex[i] = a.textTexture(lbl, .{ .r = 255, .g = 255, .b = 255 });
            if (a.crop_bar_tex[i]) |t| _ = c.SDL_GetTextureSize(t, &tws[i], &ths[i]);
        }
        const pad = @round(6 * a.ui);
        const gap = @round(4 * a.ui);
        const btn_px = @round(9 * a.ui);
        const btn_h = @round(26 * a.ui);
        const div_w = @round(11 * a.ui);
        var total_w: f32 = pad * 2;
        for (0..crop_bar_labels.len) |i| {
            total_w += tws[i] + btn_px * 2;
            if (i + 1 < crop_bar_labels.len) total_w += if (i == 7) div_w else gap;
        }
        const bar_h = btn_h + pad * 2;
        const bx = @round(v.x + (v.w - total_w) / 2);
        const by = @round(v.y + v.h - bar_h - @round(14 * a.ui));
        a.crop_bar = .{ .x = bx, .y = by, .w = total_w, .h = bar_h };

        // soft shadow + surface + 1px border
        _ = c.SDL_SetRenderDrawColor(a.ren, 0, 0, 0, 50);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx + @round(3 * a.ui), .y = by + @round(5 * a.ui), .w = total_w + 2, .h = bar_h + 2 });
        _ = c.SDL_SetRenderDrawColor(a.ren, 0, 0, 0, 80);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx + @round(1 * a.ui), .y = by + @round(2 * a.ui), .w = total_w + 1, .h = bar_h + 1 });
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx - 1, .y = by - 1, .w = total_w + 2, .h = bar_h + 2 });
        a.setColor(a.pal.surface, 245);
        _ = c.SDL_RenderFillRect(a.ren, &a.crop_bar);

        const active_ratio_idx: usize = @backingInt(a.crop_ratio);
        const can_flip = a.crop_ratio != .free and a.crop_ratio != .r1_1;
        var cx = bx + pad;
        for (0..crop_bar_labels.len) |i| {
            const bw = @round(tws[i] + btn_px * 2);
            const r: c.SDL_FRect = .{ .x = @round(cx), .y = @round(by + pad), .w = bw, .h = btn_h };
            a.crop_btns[i] = r;
            const hovered = a.crop_bar_hover != null and a.crop_bar_hover.? == i;
            const is_active = (i < 7 and i == active_ratio_idx) or (i == 7 and can_flip and a.crop_portrait);
            const is_save = i == 8;
            if (is_active or is_save) {
                a.setColor(a.pal.accent, if (hovered) 255 else if (is_save) 225 else 240);
                _ = c.SDL_RenderFillRect(a.ren, &r);
            } else if (hovered and (i != 7 or can_flip)) {
                a.setColor(a.pal.accent, 55);
                _ = c.SDL_RenderFillRect(a.ren, &r);
            } else if (i == 9) {
                a.setColor(a.pal.border, 140);
                _ = c.SDL_RenderFillRect(a.ren, &r);
            }
            if (a.crop_bar_tex[i]) |t| {
                const tc = if (is_active or is_save) a.pal.background else if (i == 7 and !can_flip) a.pal.muted else a.pal.text;
                _ = c.SDL_SetTextureColorMod(t, tc.r, tc.g, tc.b);
                a.drawTexture(t, r.x + btn_px, r.y + (btn_h - ths[i]) / 2);
            }
            cx += bw;
            if (i == 7) {
                const dx = @round(cx + div_w / 2);
                a.setColor(a.pal.border, 255);
                _ = c.SDL_RenderFillRect(a.ren, &.{ .x = dx, .y = @round(by + pad + 3 * a.ui), .w = 1, .h = btn_h - @round(6 * a.ui) });
                cx += div_w;
            } else if (i + 1 < crop_bar_labels.len) {
                cx += gap;
            }
        }
    }

    // ---------- drawing ----------

    fn setColor(a: *App, col: Rgb, alpha: u8) void {
        _ = c.SDL_SetRenderDrawColor(a.ren, col.r, col.g, col.b, alpha);
    }

    fn textTexture(a: *App, text: []const u8, col: Rgb) ?*c.SDL_Texture {
        const font = a.font orelse return null;
        if (text.len == 0) return null;
        const s = c.TTF_RenderText_Blended(font, text.ptr, text.len, .{ .r = col.r, .g = col.g, .b = col.b, .a = 255 }) orelse return null;
        defer c.SDL_DestroySurface(s);
        return c.SDL_CreateTextureFromSurface(a.ren, s);
    }

    fn drawTexture(a: *App, tex: *c.SDL_Texture, x: f32, y: f32) void {
        var tw: f32 = 0;
        var th: f32 = 0;
        _ = c.SDL_GetTextureSize(tex, &tw, &th);
        const dst: c.SDL_FRect = .{ .x = @round(x), .y = @round(y), .w = tw, .h = th };
        _ = c.SDL_RenderTexture(a.ren, tex, null, &dst);
    }

    fn drawStrip(a: *App) void {
        const sh = a.stripH();
        if (sh == 0) return;
        const n = a.items.items.len;
        a.setColor(a.pal.surface, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 0, .y = 0, .w = a.w, .h = sh });

        const pad = @round(6 * a.ui);
        const cell_h = sh - pad * 2;
        const cell_w = @round(cell_h * 1.5);
        const pitch = cell_w + pad;
        const total = pitch * @as(f32, @floatFromInt(n)) + pad;
        if (a.strip_follow) {
            const center = pad + pitch * @as(f32, @floatFromInt(a.cur)) + cell_w / 2;
            a.strip_scroll = center - a.w / 2;
        }
        a.strip_scroll = std.math.clamp(a.strip_scroll, 0, @max(0, total - a.w));

        const first: usize = @intFromFloat(@max(0, @floor((a.strip_scroll - pad) / pitch)));
        var i = first;
        while (i < n) : (i += 1) {
            const x = pad + pitch * @as(f32, @floatFromInt(i)) - a.strip_scroll;
            if (x > a.w) break;
            const it = &a.items.items[i];
            const cell: c.SDL_FRect = .{ .x = @round(x), .y = pad, .w = cell_w, .h = cell_h };
            a.setColor(a.pal.background, 255);
            _ = c.SDL_RenderFillRect(a.ren, &cell);
            if (it.thumb) |t| {
                // fit inside the cell, centered
                const f = @min(cell.w / it.thumb_w, cell.h / it.thumb_h);
                const tw = @round(it.thumb_w * f);
                const th = @round(it.thumb_h * f);
                const dst: c.SDL_FRect = .{ .x = @round(cell.x + (cell.w - tw) / 2), .y = @round(cell.y + (cell.h - th) / 2), .w = tw, .h = th };
                _ = c.SDL_RenderTexture(a.ren, t, null, &dst);
            } else if (it.thumb_state == .failed) {
                a.drawFailedMark(cell);
            }
            if (i == a.cur) {
                a.setColor(a.pal.accent, 255);
                const b = @max(2, @round(2 * a.ui));
                var k: f32 = 0;
                while (k < b) : (k += 1) {
                    _ = c.SDL_RenderRect(a.ren, &.{ .x = cell.x - 1 - k, .y = cell.y - 1 - k, .w = cell.w + 2 + 2 * k, .h = cell.h + 2 + 2 * k });
                }
            }
        }
        if (total > a.w) {
            const bar_h = @max(2, @round(3 * a.ui));
            const thumb_w = @max(@round(24 * a.ui), a.w * (a.w / total));
            const max_scroll = @max(1, total - a.w);
            const thumb_x = (a.strip_scroll / max_scroll) * (a.w - thumb_w);
            a.setColor(a.pal.muted, 160);
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = @round(thumb_x), .y = sh - 1 - bar_h, .w = @round(thumb_w), .h = bar_h });
        }
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 0, .y = sh - 1, .w = a.w, .h = 1 });
    }

    /// Subtle centered X inside a thumbnail tile whose image could not decode.
    fn drawFailedMark(a: *App, cell: c.SDL_FRect) void {
        const r = @round(7 * a.ui);
        const cx = @round(cell.x + cell.w / 2);
        const cy = @round(cell.y + cell.h / 2);
        a.setColor(a.pal.muted, 150);
        _ = c.SDL_RenderLine(a.ren, cx - r, cy - r, cx + r, cy + r);
        _ = c.SDL_RenderLine(a.ren, cx + r, cy - r, cx - r, cy + r);
    }

    fn ensureChecker(a: *App) ?*c.SDL_Texture {
        if (a.checker_tex) |t| return t;
        const sq: c_int = @max(6, @as(c_int, @intFromFloat(@round(10 * a.ui))));
        const sz = sq * 2;
        const s = c.SDL_CreateSurface(sz, sz, c.SDL_PIXELFORMAT_RGBA32) orelse return null;
        defer c.SDL_DestroySurface(s);
        // Subtle two-tone checkerboard blended from the active theme so
        // transparent PNGs/WebPs/SVGs stay legible on both dark & light themes.
        const c1 = a.pal.background;
        const mix = struct {
            fn f(bg: u8, fg: u8, t: f32) u8 {
                return @intFromFloat(@as(f32, @floatFromInt(bg)) * (1 - t) + @as(f32, @floatFromInt(fg)) * t);
            }
        }.f;
        const c2: Rgb = .{ .r = mix(c1.r, a.pal.text.r, 0.12), .g = mix(c1.g, a.pal.text.g, 0.12), .b = mix(c1.b, a.pal.text.b, 0.12) };
        const px: [*]u8 = @ptrCast(s.*.pixels.?);
        const pitch: usize = @intCast(s.*.pitch);
        const sq_u: usize = @intCast(sq);
        const sz_u: usize = @intCast(sz);
        var y: usize = 0;
        while (y < sz_u) : (y += 1) {
            const row = px + y * pitch;
            var x: usize = 0;
            while (x < sz_u) : (x += 1) {
                const col = if ((x < sq_u) == (y < sq_u)) c1 else c2;
                row[x * 4 ..][0..4].* = .{ col.r, col.g, col.b, 255 };
            }
        }
        const tex = c.SDL_CreateTextureFromSurface(a.ren, s) orelse return null;
        _ = c.SDL_SetTextureScaleMode(tex, c.SDL_SCALEMODE_NEAREST);
        a.checker_tex = tex;
        return tex;
    }

    fn dropEmpty(a: *App) void {
        for (&a.empty_tex) |*t| {
            if (t.*) |tex| c.SDL_DestroyTexture(tex);
            t.* = null;
        }
    }

    /// Nothing to show: say so, and offer the open dialog.
    fn drawEmpty(a: *App) void {
        const font = a.font orelse return;
        const ui = a.ui;
        if (a.empty_tex[0] == null) {
            _ = c.TTF_SetFontSize(font, @round(20 * ui));
            if (a.refused.len > 0) {
                var buf: [512]u8 = undefined;
                const head = std.fmt.bufPrintSentinel(&buf, "Can't show {s}", .{a.refused}, 0) catch "Can't show that file";
                a.empty_tex[0] = a.textTexture(head, a.pal.text);
            } else {
                a.empty_tex[0] = a.textTexture("Nothing to show", a.pal.text);
            }
            _ = c.TTF_SetFontSize(font, @round(13 * ui));
            a.empty_tex[1] = a.textTexture(if (a.refused.len > 0)
                "butterview only opens images. Drop one or a folder here, or press Backspace for folders"
            else
                "Drop an image or a folder here, or press Backspace for folders", a.pal.muted);
            a.empty_tex[2] = a.textTexture("Open an image\u{2026}   o", a.pal.background);
        }
        var tw: [3]f32 = @splat(0);
        var th: [3]f32 = @splat(0);
        for (a.empty_tex, 0..) |t, i| {
            if (t) |tex| _ = c.SDL_GetTextureSize(tex, &tw[i], &th[i]);
        }
        const gap = @round(14 * ui);
        const pad = @round(16 * ui);
        const btn_h = @round(34 * ui);
        const total = th[0] + gap + th[1] + gap * 2 + btn_h;
        var y = @round((a.h - a.statusH() - total) / 2);
        if (a.empty_tex[0]) |t| a.drawTexture(t, (a.w - tw[0]) / 2, y);
        y += th[0] + gap;
        if (a.empty_tex[1]) |t| a.drawTexture(t, (a.w - tw[1]) / 2, y);
        y += th[1] + gap * 2;
        a.open_btn = .{ .x = @round((a.w - tw[2]) / 2 - pad), .y = y, .w = tw[2] + pad * 2, .h = btn_h };
        a.setColor(a.pal.accent, 255);
        _ = c.SDL_RenderFillRect(a.ren, &a.open_btn);
        if (a.empty_tex[2]) |t| a.drawTexture(t, a.open_btn.x + pad, y + (btn_h - th[2]) / 2);
    }

    fn drawImage(a: *App) void {
        const v = a.viewRect();
        if (a.items.items.len == 0) return a.drawEmpty();
        const it = &a.items.items[a.cur];
        _ = c.SDL_SetRenderClipRect(a.ren, &.{ .x = @intFromFloat(v.x), .y = @intFromFloat(v.y), .w = @intFromFloat(v.w), .h = @intFromFloat(v.h) });
        defer _ = c.SDL_SetRenderClipRect(a.ren, null);

        if (a.currentFull()) |f| {
            if (f.tex) |tex| {
                const z = a.effectiveZoom();
                // the texture's own (unturned) size; the turn happens about
                // its center, so the same rectangle serves all four ways up
                const dw = f.w * z;
                const dh = f.h * z;
                const dst: c.SDL_FRect = .{
                    .x = @round(v.x + (v.w - dw) / 2 + a.pan_x),
                    .y = @round(v.y + (v.h - dh) / 2 + a.pan_y),
                    .w = @round(dw),
                    .h = @round(dh),
                };
                // big pixels stay square when you zoom right in
                _ = c.SDL_SetTextureScaleMode(tex, if (z >= 3 and f.whole) c.SDL_SCALEMODE_NEAREST else c.SDL_SCALEMODE_LINEAR);
                if (timing_on and !image_marked) {
                    image_marked = true;
                    mark("image on screen");
                }
                if (f.has_alpha) {
                    if (a.ensureChecker()) |chk| {
                        if (a.imageRect()) |box| {
                            const rbox: c.SDL_FRect = .{ .x = @round(box.x), .y = @round(box.y), .w = @round(box.w), .h = @round(box.h) };
                            _ = c.SDL_RenderTextureTiled(a.ren, chk, null, 1.0, &rbox);
                        }
                    }
                }
                if (a.rot == 0 and !a.flip_h) {
                    _ = c.SDL_RenderTexture(a.ren, tex, null, &dst);
                } else {
                    const fl: c.SDL_FlipMode = if (a.flip_h) c.SDL_FLIP_HORIZONTAL else c.SDL_FLIP_NONE;
                    _ = c.SDL_RenderTextureRotated(a.ren, tex, null, &dst, 90.0 * @as(f64, @floatFromInt(a.rot)), null, fl);
                }
                // drawn larger than the copy we hold: ask for the real thing
                if (!f.whole and dw > f.tex_w * 1.02 and a.sharp_id != f.id) {
                    a.sharp_id = f.id;
                    a.plan();
                }
                return;
            }
            if (f.failed) {
                if (a.failed_tex == null or a.failed_for != it.id) {
                    if (a.failed_tex) |old| c.SDL_DestroyTexture(old);
                    var fbuf: [512]u8 = undefined;
                    const msg = std.fmt.bufPrint(&fbuf, "Cannot display {s}", .{it.name}) catch "Cannot display image";
                    a.failed_tex = a.textTexture(msg, a.pal.muted);
                    a.failed_for = it.id;
                }
                if (a.failed_tex) |ft| {
                    var tw: f32 = 0;
                    var th: f32 = 0;
                    _ = c.SDL_GetTextureSize(ft, &tw, &th);
                    a.drawTexture(ft, v.x + (v.w - tw) / 2, v.y + (v.h - th) / 2);
                }
                return;
            }
        }
        // not decoded yet: the thumbnail, large, so there is never a blank
        if (it.thumb) |t| {
            const f = @min(v.w / it.thumb_w, v.h / it.thumb_h);
            const dw = it.thumb_w * f;
            const dh = it.thumb_h * f;
            _ = c.SDL_SetTextureAlphaMod(t, 150);
            _ = c.SDL_RenderTexture(a.ren, t, null, &.{ .x = @round(v.x + (v.w - dw) / 2), .y = @round(v.y + (v.h - dh) / 2), .w = @round(dw), .h = @round(dh) });
            _ = c.SDL_SetTextureAlphaMod(t, 255);
        }
    }

    fn drawStatus(a: *App) void {
        const sh = a.statusH();
        if (sh == 0) {
            // full screen: only a toast, in a small box over the picture
            if (a.toast.items.len > 0 and c.SDL_GetTicks() < a.toast_until) {
                if (a.toast_tex == null) a.toast_tex = a.textTexture(a.toast.items, a.pal.accent);
                if (a.toast_tex) |t| {
                    var tw: f32 = 0;
                    var th: f32 = 0;
                    _ = c.SDL_GetTextureSize(t, &tw, &th);
                    const pad = @round(10 * a.ui);
                    const bx = a.w - tw - pad * 3;
                    const by = a.h - th - pad * 3;
                    a.setColor(a.pal.surface, 230);
                    _ = c.SDL_RenderFillRect(a.ren, &.{ .x = bx, .y = by, .w = tw + pad * 2, .h = th + pad * 2 });
                    a.drawTexture(t, bx + pad, by + pad);
                }
            }
            return;
        }
        const y = a.h - sh;
        a.setColor(a.pal.surface, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 0, .y = y, .w = a.w, .h = sh });
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 0, .y = y, .w = a.w, .h = 1 });

        const StatusBuf = struct {
            data: [512]u8 = undefined,
            len: usize = 0,
            fn append(b: *@This(), s: []const u8) void {
                const room = @min(s.len, b.data.len - b.len);
                @memcpy(b.data[b.len .. b.len + room], s[0..room]);
                b.len += room;
            }
            fn print(b: *@This(), comptime fmt: []const u8, args: anytype) void {
                const s = std.fmt.bufPrint(b.data[b.len..], fmt, args) catch return;
                b.len += s.len;
            }
            fn slice(b: *const @This()) []const u8 {
                return b.data[0..b.len];
            }
        };
        var buf: StatusBuf = .{};
        const n = a.items.items.len;
        if (a.view) |v| {
            if (n == 0) {
                buf.print("No images in {s}", .{tilde(a.dir)});
            } else {
                const idx = v.hover_grid orelse @min(v.grid_sel, n - 1);
                const it = a.items.items[idx];
                buf.print("{s}  ·  {d} / {d}", .{ it.name, idx + 1, n });
            }
        } else if (n == 0 and a.refused.len > 0) {
            buf.print("{s} is not an image", .{a.refused});
        } else if (n == 0) {
            buf.print("No images in {s}", .{tilde(a.dir)});
        } else {
            const it = a.items.items[a.cur];
            buf.print("{s}  ·  {d} / {d}", .{ it.name, a.cur + 1, n });
            if (a.currentFull()) |f| {
                if (f.failed) {
                    buf.append("  ·  cannot be shown");
                } else {
                    buf.print("  ·  {d} × {d}  ·  {d}%", .{
                        @as(u32, @intFromFloat(f.w)),
                        @as(u32, @intFromFloat(f.h)),
                        @as(u32, @intFromFloat(@round(a.effectiveZoom() * 100))),
                    });
                    if (f.animated()) {
                        buf.append(if (f.paused) "  ·  GIF paused" else "  ·  GIF");
                    }
                    if (a.rot != 0 or a.flip_h) buf.append(if (a.flip_h and a.rot == 0) "  ·  flipped, not saved" else "  ·  turned, not saved");
                    if (a.crop) {
                        if (a.sel) |r| {
                            if (a.crop_ratio.pair(a.crop_portrait)) |rp| {
                                buf.print("  ·  crop {d} × {d} ({d}:{d})", .{ @as(u32, @intFromFloat(@round(r.w))), @as(u32, @intFromFloat(@round(r.h))), rp[0], rp[1] });
                            } else {
                                buf.print("  ·  crop {d} × {d}", .{ @as(u32, @intFromFloat(@round(r.w))), @as(u32, @intFromFloat(@round(r.h))) });
                            }
                        } else buf.append("  ·  crop: drag a rectangle");
                    }
                }
            }
        }
        const status_s = buf.slice();
        if (!std.mem.eql(u8, status_s, a.status_text.items) or a.status_tex == null) {
            a.status_text.clearRetainingCapacity();
            a.status_text.appendSlice(gpa, status_s) catch {};
            if (a.status_tex) |t| c.SDL_DestroyTexture(t);
            a.status_tex = a.textTexture(status_s, a.pal.text);
        }

        // Draw right-hand toast/hint first so left status text clips cleanly
        // instead of overlapping on narrow/tiled windows.
        var right_w: f32 = 0;
        const pad_x = @round(12 * a.ui);
        if (a.toast.items.len > 0 and c.SDL_GetTicks() < a.toast_until) {
            if (a.toast_tex == null) a.toast_tex = a.textTexture(a.toast.items, a.pal.accent);
            if (a.toast_tex) |t| {
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                const max_tw = @max(0, a.w - pad_x * 2);
                const draw_w = @min(tw, max_tw);
                _ = c.SDL_RenderTexture(a.ren, t, &.{ .x = 0, .y = 0, .w = draw_w, .h = th }, &.{ .x = @round(a.w - draw_w - pad_x), .y = @round(y + (sh - th) / 2), .w = draw_w, .h = th });
                right_w = draw_w + pad_x;
            }
        } else if (a.view != null) {
            if (a.view_hint_tex == null) a.view_hint_tex = a.textTexture("Tab  switch      + -  size      Del  trash", a.pal.muted);
            if (a.view_hint_tex) |t| {
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                if (tw + pad_x * 3 < a.w) {
                    a.drawTexture(t, a.w - tw - pad_x, y + (sh - th) / 2);
                    right_w = tw + pad_x;
                }
            }
        } else if (!a.hinted) {
            // where the menu and the keys are, until they have been found
            if (a.hint_tex == null) a.hint_tex = a.textTexture("right-click  menu      ?  keys", a.pal.muted);
            if (a.hint_tex) |t| {
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                if (tw + pad_x * 3 < a.w) {
                    a.drawTexture(t, a.w - tw - pad_x, y + (sh - th) / 2);
                    right_w = tw + pad_x;
                }
            }
        }
        if (a.status_tex) |t| {
            var tw: f32 = 0;
            var th: f32 = 0;
            _ = c.SDL_GetTextureSize(t, &tw, &th);
            const avail = @max(0, a.w - right_w - pad_x * 2 - (if (right_w > 0) pad_x else 0));
            const draw_w = @min(tw, avail);
            if (draw_w > 0) {
                _ = c.SDL_RenderTexture(a.ren, t, &.{ .x = 0, .y = 0, .w = draw_w, .h = th }, &.{ .x = pad_x, .y = @round(y + (sh - th) / 2), .w = draw_w, .h = th });
            }
        }
    }

    fn render(a: *App) void {
        a.setColor(a.pal.background, 255);
        _ = c.SDL_RenderClear(a.ren);
        a.drawImage();
        a.drawCrop();
        a.drawStrip();
        a.drawInfo();
        a.drawStatus();
        a.drawView();
        a.drawMenu();
        a.drawHelp();
        a.drawConfirm();
    }

    fn present(a: *App) void {
        a.render();
        _ = c.SDL_RenderPresent(a.ren);
        a.dirty = false;
    }

    fn resized(a: *App) void {
        var pw: c_int = 0;
        var ph: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(a.window, &pw, &ph);
        a.w = @floatFromInt(pw);
        a.h = @floatFromInt(ph);
        var lw: c_int = 0;
        var lh: c_int = 0;
        _ = c.SDL_GetWindowSize(a.window, &lw, &lh);
        a.density = if (lw > 0) a.w / @as(f32, @floatFromInt(lw)) else 1;
        if (timing_on) eprint("        window now {d}x{d} px ({d}x{d} logical)\n", .{ pw, ph, lw, lh });
        a.updateScale();
        a.clampPan();
        a.dirty = true;
    }

    fn syncThumbSize(a: *App) bool {
        const want_hi = a.ui > 1.01 or a.thumb_scale > 1.01;
        const tw: c_int = if (want_hi) thumb_px_w else 192;
        const th: c_int = if (want_hi) thumb_px_h else 108;
        c.SDL_LockMutex(a.sh.mutex);
        const grew = tw > a.sh.thumb_w_max;
        a.sh.thumb_w_max = tw;
        a.sh.thumb_h_max = th;
        c.SDL_UnlockMutex(a.sh.mutex);
        return grew;
    }

    /// The thumbnails were made for smaller cells: make them again.
    fn remakeThumbs(a: *App) void {
        for (a.items.items) |*it| {
            if (it.thumb) |t| c.SDL_DestroyTexture(t);
            it.thumb = null;
            it.thumb_state = .none;
        }
        a.thumb_count = 0;
        a.plan();
    }

    /// Re-size font and drop cached UI textures when moving between monitors
    /// with different HiDPI display scales.
    fn updateScale(a: *App) void {
        const win = a.window orelse return;
        const new_ui = @max(1, @max(c.SDL_GetWindowDisplayScale(win), a.density));
        if (@abs(new_ui - a.ui) < 0.01) return;
        a.ui = new_ui;
        if (a.syncThumbSize()) a.remakeThumbs();
        if (a.font) |f| _ = c.TTF_SetFontSize(f, @round(13 * a.ui));
        a.dropUiTextures();
        a.dirty = true;
    }

    fn dropUiTextures(a: *App) void {
        if (a.status_tex) |t| c.SDL_DestroyTexture(t);
        a.status_tex = null;
        if (a.toast_tex) |t| c.SDL_DestroyTexture(t);
        a.toast_tex = null;
        if (a.hint_tex) |t| c.SDL_DestroyTexture(t);
        a.hint_tex = null;
        if (a.view_hint_tex) |t| c.SDL_DestroyTexture(t);
        a.view_hint_tex = null;
        if (a.checker_tex) |t| c.SDL_DestroyTexture(t);
        a.checker_tex = null;
        if (a.failed_tex) |t| c.SDL_DestroyTexture(t);
        a.failed_tex = null;
        a.dropEmpty();
        a.dropHelp();
        a.dropCropBar();
        if (a.view) |*v| v.dropTextures();
        if (a.confirm_trash) a.askTrash();
        a.info_for = 0;
        a.closeMenu();
    }

    fn updateCursor(a: *App, mx: f32, my: f32) void {
        if (a.confirm_trash) {
            const y = a.confirm_yes;
            const n = a.confirm_no;
            const over = (mx >= y.x and mx < y.x + y.w and my >= y.y and my < y.y + y.h) or
                (mx >= n.x and mx < n.x + n.w and my >= n.y and my < n.y + n.h);
            a.cursors.set(if (over) .pointer else .default);
            return;
        }
        if (a.help) {
            a.cursors.set(if (a.helpLinkAt(mx, my) != null) .pointer else .default);
            return;
        }
        if (a.menu != null) {
            a.cursors.set(if (a.menuRowAt(mx, my) != null) .pointer else .default);
            return;
        }
        if (a.view) |*v| {
            const over = v.rowAt(mx, my, a.ui) != null or v.cellAt(mx, my, a.items.items.len) != null;
            a.cursors.set(if (over) .pointer else .default);
            return;
        }
        if (a.crop) {
            if (a.cropBarAt(mx, my) != null) {
                a.cursors.set(.pointer);
                return;
            }
            if (a.cropBarHitBar(mx, my)) {
                a.cursors.set(.default);
                return;
            }
            const mode = if (a.crop_drag != .none) a.crop_drag else a.cropHit(mx, my);
            if (mode == .new and my < a.stripH()) {
                a.cursors.set(.pointer);
                return;
            }
            a.cursors.set(switch (mode) {
                .none, .new => .crosshair,
                .move => .move,
                .nw, .se => .nwse,
                .ne, .sw => .nesw,
                .e, .w => .ew,
                .n, .s => .ns,
            });
            return;
        }
        if (my < a.stripH()) {
            a.cursors.set(.pointer);
            return;
        }
        if (mx >= a.w - a.infoW() or my >= a.h - a.statusH()) {
            a.cursors.set(if (a.infoRowAt(mx, my) != null) .pointer else .default);
            return;
        }
        if (a.items.items.len == 0) {
            const b = a.open_btn;
            const over = mx >= b.x and mx < b.x + b.w and my >= b.y and my < b.y + b.h;
            a.cursors.set(if (over) .pointer else .default);
            return;
        }
        if (a.dragging) {
            a.cursors.set(.move);
            return;
        }
        if (a.currentFull()) |f| {
            const v = a.viewRect();
            const sz = a.shown(f);
            const z = a.effectiveZoom();
            if (sz[0] * z > v.w + 1 or sz[1] * z > v.h + 1) {
                a.cursors.set(.move);
                return;
            }
        }
        a.cursors.set(.default);
    }

    fn title(a: *App) void {
        var buf: [512]u8 = undefined;
        const t = if (a.items.items.len > 0)
            std.fmt.bufPrintSentinel(&buf, "{s} — butterview", .{a.items.items[a.cur].name}, 0) catch return
        else
            std.fmt.bufPrintSentinel(&buf, "butterview", .{}, 0) catch return;
        _ = c.SDL_SetWindowTitle(a.window, t.ptr);
    }

    // ---------- another folder ----------

    /// Show `path` (a folder, or an image in one) in place of what is up:
    /// the workers forget what they were about to decode, every texture
    /// and path goes, the new folder is listed.
    fn reopen(a: *App, raw_path: []const u8) void {
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = realPath(raw_path, &real_buf) orelse raw_path;
        var info: c.SDL_PathInfo = undefined;
        const z = gpa.dupeSentinel(u8, path, 0) catch return;
        defer gpa.free(z);
        if (!c.SDL_GetPathInfo(z.ptr, &info)) {
            a.say("No such file or folder", .{});
            return;
        }
        // Not an image: keep what is up and say so.
        if (info.type != c.SDL_PATHTYPE_DIRECTORY and !isImage(std.fs.path.basename(path))) {
            a.say("Can't show {s}: butterview only opens images", .{std.fs.path.basename(path)});
            return;
        }
        a.closeMenu();
        a.cancelTrash();
        c.SDL_LockMutex(a.sh.mutex);
        a.sh.want_full_n = 0;
        a.sh.want_thumb.clearRetainingCapacity();
        a.sh.paths.clearRetainingCapacity();
        c.SDL_UnlockMutex(a.sh.mutex);
        for (a.items.items) |*it| {
            if (it.thumb) |t| c.SDL_DestroyTexture(t);
            gpa.free(it.path);
        }
        a.thumb_count = 0;
        a.items.clearRetainingCapacity();
        for (&a.cache) |*f| f.clear();
        a.sharp_id = 0;
        a.rot = 0;
        a.flip_h = false;
        a.endCrop();
        a.fit = true;
        a.pan_x = 0;
        a.pan_y = 0;
        a.strip_scroll = 0;
        a.strip_follow = true;
        a.info_for = 0;
        if (a.dir.len > 0) gpa.free(a.dir);
        a.dir = "";
        a.mtimes_loaded = false;
        a.open(path);
        // Keep Folder View tree in sync if a folder was dropped or opened via portal;
        // if a specific image file was opened, close Folder View so it is shown.
        if (a.view) |*old_v| {
            if (info.type != c.SDL_PATHTYPE_DIRECTORY and a.items.items.len > 0) {
                a.viewClose();
            } else {
                old_v.deinit();
                a.view_gen +%= 1;
                c.SDL_LockMutex(a.sh.mutex);
                a.sh.clearCounts();
                c.SDL_UnlockMutex(a.sh.mutex);
                a.view = FolderView.init(a.sh, a.view_gen, a.dir);
                if (a.view) |*nv| {
                    nv.grid_sel = a.cur;
                    nv.grid_scroll = 0;
                }
            }
        }
        a.plan();
        a.title();
        a.dirty = true;
        if (a.items.items.len == 0) a.say("No images in {s}", .{tilde(if (a.dir.len > 0) a.dir else path)});
    }

    /// `o` / `Shift-o`: the desktop's file or folder dialog, on a thread,
    /// opened on the folder shown.
    fn openDialog(a: *App, kind: portal.OpenKind) void {
        if (a.open_pending) {
            a.say("The open dialog is already open", .{});
            return;
        }
        const job = gpa.create(OpenJob) catch return;
        job.* = .{ .sh = a.sh, .kind = kind, .start = if (a.dir.len > 0) gpa.dupe(u8, a.dir) catch null else null, .parent = a.portalParent() };
        const t = c.SDL_CreateThreadRuntime(openWorker, "open", job, null, null) orelse {
            job.deinit();
            return;
        };
        c.SDL_DetachThread(t);
        a.open_pending = true;
        if (timing_on) eprint("        open: asking the portal (parent window {s})\n", .{job.parent orelse "none"});
    }

    const thumb_scales = [_]f32{ 0.75, 1, 1.5, 2 };

    /// `s`: the next sort order, the current image kept.
    fn cycleSort(a: *App) void {
        a.sort = switch (a.sort) {
            .name => .newest,
            .newest => .oldest,
            .oldest => .name,
        };
        a.resort();
        a.say("Sorted {s}", .{a.sort.label()});
        a.saveState();
    }

    fn resort(a: *App) void {
        if (a.sort != .name) a.ensureMtimes();
        const cur_id: u32 = if (a.items.items.len > 0) a.items.items[a.cur].id else 0;
        std.sort.heap(Item, a.items.items, a.sort, itemLess);
        if (a.indexOf(cur_id)) |i| a.cur = i;
        if (a.view) |*v| {
            v.grid_sel = a.cur;
            v.grid_scroll = 0;
            v.follow = true;
        }
        a.strip_follow = true;
        a.plan();
        a.dirty = true;
    }

    /// `.` or Ctrl-h: hidden files and folders shown or not. The folder is
    /// listed again, standing on the same image; the tree is rebuilt.
    fn toggleHidden(a: *App) void {
        show_hidden = !show_hidden;
        a.saveState();
        const was = if (a.items.items.len > 0) gpa.dupe(u8, a.items.items[a.cur].name) catch null else null;
        defer if (was) |w| gpa.free(w);
        const had_view = a.view != null;
        if (had_view) a.viewClose();
        if (a.dir.len > 0) {
            const d = gpa.dupe(u8, a.dir) catch return;
            defer gpa.free(d);
            a.reopen(d);
            if (was) |w| {
                for (a.items.items, 0..) |it, i| {
                    if (std.mem.eql(u8, it.name, w)) a.go(@intCast(i));
                }
            }
        }
        if (had_view) a.viewOpen();
        if (show_hidden) a.say("Hidden files and folders shown", .{}) else a.say("Hidden files and folders left out", .{});
    }

    /// `+` and `-` in the folder view: bigger and smaller thumbnails.
    fn scaleThumbs(a: *App, up: bool) void {
        var i: usize = 0;
        for (thumb_scales, 0..) |x, k| {
            if (x == a.thumb_scale) i = k;
        }
        if (up and i + 1 < thumb_scales.len) i += 1;
        if (!up and i > 0) i -= 1;
        a.thumb_scale = thumb_scales[i];
        if (a.syncThumbSize()) a.remakeThumbs();
        a.dirty = true;
        a.saveState();
    }

    /// What is remembered between runs, in $XDG_STATE_HOME/butterview/state:
    /// the sort order and the thumbnail size. Lines of key = value.
    fn statePath() ?[:0]u8 {
        const base = blk: {
            if (c.SDL_getenv("XDG_STATE_HOME")) |x| {
                const xs = std.mem.span(x);
                if (xs.len > 0 and xs[0] == '/') break :blk std.fmt.allocPrint(gpa, "{s}", .{xs}) catch return null;
            }
            const home = if (c.SDL_getenv("HOME")) |h| std.mem.span(h) else return null;
            break :blk std.fmt.allocPrint(gpa, "{s}/.local/state", .{home}) catch return null;
        };
        defer gpa.free(base);
        return std.fmt.allocPrintSentinel(gpa, "{s}/butterview/state", .{base}, 0) catch null;
    }

    fn loadState(a: *App) void {
        const path = statePath() orelse return;
        defer gpa.free(path);
        var size: usize = 0;
        const raw = c.SDL_LoadFile(path.ptr, &size) orelse return;
        defer c.SDL_free(raw);
        var lines = std.mem.splitScalar(u8, @as([*]const u8, @ptrCast(raw))[0..size], '\n');
        while (lines.next()) |line| {
            const eq = std.mem.findScalar(u8, line, '=') orelse continue;
            const k = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
            if (std.mem.eql(u8, k, "sort")) {
                if (std.meta.stringToEnum(SortMode, val)) |m| a.sort = m;
            } else if (std.mem.eql(u8, k, "hidden")) {
                show_hidden = std.mem.eql(u8, val, "yes");
            } else if (std.mem.eql(u8, k, "strip")) {
                a.strip = std.mem.eql(u8, val, "yes");
            } else if (std.mem.eql(u8, k, "thumbs")) {
                const v = std.fmt.parseFloat(f32, val) catch continue;
                for (thumb_scales) |x| {
                    if (x == v) a.thumb_scale = v;
                }
            }
        }
    }

    fn saveState(a: *App) void {
        const path = statePath() orelse return;
        defer gpa.free(path);
        const dir = std.fs.path.dirname(path) orelse return;
        const dz = gpa.dupeSentinel(u8, dir, 0) catch return;
        defer gpa.free(dz);
        _ = c.SDL_CreateDirectory(dz.ptr);
        var buf: [160]u8 = undefined;
        const strip_val = if (a.fullscreen) a.strip_before else a.strip;
        const text = std.fmt.bufPrint(&buf, "sort = {s}\nthumbs = {d}\nhidden = {s}\nstrip = {s}\n", .{
            a.sort.key(),
            a.thumb_scale,
            @as([]const u8, if (show_hidden) "yes" else "no"),
            @as([]const u8, if (strip_val) "yes" else "no"),
        }) catch return;
        _ = c.SDL_SaveFile(path.ptr, text.ptr, text.len);
    }

    /// Past the last image (or before the first): the next sibling folder
    /// with images, from its first image (or its last).
    fn stepFolder(a: *App, forward: bool) void {
        if (a.dir.len == 0 or std.mem.eql(u8, a.dir, "/")) return;
        const parent = std.fs.path.dirname(a.dir) orelse return;
        const me = std.fs.path.basename(a.dir);
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |x| gpa.free(x);
            names.deinit(gpa);
        }
        const pz = gpa.dupeSentinel(u8, if (std.mem.eql(u8, parent, "/")) "/." else parent, 0) catch return;
        defer gpa.free(pz);
        var scan: FolderView.Scan = .{ .dir = parent, .names = &names };
        _ = c.SDL_EnumerateDirectory(pz.ptr, FolderView.scanCb, &scan);
        std.sort.heap([]u8, names.items, {}, FolderView.nameLess);
        var at: ?usize = null;
        for (names.items, 0..) |nm, i| {
            if (std.mem.eql(u8, nm, me)) at = i;
        }
        var i: isize = if (at) |x| @intCast(x) else if (forward) -1 else @intCast(names.items.len);
        while (true) {
            i += if (forward) 1 else -1;
            if (i < 0 or i >= @as(isize, @intCast(names.items.len))) {
                if (forward) a.say("No folder with images after this one", .{}) else a.say("No folder with images before this one", .{});
                return;
            }
            const nm = names.items[@intCast(i)];
            const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ if (std.mem.eql(u8, parent, "/")) "" else parent, nm }) catch return;
            defer gpa.free(full);
            // every entry: a folder skipped here is never seen
            if (FolderView.countImages(full, std.math.maxInt(usize)) == 0) continue;
            a.reopen(full);
            if (!forward and a.items.items.len > 1) a.go(@intCast(a.items.items.len - 1));
            a.say("Now in {s}", .{nm});
            return;
        }
    }

    /// Backspace: the folder view, on the folder shown; again closes it.
    fn viewOpen(a: *App) void {
        if (a.view != null) {
            a.viewClose();
            return;
        }
        if (a.dir.len == 0) {
            const home = if (c.SDL_getenv("HOME")) |h| std.mem.span(h) else "";
            if (home.len > 1 and home[0] == '/') a.open(home);
            if (a.dir.len == 0) return;
        }
        a.closeMenu();
        a.view_gen +%= 1;
        a.view = FolderView.init(a.sh, a.view_gen, a.dir) orelse return;
        a.view.?.grid_sel = a.cur;
        a.view_wheel_acc = 0;
        a.hinted = true;
        a.dirty = true;
        a.plan();
    }

    fn viewClose(a: *App) void {
        if (a.view) |*v| v.deinit();
        a.view = null;
        a.view_gen +%= 1;
        c.SDL_LockMutex(a.sh.mutex);
        a.sh.clearCounts();
        c.SDL_UnlockMutex(a.sh.mutex);
        a.thumb_center = null;
        a.view_wheel_acc = 0;
        a.dirty = true;
        a.plan();
    }

    /// Show the tree's folder `i` in the grid (and the viewer).
    fn viewShow(a: *App, i: usize) void {
        const v = &(a.view orelse return);
        if (i >= v.nodes.items.len) return;
        if (std.mem.eql(u8, v.nodes.items[i].path, a.dir)) return;
        const path = gpa.dupe(u8, v.nodes.items[i].path) catch return;
        defer gpa.free(path);
        // Temporarily detach view so reopen() keeps the user's expanded tree intact.
        const saved_view = a.view;
        a.view = null;
        a.reopen(path);
        a.view = saved_view;
        if (a.view) |*nv| {
            nv.grid_sel = 0;
            nv.grid_scroll = 0;
            nv.hover_grid = null;
        }
        a.plan();
    }

    fn viewKey(a: *App, k: c.SDL_Keycode) void {
        const v = &(a.view orelse return);
        const n = a.items.items.len;
        defer a.dirty = true;
        switch (k) {
            c.SDLK_ESCAPE, c.SDLK_BACKSPACE => a.viewClose(),
            c.SDLK_TAB => v.focus = if (v.focus == .tree) .grid else .tree,
            c.SDLK_S => a.cycleSort(),
            c.SDLK_PERIOD => a.toggleHidden(),
            c.SDLK_EQUALS, c.SDLK_PLUS, c.SDLK_KP_PLUS => a.scaleThumbs(true),
            c.SDLK_MINUS, c.SDLK_KP_MINUS => a.scaleThumbs(false),
            else => {},
        }
        if (a.view == null) return;
        if (v.focus == .tree) {
            switch (k) {
                c.SDLK_DOWN, c.SDLK_J => v.select(v.sel + 1),
                c.SDLK_UP, c.SDLK_K => v.select(v.sel -| 1),
                c.SDLK_PAGEDOWN => v.select(v.sel + 10),
                c.SDLK_PAGEUP => v.select(v.sel -| 10),
                c.SDLK_HOME => v.select(0),
                c.SDLK_END => v.select(v.nodes.items.len -| 1),
                // Right opens the folder's branch, or steps into it; Left
                // closes it, or steps out to the parent
                c.SDLK_RIGHT, c.SDLK_L => {
                    if (v.nodes.items[v.sel].expanded) {
                        if (v.sel + 1 < v.nodes.items.len and v.nodes.items[v.sel + 1].depth > v.nodes.items[v.sel].depth) v.sel += 1;
                    } else v.expand(v.sel);
                },
                c.SDLK_LEFT, c.SDLK_H => {
                    if (v.nodes.items[v.sel].expanded) v.collapse(v.sel) else if (v.parentOf(v.sel)) |p| v.sel = p;
                },
                c.SDLK_RETURN, c.SDLK_KP_ENTER, c.SDLK_SPACE => a.viewShow(v.sel),
                else => {},
            }
        } else {
            switch (k) {
                c.SDLK_RIGHT, c.SDLK_L => v.grid_sel = @min(n -| 1, v.grid_sel + 1),
                c.SDLK_LEFT, c.SDLK_H => v.grid_sel -|= 1,
                c.SDLK_DOWN, c.SDLK_J => v.grid_sel = @min(n -| 1, v.grid_sel + v.cols),
                c.SDLK_UP, c.SDLK_K => v.grid_sel -|= v.cols,
                c.SDLK_HOME => v.grid_sel = 0,
                c.SDLK_END => v.grid_sel = n -| 1,
                c.SDLK_PAGEDOWN => v.grid_sel = @min(n -| 1, v.grid_sel + v.cols * v.grid_rows),
                c.SDLK_PAGEUP => v.grid_sel -|= v.cols * v.grid_rows,
                c.SDLK_RETURN, c.SDLK_KP_ENTER => {
                    if (n > 0) {
                        a.go(@intCast(v.grid_sel));
                        a.viewClose();
                    }
                },
                c.SDLK_DELETE => {
                    if (n > 0) {
                        a.cur = @min(v.grid_sel, n - 1);
                        a.askTrash();
                    }
                },
                else => {},
            }
        }
        if (a.view != null) {
            v.follow = true;
            a.viewFollow();
        }
    }

    /// Keep the selections in sight, and ask for the thumbnails in sight.
    fn viewFollow(a: *App) void {
        const v = &(a.view orelse return);
        if (v.follow) {
            if (v.sel < v.tree_scroll) v.tree_scroll = v.sel;
            if (v.sel >= v.tree_scroll + v.tree_rows) v.tree_scroll = v.sel + 1 - v.tree_rows;
            const row = v.grid_sel / @max(1, v.cols);
            if (row < v.grid_scroll) v.grid_scroll = row;
            if (row >= v.grid_scroll + v.grid_rows) v.grid_scroll = row + 1 - v.grid_rows;
        }
        // never past the end: a branch closed, a picture trashed
        v.tree_scroll = @min(v.tree_scroll, v.nodes.items.len -| v.tree_rows);
        v.grid_scroll = @min(v.grid_scroll, a.gridRows() -| v.grid_rows);
        const center = (v.grid_scroll + v.grid_rows / 2) * v.cols;
        if (a.thumb_center != center) {
            a.thumb_center = center;
            a.plan();
        }
    }

    /// Rows the folder view's grid needs for every image.
    fn gridRows(a: *const App) usize {
        const cols = @max(1, if (a.view) |v| v.cols else 1);
        return (a.items.items.len + cols - 1) / cols;
    }

    fn viewWheel(a: *App, mx: f32, dy: f32) void {
        const v = &(a.view orelse return);
        // Accumulate fractional wheel deltas so high-res trackpads scroll smoothly
        // while notched mice (dy = ±1) still jump 3 rows per notch.
        a.view_wheel_acc += -dy * 3.0;
        const by: isize = @intFromFloat(@trunc(a.view_wheel_acc));
        if (by == 0) return;
        a.view_wheel_acc -= @floatFromInt(by);
        v.follow = false;
        if (mx < v.pane_w) {
            const n: isize = @intCast(v.nodes.items.len);
            v.tree_scroll = @intCast(@max(0, @min(n - @as(isize, @intCast(v.tree_rows)), @as(isize, @intCast(v.tree_scroll)) + by)));
        } else {
            const last: isize = @intCast(a.gridRows() -| v.grid_rows);
            v.grid_scroll = @intCast(@max(0, @min(last, @as(isize, @intCast(v.grid_scroll)) + by)));
            const center = (v.grid_scroll + v.grid_rows / 2) * v.cols;
            if (a.thumb_center != center) {
                a.thumb_center = center;
                a.plan();
            }
        }
        a.dirty = true;
    }

    fn viewClick(a: *App, mx: f32, my: f32) void {
        const v = &(a.view orelse return);
        if (v.rowAt(mx, my, a.ui)) |hit| {
            v.focus = .tree;
            v.sel = hit.i;
            if (hit.arrow) v.toggle(hit.i) else a.viewShow(hit.i);
        } else if (v.cellAt(mx, my, a.items.items.len)) |i| {
            a.go(@intCast(i));
            a.viewClose();
        }
        a.dirty = true;
    }

    fn drawView(a: *App) void {
        const v = &(a.view orelse return);
        const ui = a.ui;
        const pad = @round(10 * ui);
        const h = a.h - a.statusH();
        v.row_h = @round(24 * ui);
        v.pane_w = @round(@min(a.w * 0.35, 280 * ui));
        v.tree_y = pad;
        v.tree_rows = @intFromFloat(@max(1, @floor((h - pad * 2) / v.row_h)));
        v.cell_w = @round(164 * ui * a.thumb_scale);
        v.cell_h = @round(108 * ui * a.thumb_scale);
        // the header over the grid: where we are, how many, in what order
        const head_h = v.row_h;
        v.grid = .{ .x = v.pane_w + pad, .y = pad + head_h, .w = a.w - v.pane_w - pad * 2, .h = h - pad * 2 - head_h };
        v.cols = @intFromFloat(@max(1, @floor(v.grid.w / v.cell_w)));
        v.grid_rows = @intFromFloat(@max(1, @floor(v.grid.h / v.cell_h)));
        a.viewFollow();
        const inner = @round(6 * ui);

        a.setColor(a.pal.surface, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 0, .y = 0, .w = a.w, .h = h });
        a.setColor(a.pal.background, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = v.pane_w, .y = 0, .w = a.w - v.pane_w, .h = h });
        a.setColor(a.pal.border, 255);
        _ = c.SDL_RenderFillRect(a.ren, &.{ .x = v.pane_w - 1, .y = 0, .w = 1, .h = h });

        // the tree
        var buf: [64]u8 = undefined;
        var i = v.tree_scroll;
        var y = v.tree_y;
        while (i < v.nodes.items.len and i < v.tree_scroll + v.tree_rows) : (i += 1) {
            const n = &v.nodes.items[i];
            const indent = @as(f32, @floatFromInt(n.depth)) * 16 * ui;
            const selected = i == v.sel;
            if (selected) {
                a.setColor(if (v.focus == .tree) a.pal.border else a.pal.background, 255);
                _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 4 * ui, .y = y, .w = v.pane_w - 8 * ui, .h = v.row_h });
            } else if (v.hover_tree != null and v.hover_tree.? == i) {
                a.setColor(a.pal.accent, 25);
                _ = c.SDL_RenderFillRect(a.ren, &.{ .x = 4 * ui, .y = y, .w = v.pane_w - 8 * ui, .h = v.row_h });
            }
            // the arrow: right when closed, down when open, none for a leaf
            if (n.has_sub) {
                const cx = 8 * ui + indent + v.row_h / 2;
                const cy = y + v.row_h / 2;
                const r = @round(4 * ui);
                const col = if (selected) a.pal.text else a.pal.muted;
                const tint: c.SDL_FColor = .{ .r = @as(f32, @floatFromInt(col.r)) / 255, .g = @as(f32, @floatFromInt(col.g)) / 255, .b = @as(f32, @floatFromInt(col.b)) / 255, .a = 1 };
                const verts = if (n.expanded) [3]c.SDL_Vertex{
                    .{ .position = .{ .x = cx - r, .y = cy - r / 2 }, .color = tint, .tex_coord = .{ .x = 0, .y = 0 } },
                    .{ .position = .{ .x = cx + r, .y = cy - r / 2 }, .color = tint, .tex_coord = .{ .x = 0, .y = 0 } },
                    .{ .position = .{ .x = cx, .y = cy + r / 2 + 1 }, .color = tint, .tex_coord = .{ .x = 0, .y = 0 } },
                } else [3]c.SDL_Vertex{
                    .{ .position = .{ .x = cx - r / 2, .y = cy - r }, .color = tint, .tex_coord = .{ .x = 0, .y = 0 } },
                    .{ .position = .{ .x = cx + r / 2 + 1, .y = cy }, .color = tint, .tex_coord = .{ .x = 0, .y = 0 } },
                    .{ .position = .{ .x = cx - r / 2, .y = cy + r }, .color = tint, .tex_coord = .{ .x = 0, .y = 0 } },
                };
                _ = c.SDL_RenderGeometry(a.ren, null, &verts, 3, null, 0);
            }
            const is_here = std.mem.eql(u8, n.path, a.dir);
            if (n.name_tex == null or n.name_accent != is_here) {
                if (n.name_tex) |old| c.SDL_DestroyTexture(old);
                n.name_tex = a.textTexture(n.name, if (is_here) a.pal.accent else a.pal.text);
                n.name_accent = is_here;
            }
            if (n.name_tex) |t| {
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                _ = c.SDL_SetRenderClipRect(a.ren, &.{ .x = 0, .y = @intFromFloat(y), .w = @intFromFloat(v.pane_w - 8 * ui), .h = @intFromFloat(v.row_h) });
                a.drawTexture(t, 8 * ui + indent + v.row_h, y + (v.row_h - th) / 2);
                _ = c.SDL_SetRenderClipRect(a.ren, null);
            }
            if (n.count > 0) {
                if (n.count_tex == null) {
                    const cnt = if (n.count >= FolderView.count_cap) std.fmt.bufPrint(&buf, "{d}+", .{FolderView.count_cap}) catch "" else std.fmt.bufPrint(&buf, "{d}", .{n.count}) catch "";
                    n.count_tex = a.textTexture(cnt, a.pal.muted);
                }
                if (n.count_tex) |t| {
                    var tw: f32 = 0;
                    var th: f32 = 0;
                    _ = c.SDL_GetTextureSize(t, &tw, &th);
                    a.drawTexture(t, v.pane_w - 12 * ui - tw, y + (v.row_h - th) / 2);
                }
            }
            y += v.row_h;
        }
        // thin scrollbar for the folder tree
        if (v.nodes.items.len > v.tree_rows) {
            const track_h = h - pad * 2;
            const total_f: f32 = @floatFromInt(v.nodes.items.len);
            const vis_f: f32 = @floatFromInt(v.tree_rows);
            const bar_w = @max(3, @round(4 * ui));
            const thumb_h = @max(@round(20 * ui), track_h * (vis_f / total_f));
            const max_s = @max(1.0, total_f - vis_f);
            const ratio = @min(1.0, @as(f32, @floatFromInt(v.tree_scroll)) / max_s);
            const thumb_y = pad + ratio * (track_h - thumb_h);
            a.setColor(a.pal.muted, 150);
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = v.pane_w - bar_w - 2, .y = @round(thumb_y), .w = bar_w, .h = @round(thumb_h) });
        }

        // the header
        const n_items = a.items.items.len;
        {
            if (v.head_right_tex == null or v.head_right_n != n_items or v.head_right_sort != a.sort) {
                if (v.head_right_tex) |old| c.SDL_DestroyTexture(old);
                var hb: [96]u8 = undefined;
                const right = if (n_items == 1)
                    std.fmt.bufPrint(&hb, "1 image, {s}", .{a.sort.label()}) catch ""
                else
                    std.fmt.bufPrint(&hb, "{d} images, {s}", .{ n_items, a.sort.label() }) catch "";
                v.head_right_tex = a.textTexture(right, a.pal.muted);
                v.head_right_n = n_items;
                v.head_right_sort = a.sort;
            }
            var rw: f32 = 0;
            if (v.head_right_tex) |t| {
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &rw, &th);
                a.drawTexture(t, v.grid.x + v.grid.w - rw, pad + (head_h - th) / 2);
            }
            const max_dir_w = @max(0, v.grid.w - rw - 24 * ui);
            if (v.head_dir_tex == null or v.head_dir_w != max_dir_w or !std.mem.eql(u8, v.head_dir_buf.items, a.dir)) {
                if (v.head_dir_tex) |old| c.SDL_DestroyTexture(old);
                // the path, its front cut behind an ellipsis when too long
                var head = tilde(a.dir);
                var cut = false;
                if (a.font) |f| {
                    var tw: c_int = 0;
                    var th: c_int = 0;
                    while (head.len > 1) {
                        _ = c.TTF_GetStringSize(f, head.ptr, head.len, &tw, &th);
                        if (@as(f32, @floatFromInt(tw)) + (if (cut) 12 * ui else 0) <= max_dir_w) break;
                        const slash = std.mem.findScalar(u8, head[1..], '/') orelse break;
                        head = head[slash + 1 ..];
                        cut = true;
                    }
                }
                var pb: [std.fs.max_path_bytes + 8]u8 = undefined;
                const heading = if (cut) std.fmt.bufPrint(&pb, "\u{2026}{s}", .{head}) catch head else head;
                v.head_dir_tex = a.textTexture(heading, a.pal.text);
                v.head_dir_w = max_dir_w;
                v.head_dir_buf.clearRetainingCapacity();
                v.head_dir_buf.appendSlice(gpa, a.dir) catch {};
            }
            if (v.head_dir_tex) |t| {
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                a.drawTexture(t, v.grid.x + inner, pad + (head_h - th) / 2);
            }
        }

        // the grid
        if (n_items == 0) {
            if (v.empty_grid_tex == null) v.empty_grid_tex = a.textTexture("No images in this folder", a.pal.muted);
            if (v.empty_grid_tex) |t| {
                var tw: f32 = 0;
                var th: f32 = 0;
                _ = c.SDL_GetTextureSize(t, &tw, &th);
                a.drawTexture(t, v.grid.x + (v.grid.w - tw) / 2, v.grid.y + v.grid.h / 2 - th);
            }
        }
        var idx = v.grid_scroll * v.cols;
        while (idx < n_items and idx < (v.grid_scroll + v.grid_rows) * v.cols) : (idx += 1) {
            const k = idx - v.grid_scroll * v.cols;
            const cx = v.grid.x + @as(f32, @floatFromInt(k % v.cols)) * v.cell_w;
            const cy = v.grid.y + @as(f32, @floatFromInt(k / v.cols)) * v.cell_h;
            const cell: c.SDL_FRect = .{ .x = cx + inner, .y = cy + inner, .w = v.cell_w - inner * 2, .h = v.cell_h - inner * 2 };
            const it = &a.items.items[idx];
            a.setColor(a.pal.surface, 255);
            _ = c.SDL_RenderFillRect(a.ren, &cell);
            if (it.thumb) |t| {
                const f = @min(cell.w / it.thumb_w, cell.h / it.thumb_h);
                const tw = @round(it.thumb_w * f);
                const th = @round(it.thumb_h * f);
                _ = c.SDL_RenderTexture(a.ren, t, null, &.{ .x = @round(cell.x + (cell.w - tw) / 2), .y = @round(cell.y + (cell.h - th) / 2), .w = tw, .h = th });
            } else if (it.thumb_state == .failed) {
                a.drawFailedMark(cell);
            }
            if (idx == v.grid_sel) {
                a.setColor(if (v.focus == .grid) a.pal.accent else a.pal.border, 255);
                _ = c.SDL_RenderRect(a.ren, &.{ .x = cell.x - 1, .y = cell.y - 1, .w = cell.w + 2, .h = cell.h + 2 });
                _ = c.SDL_RenderRect(a.ren, &.{ .x = cell.x - 2, .y = cell.y - 2, .w = cell.w + 4, .h = cell.h + 4 });
            } else if (v.hover_grid != null and v.hover_grid.? == idx) {
                a.setColor(a.pal.accent, 110);
                _ = c.SDL_RenderRect(a.ren, &.{ .x = cell.x - 1, .y = cell.y - 1, .w = cell.w + 2, .h = cell.h + 2 });
            }
        }
        // thin scrollbar for the thumbnail grid
        const total_grid_rows = (n_items + v.cols - 1) / @max(1, v.cols);
        if (total_grid_rows > v.grid_rows) {
            const total_f: f32 = @floatFromInt(total_grid_rows);
            const vis_f: f32 = @floatFromInt(v.grid_rows);
            const bar_w = @max(3, @round(4 * ui));
            const thumb_h = @max(@round(20 * ui), v.grid.h * (vis_f / total_f));
            const max_s = @max(1.0, total_f - vis_f);
            const ratio = @min(1.0, @as(f32, @floatFromInt(v.grid_scroll)) / max_s);
            const thumb_y = v.grid.y + ratio * (v.grid.h - thumb_h);
            a.setColor(a.pal.muted, 150);
            _ = c.SDL_RenderFillRect(a.ren, &.{ .x = a.w - bar_w - 2, .y = @round(thumb_y), .w = bar_w, .h = @round(thumb_h) });
        }
    }

    // ---------- palette ----------

    /// Paint with `pal` if it differs from what is up: every text texture
    /// is dropped so it is re-rendered in the new colors.
    fn applyPalette(a: *App, pal: Palette) void {
        if (a.pal.eql(pal)) return;
        a.pal = pal;
        a.dropUiTextures();
        a.dirty = true;
    }

    fn setPaletteFile(a: *App, path: []const u8) void {
        if (a.pal_path) |old| gpa.free(old);
        a.pal_path = gpa.dupe(u8, path) catch null;
        var info: c.SDL_PathInfo = undefined;
        const z = gpa.dupeSentinel(u8, path, 0) catch return;
        defer gpa.free(z);
        a.pal_mtime = if (c.SDL_GetPathInfo(z.ptr, &info)) info.modify_time else 0;
    }

    /// Where the colors come from, the first that actually yields some:
    /// the viewer's own file, the GTK4 css every libadwaita app follows,
    /// the GTK3 theme the desktop names, else the desktop's own answer
    /// over the portal (dark or light, and the accent), which arrives on a
    /// thread. Called at start and whenever the window gains focus: a file
    /// already read is parsed again only when it changed.
    fn findPalette(a: *App) void {
        const cfg = configDir();
        const home = if (c.SDL_getenv("HOME")) |h| std.mem.span(h) else "";

        // 1. the viewer's own file
        const own = std.fmt.allocPrintSentinel(gpa, "{s}/butterview/colors.conf", .{cfg}, 0) catch return;
        defer gpa.free(own);
        if (!a.unchanged(own)) {
            var pal: Palette = .{};
            if (loadPaletteFile(own, &pal, &.{
                .{ "background", "background" }, .{ "surface", "surface" }, .{ "text", "text" },
                .{ "muted", "muted" },           .{ "accent", "accent" },   .{ "border", "border" },
            })) {
                a.pal_source = .own;
                a.setPaletteFile(own);
                a.applyPalette(pal);
                mark("palette: own colors.conf");
                return;
            }
        } else return;

        // 2. the GTK4 theme, 3. the GTK3 theme
        const gtk4 = std.fmt.allocPrint(gpa, "{s}/gtk-4.0/gtk.css", .{cfg}) catch return;
        defer gpa.free(gtk4);
        if (a.tryCss(gtk4)) return;
        const data_home = blk: {
            if (c.SDL_getenv("XDG_DATA_HOME")) |x| {
                const xs = std.mem.span(x);
                if (xs.len > 0 and xs[0] == '/') break :blk gpa.dupe(u8, xs) catch "";
            }
            break :blk std.fmt.allocPrint(gpa, "{s}/.local/share", .{home}) catch "";
        };
        defer gpa.free(data_home);
        const desktop = if (c.SDL_getenv("XDG_CURRENT_DESKTOP")) |d| std.mem.span(d) else "";
        // the desktops that keep the theme in gsettings (about 3 ms);
        // asked only this far, so a colors.conf or GTK4 theme costs nothing
        const gsettings: ?[]u8 = if (theme.gsettingsSchema(desktop)) |schema| gsettingsTheme(schema) else null;
        defer if (gsettings) |g| gpa.free(g);
        const desktop_theme = if (gsettings) |g| theme.parseGsettingsString(g) else "";
        if (theme.gtk3ThemePath(gpa, cfg, home, data_home, desktop, desktop_theme)) |p| {
            defer gpa.free(p);
            if (a.tryCss(p)) return;
        }

        // 4. the desktop, asked
        if (a.pal_path) |old| gpa.free(old);
        a.pal_path = null;
        a.pal_source = .portal;
        if (a.appearance_pending) return;
        a.appearance_pending = true;
        const t = c.SDL_CreateThreadRuntime(appearanceWorker, "appearance", a.sh, null, null) orelse {
            a.appearance_pending = false;
            return;
        };
        c.SDL_DetachThread(t);
    }

    /// True when `path` is the file the colors already came from and it
    /// has not changed since: nothing to do.
    fn unchanged(a: *App, path: [:0]const u8) bool {
        const cur = a.pal_path orelse return false;
        if (!std.mem.eql(u8, cur, path)) return false;
        var info: c.SDL_PathInfo = undefined;
        if (!c.SDL_GetPathInfo(path.ptr, &info)) return false;
        return info.modify_time == a.pal_mtime;
    }

    /// A gtk.css: taken when it (or what it imports) defines the colors.
    fn tryCss(a: *App, path: []const u8) bool {
        const z = gpa.dupeSentinel(u8, path, 0) catch return false;
        defer gpa.free(z);
        if (a.unchanged(z)) return true;
        const roles = theme.fromCssFile(gpa, path);
        const bg = roles.background orelse return false;
        var pal: Palette = .{};
        pal.background = .{ .r = bg.r, .g = bg.g, .b = bg.b };
        if (roles.surface) |x| pal.surface = .{ .r = x.r, .g = x.g, .b = x.b };
        if (roles.text) |x| pal.text = .{ .r = x.r, .g = x.g, .b = x.b };
        if (roles.muted) |x| pal.muted = .{ .r = x.r, .g = x.g, .b = x.b };
        if (roles.accent) |x| pal.accent = .{ .r = x.r, .g = x.g, .b = x.b };
        if (roles.border) |x| pal.border = .{ .r = x.r, .g = x.g, .b = x.b };
        a.pal_source = .gtk;
        a.setPaletteFile(path);
        a.applyPalette(pal);
        mark("palette: gtk css");
        return true;
    }

    // ---------- input ----------

    fn key(a: *App, k: c.SDL_Keycode, mods: c.SDL_Keymod) bool {
        const n: isize = @intCast(a.items.items.len);
        const cur: isize = @intCast(a.cur);
        const v = a.viewRect();
        const mid_x = v.x + v.w / 2;
        const mid_y = v.y + v.h / 2;
        const ctrl = (mods & c.SDL_KMOD_CTRL) != 0;
        const shift = (mods & c.SDL_KMOD_SHIFT) != 0;
        const is_mod = k == c.SDLK_LSHIFT or k == c.SDLK_RSHIFT or k == c.SDLK_LCTRL or k == c.SDLK_RCTRL or k == c.SDLK_LALT or k == c.SDLK_RALT;
        if (a.confirm_trash) {
            if (is_mod) return true;
            a.answerTrash(k == c.SDLK_Y or k == c.SDLK_RETURN or k == c.SDLK_KP_ENTER);
            return true;
        }
        if (k == c.SDLK_QUESTION or k == c.SDLK_F1 or (k == c.SDLK_SLASH and shift)) {
            a.toggleHelp();
            return true;
        }
        // the key list goes away on any key
        if (a.help) {
            if (!is_mod) a.toggleHelp();
            return true;
        }
        // the folder view takes every key but q, which quits from there too
        if (a.view != null and k != c.SDLK_Q) {
            if (k == c.SDLK_H and ctrl)
                a.toggleHidden()
            else if (k == c.SDLK_O)
                a.openDialog(if (shift) .folder else .file)
            else if (!is_mod)
                a.viewKey(k);
            return true;
        }
        switch (k) {
            c.SDLK_Q => return false,
            // Esc backs out of whatever is open before it closes the window
            c.SDLK_ESCAPE => {
                if (a.menu != null) {
                    a.closeMenu();
                } else if (a.crop) {
                    a.cancelCrop();
                } else if (a.fullscreen) {
                    a.act(.fullscreen);
                } else return false;
            },
            c.SDLK_RETURN, c.SDLK_KP_ENTER => {
                if (a.crop and a.sel != null) a.saveCopy() else if (!a.crop) a.viewOpen();
            },
            // past either end, the next folder along
            c.SDLK_RIGHT, c.SDLK_SPACE, c.SDLK_L, c.SDLK_J => if (cur + 1 < n) a.go(cur + 1) else a.stepFolder(true),
            c.SDLK_H => {
                if (ctrl) a.toggleHidden() else if (cur > 0) a.go(cur - 1) else a.stepFolder(false);
            },
            c.SDLK_LEFT, c.SDLK_K => if (cur > 0) a.go(cur - 1) else a.stepFolder(false),
            c.SDLK_PERIOD => a.toggleHidden(),
            c.SDLK_BACKSPACE => a.viewOpen(),
            c.SDLK_O => a.openDialog(if (shift) .folder else .file),
            c.SDLK_HOME => a.go(0),
            c.SDLK_END => a.go(n - 1),
            c.SDLK_PAGEDOWN => a.go(cur + 10),
            c.SDLK_PAGEUP => a.go(cur - 10),
            c.SDLK_F, c.SDLK_F11 => a.act(.fullscreen),
            c.SDLK_0, c.SDLK_KP_0 => a.act(.fit),
            c.SDLK_1 => a.act(.actual),
            c.SDLK_EQUALS, c.SDLK_PLUS, c.SDLK_KP_PLUS => a.zoomAt(1.25, mid_x, mid_y),
            c.SDLK_MINUS, c.SDLK_KP_MINUS => a.zoomAt(0.8, mid_x, mid_y),
            c.SDLK_T => a.act(.thumbs),
            c.SDLK_I => a.act(.info),
            c.SDLK_R => a.act(if (shift) .rotate_ccw else .rotate_cw),
            c.SDLK_M => a.act(if (shift) .flip_v else .flip_h),
            c.SDLK_X => a.act(.crop),
            c.SDLK_A => if (a.crop) a.cycleCropRatio(shift),
            c.SDLK_S => {
                if (ctrl) a.act(.save) else a.cycleSort();
            },
            c.SDLK_DELETE => a.askTrash(),
            c.SDLK_C => {
                if (ctrl) a.copy();
            },
            c.SDLK_Y => a.copy(),
            c.SDLK_W => a.wallpaper(),
            c.SDLK_P => {
                if (a.currentFull()) |f| {
                    if (f.animated()) {
                        f.paused = !f.paused;
                        if (!f.paused) f.next_at = c.SDL_GetTicks();
                        a.dirty = true;
                    }
                }
            },
            c.SDLK_RIGHTBRACKET => {
                if (a.currentFull()) |f| {
                    if (f.animated()) {
                        f.paused = true;
                        if (f.advanceForce(c.SDL_GetTicks())) a.dirty = true;
                    }
                }
            },
            else => {},
        }
        return true;
    }

    fn stripClick(a: *App, mx: f32) void {
        const sh = a.stripH();
        const pad = @round(6 * a.ui);
        const cell_w = @round((sh - pad * 2) * 1.5);
        const pitch = cell_w + pad;
        const i = @floor((mx + a.strip_scroll - pad / 2) / pitch);
        if (i >= 0) a.go(@intFromFloat(i));
    }
};

var found_font: ?[:0]const u8 = null;

/// The desktop's color scheme and accent, asked over the portal on a
/// thread: the call is quick when a portal runs, and must not hold the
/// first frame when one has to be started or is not there at all.
var found_appearance: ?portal.Appearance = null;
fn appearanceWorker(data: ?*anyopaque) callconv(.c) c_int {
    const sh: *Shared = @ptrCast(@alignCast(data.?));
    const ap = portal.appearance(3000);
    c.SDL_LockMutex(sh.mutex);
    found_appearance = ap;
    c.SDL_UnlockMutex(sh.mutex);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.type = sh.wake_event;
    _ = c.SDL_PushEvent(&ev);
    return 0;
}

/// Result of the background wallpaper command, delivered on the main thread.
var wallpaper_msg: ?[]u8 = null;

const WallpaperJob = struct {
    sh: *Shared,
    script: [:0]u8,
    path: [:0]u8,
    name: []u8,
    fn deinit(j: *WallpaperJob) void {
        gpa.free(j.script);
        gpa.free(j.path);
        gpa.free(j.name);
        gpa.destroy(j);
    }
};

fn wallpaperWorker(data: ?*anyopaque) callconv(.c) c_int {
    const job: *WallpaperJob = @ptrCast(@alignCast(data.?));
    const sh = job.sh;
    defer job.deinit();
    const ok = App.run(&.{ "sh", "-c", job.script.ptr, "sh", job.path.ptr, null });
    const msg = if (ok)
        std.fmt.allocPrint(gpa, "Wallpaper set to {s}", .{job.name}) catch null
    else
        std.fmt.allocPrint(gpa, "The wallpaper command failed: {s}", .{job.script}) catch null;
    c.SDL_LockMutex(sh.mutex);
    if (wallpaper_msg) |old| gpa.free(old);
    wallpaper_msg = msg;
    c.SDL_UnlockMutex(sh.mutex);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.type = sh.wake_event;
    _ = c.SDL_PushEvent(&ev);
    return 0;
}

const SaveResult = struct {
    ok: bool,
    /// The picture the copy was made from.
    src_id: u32,
    lossless: bool,
    dir: []u8,
    name: []u8,
    fn deinit(r: SaveResult) void {
        gpa.free(r.dir);
        gpa.free(r.name);
    }
};

var save_res: ?SaveResult = null;

const SaveJob = struct {
    sh: *Shared,
    src_id: u32,
    src_path: [:0]u8,
    dst_path: [:0]u8,
    dir: []u8,
    name: []u8,
    rot: u2,
    flip_h: bool,
    jpeg: bool,
    cropped: bool,
    sel: c.SDL_FRect,
    fn deinit(j: *SaveJob) void {
        gpa.free(j.src_path);
        gpa.free(j.dst_path);
        gpa.free(j.dir);
        gpa.free(j.name);
        gpa.destroy(j);
    }
};

fn saveWorker(data: ?*anyopaque) callconv(.c) c_int {
    const job: *SaveJob = @ptrCast(@alignCast(data.?));
    const sh = job.sh;
    const src_id = job.src_id;
    const dir = job.dir;
    const name = job.name;
    // Take ownership of dir/name for SaveResult; free paths/struct on exit.
    defer {
        gpa.free(job.src_path);
        gpa.free(job.dst_path);
        gpa.destroy(job);
    }
    const lossless = job.jpeg and !job.cropped and (job.rot != 0 or job.flip_h) and losslessTransformJpeg(job.src_path, job.dst_path, job.rot, job.flip_h);
    var ok = lossless;
    if (!lossless) {
        if (decode(job.src_path, std.math.maxInt(c_int))) |d| {
            var s = orient(d.surface, xformExif(job.rot, job.flip_h));
            if (job.cropped) {
                const r = job.sel;
                const x: c_int = std.math.clamp(@as(c_int, @intFromFloat(@round(r.x))), 0, s.w - 1);
                const y: c_int = std.math.clamp(@as(c_int, @intFromFloat(@round(r.y))), 0, s.h - 1);
                const w: c_int = std.math.clamp(@as(c_int, @intFromFloat(@round(r.w))), 1, s.w - x);
                const h: c_int = std.math.clamp(@as(c_int, @intFromFloat(@round(r.h))), 1, s.h - y);
                if (c.SDL_CreateSurface(w, h, c.SDL_PIXELFORMAT_RGBA32)) |out| {
                    _ = c.SDL_SetSurfaceBlendMode(s, c.SDL_BLENDMODE_NONE);
                    _ = c.SDL_BlitSurface(s, &.{ .x = x, .y = y, .w = w, .h = h }, out, null);
                    c.SDL_DestroySurface(s);
                    s = out;
                }
            }
            defer c.SDL_DestroySurface(s);
            ok = if (job.jpeg) c.IMG_SaveJPG(s, job.dst_path.ptr, 95) else c.IMG_SavePNG(s, job.dst_path.ptr);
        }
    }
    c.SDL_LockMutex(sh.mutex);
    if (save_res) |old| old.deinit();
    save_res = .{ .ok = ok, .src_id = src_id, .lossless = lossless, .dir = dir, .name = name };
    c.SDL_UnlockMutex(sh.mutex);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.type = sh.wake_event;
    _ = c.SDL_PushEvent(&ev);
    return 0;
}

const OpenJob = struct {
    sh: *Shared,
    kind: portal.OpenKind,
    start: ?[]const u8,
    parent: ?[:0]u8,
    fn deinit(j: *OpenJob) void {
        if (j.start) |x| gpa.free(x);
        if (j.parent) |x| gpa.free(x);
        gpa.destroy(j);
    }
};
/// The file or folder dialog's answer.
var chosen: ?portal.Chosen = null;
/// Put the desktop's file or folder dialog up and wait for the choice.
fn openWorker(data: ?*anyopaque) callconv(.c) c_int {
    const job: *OpenJob = @ptrCast(@alignCast(data.?));
    const sh = job.sh;
    defer job.deinit();
    const parent: [*:0]const u8 = if (job.parent) |p| p.ptr else "";
    const r = portal.choose(gpa, job.kind, job.start, parent, 10 * 60 * 1000);
    c.SDL_LockMutex(sh.mutex);
    if (chosen) |old| if (old.path) |x| gpa.free(x);
    chosen = r;
    c.SDL_UnlockMutex(sh.mutex);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.type = sh.wake_event;
    _ = c.SDL_PushEvent(&ev);
    return 0;
}

fn fontWorker(data: ?*anyopaque) callconv(.c) c_int {
    const sh: *Shared = @ptrCast(@alignCast(data.?));
    const f = findFont();
    c.SDL_LockMutex(sh.mutex);
    found_font = f;
    c.SDL_UnlockMutex(sh.mutex);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.type = sh.wake_event;
    _ = c.SDL_PushEvent(&ev);
    return 0;
}

/// `gsettings get <schema> gtk-theme` as printed (`'Colloid-Dark'`), or
/// null when there is no gsettings or nothing came out.
fn gsettingsTheme(schema: [*:0]const u8) ?[]u8 {
    const argv = [_]?[*:0]const u8{ "gsettings", "get", schema, "gtk-theme", null };
    const p = c.SDL_CreateProcess(@ptrCast(&argv), true) orelse return null;
    defer c.SDL_DestroyProcess(p);
    var size: usize = 0;
    var code: c_int = 0;
    const out = c.SDL_ReadProcess(p, &size, &code) orelse return null;
    defer c.SDL_free(out);
    if (size == 0) return null;
    return gpa.dupe(u8, @as([*]const u8, @ptrCast(out))[0..size]) catch null;
}

fn findFont() ?[:0]const u8 {
    const argv = [_]?[*:0]const u8{ "fc-match", "-f", "%{file}", "sans-serif", null };
    const p = c.SDL_CreateProcess(@ptrCast(&argv), true) orelse return null;
    defer c.SDL_DestroyProcess(p);
    var size: usize = 0;
    var code: c_int = 0;
    const out = c.SDL_ReadProcess(p, &size, &code) orelse return null;
    defer c.SDL_free(out);
    if (size == 0) return null;
    const s = std.mem.trim(u8, @as([*]const u8, @ptrCast(out))[0..size], " \r\n");
    return gpa.dupeSentinel(u8, s, 0) catch null;
}

var image_marked: bool = false;
var timing_on: bool = false;
var timing_t0: u64 = 0;
fn mark(what: []const u8) void {
    if (!timing_on) return;
    eprint("{d:>6.1} ms  {s}\n", .{ @as(f64, @floatFromInt(c.SDL_GetTicksNS() - timing_t0)) / 1e6, what });
}

/// A path the user named. The current directory and an unexpanded desktop
/// field code are not one: those open the folder view.
fn explicitPath(arg: []const u8) bool {
    if (arg.len == 0 or std.mem.eql(u8, arg, ".") or std.mem.eql(u8, arg, "./")) return false;
    if (arg.len == 2 and arg[0] == '%') switch (arg[1]) {
        'f', 'F', 'u', 'U' => return false,
        else => {},
    };
    return true;
}

pub fn main(init: std.process.Init.Minimal) void {
    timing_on = c.SDL_getenv("BUTTERVIEW_TIMING") != null;
    timing_t0 = c.SDL_GetTicksNS();
    var cli_paths: std.ArrayList([]const u8) = .empty;
    defer cli_paths.deinit(gpa);
    var shot: ?[]const u8 = null;
    var win_w: c_int = 1280;
    var win_h: c_int = 800;
    var goto: ?usize = null;
    var zoom: ?f32 = null;
    var keys: ?[]const u8 = null;
    var args = init.args.iterate();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--shot")) {
            shot = args.next();
        } else if (std.mem.eql(u8, arg, "--size")) {
            const s = args.next() orelse continue;
            if (std.mem.findScalar(u8, s, 'x')) |x| {
                win_w = std.fmt.parseInt(c_int, s[0..x], 10) catch win_w;
                win_h = std.fmt.parseInt(c_int, s[x + 1 ..], 10) catch win_h;
            }
        } else if (std.mem.eql(u8, arg, "--goto")) {
            goto = std.fmt.parseInt(usize, args.next() orelse "0", 10) catch null;
        } else if (std.mem.eql(u8, arg, "--keys")) {
            keys = args.next();
        } else if (std.mem.eql(u8, arg, "--zoom")) {
            zoom = std.fmt.parseFloat(f32, args.next() orelse "1") catch null;
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            eprint("butterview {s}\n", .{version});
            return;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            eprint(
                \\butterview — a small image viewer
                \\usage: butterview [file-or-folder ...]
                \\       butterview --version
                \\
                \\  With no file, the folder view is open. A file still opens that image.
                \\
                \\  Left/Right, Space             previous / next      Home/End  first / last
                \\  wheel, + and -                zoom                 0  fit    1  actual size
                \\  f or F11                      full screen: the picture alone (Esc leaves it)
                \\  drag                          pan                  double-click  fit <-> 100%
                \\  t                             thumbnail strip on / off (click one to jump)
                \\  i                             image info (size, date, camera settings)
                \\  r / Shift-r                   rotate right / left    m / Shift-m  flip    x  crop
                \\  Ctrl-s                        save a copy            p / ]  pause GIF / next frame
                \\  right-click                   all of this as a menu    ?  or F1  the keys, on screen
                \\  y or Ctrl-c                   copy    Del  move to the trash    q  quit
                \\  w                             set as wallpaper (the  wallpaper = cmd  line in
                \\                                ~/.config/butterview/butterview.conf)
                \\  Backspace or Enter            folder view: the folders as a tree, the thumbnails
                \\  s                             sort by name / newest first / oldest first
                \\  . or Ctrl-h                   hidden files and folders shown / left out
                \\  (past the last image, Right goes on to the next folder with images)
                \\  o / Shift-o                   open an image / a folder with the desktop's dialog
                \\  (a folder or an image dropped on the window is opened too)
                \\
            , .{});
            return;
        } else if (explicitPath(arg)) {
            cli_paths.append(gpa, arg) catch {};
        }
    }

    // A real path is opened (or multiple explicit files). Anything else (no
    // argument, `.`, an unexpanded desktop code, a path that is not there)
    // opens the folder view instead of whatever directory the process was
    // started in.
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    var single_path: ?[]const u8 = null;
    if (cli_paths.items.len == 1) {
        single_path = realPath(cli_paths.items[0], &real_buf);
        if (single_path == null) eprint("butterview: no such file or folder: {s}\n", .{cli_paths.items[0]});
    }

    // Decoding passes through buffers of tens of megabytes. Left alone, the
    // allocator starts keeping buffers that size for reuse, one stock per
    // thread; fixed at 1 MB, anything larger goes straight back to the
    // system when it is freed, and capping arenas keeps sub-1 MB chunks tidy.
    _ = c.mallopt(c.M_MMAP_THRESHOLD, 1 << 20);
    _ = c.mallopt(c.M_TRIM_THRESHOLD, 128 << 10);
    _ = c.mallopt(c.M_ARENA_MAX, 2);

    // The window's app id, so a compositor rule can name it.
    _ = c.SDL_SetAppMetadata("butterview", version, "butterview");
    // Under X11 a title with anything beyond ASCII needs the user's locale.
    _ = c.setlocale(c.LC_ALL, "");
    // Native Wayland where there is a Wayland session. SDL would otherwise
    // go through XWayland on compositors without the newest frame-timing
    // protocols (wlroots 0.19 among them); X11 stays the fallback.
    _ = c.SDL_SetHint(c.SDL_HINT_VIDEO_DRIVER, if (shot != null) "dummy" else "wayland,x11");
    if (!c.SDL_Init(c.SDL_INIT_VIDEO)) {
        eprint("butterview: cannot start video: {s}\n", .{c.SDL_GetError()});
        std.process.exit(1);
    }
    defer c.SDL_Quit();
    mark("video up");
    _ = c.TTF_Init();
    defer c.TTF_Quit();

    var shared: Shared = .{
        .mutex = c.SDL_CreateMutex().?,
        .cond = c.SDL_CreateCondition().?,
        .wake_event = c.SDL_RegisterEvents(1),
    };
    var app: App = .{ .sh = &shared };

    // Decoding starts before there is a window. Making the window and its
    // renderer takes about as long as decoding a photo, so the two run side
    // by side and the image can be in the first frame. The window's final
    // size is not known yet; the screen's is, and a copy that size is never
    // too small for a fitted view.
    var bounds: c.SDL_Rect = undefined;
    if (shot == null and c.SDL_GetDisplayBounds(c.SDL_GetPrimaryDisplay(), &bounds)) {
        app.w = @floatFromInt(bounds.w);
        app.h = @floatFromInt(bounds.h);
    } else {
        app.w = @floatFromInt(win_w);
        app.h = @floatFromInt(win_h);
    }
    // The font is looked up on a thread too (it means running fc-match);
    // the first frame goes out without text rather than wait for it.
    const font_thread = c.SDL_CreateThreadRuntime(fontWorker, "font", &shared, null, null);
    app.findPalette();
    app.loadState();
    if (cli_paths.items.len > 1) app.openMany(cli_paths.items) else if (single_path) |p| app.open(p);
    if (goto) |g| app.cur = @min(g, app.items.items.len -| 1);
    const n_workers: usize = @intCast(std.math.clamp(c.SDL_GetNumLogicalCPUCores() - 1, 1, 3));
    var threads: [3]?*c.SDL_Thread = @splat(null);
    for (threads[0..n_workers]) |*t| t.* = c.SDL_CreateThreadRuntime(worker, "decode", &shared, null, null);
    app.plan();
    // No file: the folder view is the window. A named file stays on that image.
    if (cli_paths.items.len <= 1 and single_path == null) app.viewOpen();
    mark("folder listed, decoding started");

    const window = c.SDL_CreateWindow("butterview", win_w, win_h, c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY) orelse {
        eprint("butterview: cannot open a window: {s}\n", .{c.SDL_GetError()});
        std.process.exit(1);
    };
    const ren = c.SDL_CreateRenderer(window, if (shot != null) "software" else null) orelse {
        eprint("butterview: cannot create a renderer: {s}\n", .{c.SDL_GetError()});
        std.process.exit(1);
    };
    mark("window and renderer");
    if (timing_on) eprint("          renderer: {s}\n", .{c.SDL_GetRendererName(ren)});
    _ = c.SDL_SetRenderVSync(ren, 1);
    _ = c.SDL_SetRenderDrawBlendMode(ren, c.SDL_BLENDMODE_BLEND);
    app.window = window;
    app.ren = ren;

    const max_tex = c.SDL_GetNumberProperty(c.SDL_GetRendererProperties(ren), c.SDL_PROP_RENDERER_MAX_TEXTURE_SIZE_NUMBER, 8192);
    c.SDL_LockMutex(shared.mutex);
    shared.max_texture = @intCast(std.math.clamp(max_tex, 1024, 16384));
    c.SDL_UnlockMutex(shared.mutex);

    app.ui = @max(1, c.SDL_GetWindowDisplayScale(window));
    app.resized();
    app.ui = @max(app.ui, app.density);
    _ = app.syncThumbSize();
    app.window_ready = true;
    app.title();
    // whatever finished decoding while the window was being made, then queue
    // neighbors and thumbnails at the real window size
    app.collect();
    app.plan();

    if (shot) |out| {
        // No screen: wait for the image and the visible thumbnails, draw one
        // frame, save it.
        var waited: u32 = 0;
        while (waited < 8000) : (waited += 10) {
            app.collect();
            if (app.font == null) {
                c.SDL_Delay(5);
                continue;
            }
            c.SDL_LockMutex(shared.mutex);
            const idle = shared.want_full_n == 0 and shared.want_thumb.items.len == 0 and shared.count_req.items.len == 0 and shared.busy_count == 0;
            var busy = false;
            for (shared.busy_full) |b| busy = busy or b != 0;
            c.SDL_UnlockMutex(shared.mutex);
            if (idle and !busy and (app.currentFull() != null or app.items.items.len == 0) and waited > 150) break;
            c.SDL_Delay(10);
        }
        app.collect();
        if (zoom) |z| {
            const v = app.viewRect();
            app.zoomAt(z / app.effectiveZoom(), v.x + v.w / 2, v.y + v.h / 2);
        }
        // --keys i,r,f,t,sel=0.25:0.25:0.5:0.5,save,menu,w,browse,down,enter,drop=PATH : the tools, by name
        if (keys) |ks| {
            var toks = std.mem.splitScalar(u8, ks, ',');
            while (toks.next()) |tok| {
                if (std.mem.eql(u8, tok, "i")) app.act(.info);
                if (std.mem.eql(u8, tok, "r")) app.act(.rotate_cw);
                if (std.mem.eql(u8, tok, "R")) app.act(.rotate_ccw);
                if (std.mem.eql(u8, tok, "m")) app.act(.flip_h);
                if (std.mem.eql(u8, tok, "M")) app.act(.flip_v);
                if (std.mem.eql(u8, tok, "x")) app.act(.crop);
                if (std.mem.eql(u8, tok, "a")) app.cycleCropRatio(false);
                if (std.mem.eql(u8, tok, "A")) app.cycleCropRatio(true);
                if (std.mem.eql(u8, tok, "f")) {
                    // no event loop here to hear the resize
                    app.act(.fullscreen);
                    app.resized();
                }
                if (std.mem.eql(u8, tok, "t")) app.act(.thumbs);
                if (std.mem.eql(u8, tok, "?")) app.toggleHelp();
                if (std.mem.eql(u8, tok, "del")) _ = app.key(c.SDLK_DELETE, 0);
                if (std.mem.eql(u8, tok, "y")) _ = app.key(c.SDLK_Y, 0);
                if (std.mem.eql(u8, tok, "w")) _ = app.key(c.SDLK_W, 0);
                if (std.mem.eql(u8, tok, "n")) _ = app.key(c.SDLK_N, 0);
                // the desktop's open dialog: an image, or a folder
                if (std.mem.eql(u8, tok, "o")) _ = app.key(c.SDLK_O, 0);
                if (std.mem.eql(u8, tok, "O")) _ = app.key(c.SDLK_O, c.SDL_KMOD_SHIFT);
                // the folder view, for frames of it: browse, then the keys
                if (std.mem.eql(u8, tok, "browse")) app.viewOpen();
                if (std.mem.eql(u8, tok, "down")) app.viewKey(c.SDLK_DOWN);
                if (std.mem.eql(u8, tok, "up")) app.viewKey(c.SDLK_UP);
                if (std.mem.eql(u8, tok, "left")) app.viewKey(c.SDLK_LEFT);
                if (std.mem.eql(u8, tok, "right")) app.viewKey(c.SDLK_RIGHT);
                if (std.mem.eql(u8, tok, "enter")) app.viewKey(c.SDLK_RETURN);
                if (std.mem.eql(u8, tok, "tab")) app.viewKey(c.SDLK_TAB);
                if (std.mem.eql(u8, tok, "plus")) app.viewKey(c.SDLK_PLUS);
                if (std.mem.eql(u8, tok, "minus")) app.viewKey(c.SDLK_MINUS);
                if (std.mem.eql(u8, tok, "s")) app.cycleSort();
                if (std.mem.eql(u8, tok, "hidden")) app.toggleHidden();
                if (std.mem.eql(u8, tok, "next")) _ = app.key(c.SDLK_RIGHT, 0);
                if (std.mem.eql(u8, tok, "prev")) _ = app.key(c.SDLK_LEFT, 0);
                // a drop on the window, by path
                if (std.mem.startsWith(u8, tok, "drop=")) app.reopen(tok[5..]);
                if (std.mem.eql(u8, tok, "menu")) {
                    app.openMenu(app.w / 2, app.h / 3);
                    if (app.menu) |*m| m.hover = 2;
                }
                // a key that changed the folder: wait for its image
                var w4: u32 = 0;
                while (w4 < 3000) : (w4 += 10) {
                    app.collect();
                    c.SDL_LockMutex(shared.mutex);
                    const idle4 = shared.want_full_n == 0 and shared.want_thumb.items.len == 0 and shared.count_req.items.len == 0 and shared.busy_count == 0;
                    var busy4 = false;
                    for (shared.busy_full) |b| busy4 = busy4 or b != 0;
                    c.SDL_UnlockMutex(shared.mutex);
                    if (idle4 and !busy4 and (app.currentFull() != null or app.items.items.len == 0)) break;
                    c.SDL_Delay(10);
                }
                if (std.mem.startsWith(u8, tok, "sel=")) {
                    var parts = std.mem.splitScalar(u8, tok[4..], ':');
                    var fr: [4]f32 = .{ 0, 0, 1, 1 };
                    for (&fr) |*x| x.* = std.fmt.parseFloat(f32, parts.next() orelse "0") catch 0;
                    if (app.currentFull()) |f| {
                        const sz = app.shown(f);
                        app.crop = true;
                        app.sel = .{ .x = fr[0] * sz[0], .y = fr[1] * sz[1], .w = fr[2] * sz[0], .h = fr[3] * sz[1] };
                    }
                }
                // the mouse: wheel=X:ROWS in the folder view, and a crop
                // drag, down=X:Y then to=X:Y, in parts of the window
                if (std.mem.startsWith(u8, tok, "wheel=") or std.mem.startsWith(u8, tok, "down=") or std.mem.startsWith(u8, tok, "to=")) {
                    app.render();
                    var parts = std.mem.splitScalar(u8, tok[std.mem.findScalar(u8, tok, '=').? + 1 ..], ':');
                    const px = (std.fmt.parseFloat(f32, parts.next() orelse "0") catch 0) * app.w;
                    const py = std.fmt.parseFloat(f32, parts.next() orelse "0") catch 0;
                    if (tok[0] == 'w') app.viewWheel(px, -py);
                    if (tok[0] == 'd') app.beginCropDrag(px, py * app.h);
                    if (tok[0] == 't') app.dragCrop(px, py * app.h, false);
                }
                // a key or a save with no wait for its result
                if (std.mem.eql(u8, tok, "yes")) app.answerTrash(true);
                if (std.mem.eql(u8, tok, "savenow")) app.saveCopy();
                if (std.mem.eql(u8, tok, "wait")) c.SDL_Delay(700);
                if (std.mem.eql(u8, tok, "save")) {
                    app.saveCopy();
                    // wait for background save + the saved copy to load
                    var w2: u32 = 0;
                    while ((app.save_pending or app.currentFull() == null) and w2 < 8000) : (w2 += 10) {
                        c.SDL_Delay(10);
                        app.collect();
                    }
                }
            }
        }
        app.render();
        // zoomed past the screen-sized copy: wait for every pixel, draw again
        var sharp_wait: u32 = 0;
        while (app.sharp_id != 0 and sharp_wait < 8000) : (sharp_wait += 10) {
            c.SDL_Delay(10);
            app.collect();
        }
        app.render();
        const surf = c.SDL_RenderReadPixels(ren, null);
        if (surf != null) {
            const z = gpa.dupeSentinel(u8, out, 0) catch unreachable;
            _ = c.IMG_SavePNG(surf, z.ptr);
            c.SDL_DestroySurface(surf);
        }
    } else {
        var running = true;
        var first_frame_marked = false;
        while (running) {
            var ev: c.SDL_Event = undefined;
            const now_ms = c.SDL_GetTicks();
            const toast_live = app.toast.items.len > 0 and now_ms < app.toast_until;
            // Only advance an animation when it is actually visible on screen and unpaused.
            const anim: ?*Full = if (app.view == null and !app.minimized)
                (if (app.currentFull()) |f| (if (f.animated() and !f.paused) f else null) else null)
            else
                null;
            if (anim) |f| {
                if (f.advance(now_ms)) app.dirty = true;
            }
            var deadline: ?u64 = if (toast_live) app.toast_until else null;
            if (anim) |f| deadline = if (deadline) |d| @min(d, f.next_at) else f.next_at;
            const got = if (app.dirty)
                c.SDL_PollEvent(&ev)
            else if (deadline) |d|
                c.SDL_WaitEventTimeout(&ev, @intCast(d -| now_ms + 1))
            else
                c.SDL_WaitEvent(&ev);
            if (!got) {
                if (app.dirty or toast_live or app.toast.items.len > 0) {
                    if (!toast_live) app.toast.clearRetainingCapacity();
                    app.present();
                    if (timing_on and !first_frame_marked) {
                        first_frame_marked = true;
                        mark("first frame on screen");
                    }
                }
                continue;
            }
            const before = app.cur;
            if (ev.type == c.SDL_EVENT_QUIT) {
                running = false;
            } else if (ev.type == shared.wake_event) {
                app.collect();
            } else if (ev.type == c.SDL_EVENT_WINDOW_MINIMIZED or ev.type == c.SDL_EVENT_WINDOW_HIDDEN) {
                app.minimized = true;
            } else if (ev.type == c.SDL_EVENT_WINDOW_RESTORED or ev.type == c.SDL_EVENT_WINDOW_SHOWN) {
                app.minimized = false;
                app.dirty = true;
            } else if (ev.type == c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED or ev.type == c.SDL_EVENT_WINDOW_RESIZED or ev.type == c.SDL_EVENT_WINDOW_EXPOSED or ev.type == c.SDL_EVENT_WINDOW_LEAVE_FULLSCREEN or ev.type == c.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED) {
                app.minimized = false;
                // out of full screen, or uncovered (which a resize SDL
                // missed also brings): is SDL's idea of the window right?
                if (ev.type != c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED and ev.type != c.SDL_EVENT_WINDOW_RESIZED and ev.type != c.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED) app.x11Unstick();
                app.resized();
            } else if (ev.type == c.SDL_EVENT_WINDOW_FOCUS_GAINED) {
                // the theme may have changed while we were away; throttle
                // rapid Alt-Tabbing so gsettings is not spawned repeatedly
                const now_p = c.SDL_GetTicks();
                if (now_p >= app.last_palette_ms + 1500) {
                    app.last_palette_ms = now_p;
                    app.findPalette();
                }
            } else if (ev.type == c.SDL_EVENT_DROP_FILE) {
                // a folder or an image dropped on the window: go there
                if (ev.drop.data) |d| app.reopen(std.mem.span(d));
            } else if (app.confirm_trash and (ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN or ev.type == c.SDL_EVENT_MOUSE_WHEEL or ev.type == c.SDL_EVENT_MOUSE_MOTION)) {
                // the dialog owns the mouse: its first button says yes, a
                // click anywhere else says no, and nothing behind it moves
                if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN) {
                    const mx = ev.button.x * app.density;
                    const my = ev.button.y * app.density;
                    const y = app.confirm_yes;
                    app.answerTrash(mx >= y.x and mx < y.x + y.w and my >= y.y and my < y.y + y.h);
                    app.updateCursor(mx, my);
                } else if (ev.type == c.SDL_EVENT_MOUSE_MOTION) {
                    app.updateCursor(ev.motion.x * app.density, ev.motion.y * app.density);
                }
            } else if (app.view != null and ev.type == c.SDL_EVENT_MOUSE_WHEEL) {
                app.viewWheel(ev.wheel.mouse_x * app.density, ev.wheel.y);
            } else if (app.view != null and ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN) {
                // a folder row shows that folder, its arrow opens the branch,
                // a thumbnail opens the image; the right button closes
                if (ev.button.button == c.SDL_BUTTON_LEFT) app.viewClick(ev.button.x * app.density, ev.button.y * app.density) else app.viewClose();
            } else if (app.view != null and ev.type == c.SDL_EVENT_MOUSE_MOTION) {
                const mx = ev.motion.x * app.density;
                const my = ev.motion.y * app.density;
                if (app.view) |*v| {
                    const ht = if (v.rowAt(mx, my, app.ui)) |hit| hit.i else null;
                    const hg = v.cellAt(mx, my, app.items.items.len);
                    if (v.hover_tree != ht or v.hover_grid != hg) {
                        v.hover_tree = ht;
                        v.hover_grid = hg;
                        app.dirty = true;
                    }
                }
                app.updateCursor(mx, my);
            } else if (app.view != null and ev.type == c.SDL_EVENT_MOUSE_BUTTON_UP) {
                // nothing to do on release in folder view
            } else if (ev.type == c.SDL_EVENT_KEY_DOWN) {
                running = app.key(ev.key.key, ev.key.mod);
            } else if (ev.type == c.SDL_EVENT_MOUSE_WHEEL) {
                const mx = ev.wheel.mouse_x * app.density;
                const my = ev.wheel.mouse_y * app.density;
                if (my < app.stripH()) {
                    app.strip_follow = false;
                    app.strip_scroll -= (ev.wheel.y + ev.wheel.x) * 120 * app.ui;
                    app.dirty = true;
                } else if (ev.wheel.y != 0) {
                    app.zoomAt(std.math.pow(f32, 1.15, ev.wheel.y), mx, my);
                    app.updateCursor(mx, my);
                }
            } else if (app.help and ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN) {
                const mx = ev.button.x * app.density;
                const my = ev.button.y * app.density;
                if (ev.button.button == c.SDL_BUTTON_LEFT) {
                    if (app.helpLinkAt(mx, my)) |li| {
                        _ = c.SDL_OpenURL(help_links[li].url.ptr);
                        app.say("Opened {s}", .{help_links[li].label});
                        continue;
                    }
                }
                app.hover_help_link = null;
                app.toggleHelp();
            } else if (app.help and ev.type == c.SDL_EVENT_MOUSE_MOTION) {
                const mx = ev.motion.x * app.density;
                const my = ev.motion.y * app.density;
                const hl = app.helpLinkAt(mx, my);
                if (app.hover_help_link != hl) {
                    app.hover_help_link = hl;
                    app.dirty = true;
                }
                app.updateCursor(mx, my);
            } else if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN and ev.button.button == c.SDL_BUTTON_RIGHT) {
                const mx = ev.button.x * app.density;
                const my = ev.button.y * app.density;
                if (my >= app.stripH()) app.openMenu(mx, my) else app.closeMenu();
            } else if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN and ev.button.button == c.SDL_BUTTON_LEFT and app.menu != null) {
                // a click on a row does it; a click anywhere else just closes
                const row = app.menuRowAt(ev.button.x * app.density, ev.button.y * app.density);
                app.closeMenu();
                if (row) |i| app.act(menu_items[i].action);
            } else if (ev.type == c.SDL_EVENT_MOUSE_MOTION and app.menu != null) {
                const mx = ev.motion.x * app.density;
                const my = ev.motion.y * app.density;
                const row = app.menuRowAt(mx, my);
                if (app.menu) |*m| {
                    if (m.hover != row) {
                        m.hover = row;
                        app.dirty = true;
                    }
                }
                app.updateCursor(mx, my);
            } else if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN and ev.button.button == c.SDL_BUTTON_LEFT) {
                const mx = ev.button.x * app.density;
                const my = ev.button.y * app.density;
                if (app.crop and app.cropBarAt(mx, my) != null) {
                    app.clickCropBar(app.cropBarAt(mx, my).?);
                    app.updateCursor(mx, my);
                } else if (app.crop and app.cropBarHitBar(mx, my)) {
                    // ignore clicks on the bar padding between buttons
                } else if (app.crop and app.cropHit(mx, my) != .new) {
                    // let top/bottom crop handles win over the thumbnail strip/status edge
                    app.beginCropDrag(mx, my);
                    app.updateCursor(mx, my);
                } else if (my < app.stripH()) {
                    app.stripClick(mx);
                } else if (mx >= app.w - app.infoW() or my >= app.h - app.statusH()) {
                    if (app.infoRowAt(mx, my)) |idx| app.copyInfoRow(idx);
                } else if (app.items.items.len == 0) {
                    const b = app.open_btn;
                    if (mx >= b.x and mx < b.x + b.w and my >= b.y and my < b.y + b.h) app.openDialog(.file);
                } else if (app.crop) {
                    app.beginCropDrag(mx, my);
                    app.updateCursor(mx, my);
                } else if (ev.button.clicks >= 2) {
                    if (app.fit) app.zoomAt(1 / app.effectiveZoom(), mx, my) else {
                        app.fit = true;
                        app.pan_x = 0;
                        app.pan_y = 0;
                        app.dirty = true;
                    }
                    app.updateCursor(mx, my);
                } else {
                    app.dragging = true;
                    app.updateCursor(mx, my);
                }
            } else if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_UP and ev.button.button == c.SDL_BUTTON_LEFT) {
                const mx = ev.button.x * app.density;
                const my = ev.button.y * app.density;
                app.dragging = false;
                if (app.sel_anchor != null) {
                    const was_new = app.crop_drag == .new;
                    app.sel_anchor = null;
                    app.crop_drag = .none;
                    // a click without a drag keeps the rectangle that was there
                    if (was_new) {
                        if (app.sel) |r| {
                            if (r.w < 4 or r.h < 4) app.sel = app.sel_before;
                        }
                    }
                    app.dirty = true;
                }
                app.updateCursor(mx, my);
            } else if (ev.type == c.SDL_EVENT_MOUSE_MOTION and app.sel_anchor != null) {
                const mx = ev.motion.x * app.density;
                const my = ev.motion.y * app.density;
                const shift = (c.SDL_GetModState() & c.SDL_KMOD_SHIFT) != 0;
                app.dragCrop(mx, my, shift);
                app.updateCursor(mx, my);
            } else if (ev.type == c.SDL_EVENT_MOUSE_MOTION and app.dragging) {
                app.pan_x += ev.motion.xrel * app.density;
                app.pan_y += ev.motion.yrel * app.density;
                app.clampPan();
                app.dirty = true;
            } else if (ev.type == c.SDL_EVENT_MOUSE_MOTION) {
                const mx = ev.motion.x * app.density;
                const my = ev.motion.y * app.density;
                const ih = app.infoRowAt(mx, my);
                if (app.info_hover != ih) {
                    app.info_hover = ih;
                    app.dirty = true;
                }
                const ch = app.cropBarAt(mx, my);
                if (app.crop_bar_hover != ch) {
                    app.crop_bar_hover = ch;
                    app.dirty = true;
                }
                app.updateCursor(mx, my);
            }
            if (app.cur != before) app.title();
        }
    }

    // A copy still being written is finished first: quitting right after
    // Ctrl-s must not leave half a file.
    while (app.save_pending) {
        app.collect();
        if (app.save_pending) c.SDL_Delay(5);
    }

    c.SDL_LockMutex(shared.mutex);
    shared.quit = true;
    _ = c.SDL_BroadcastCondition(shared.cond);
    c.SDL_UnlockMutex(shared.mutex);
    for (threads) |t| {
        if (t) |th| c.SDL_WaitThread(th, null);
    }
    if (font_thread) |th| c.SDL_WaitThread(th, null);
    // playing GIFs have threads of their own, in the cache and in results
    // nobody collected
    for (&app.cache) |*f| f.clear();
    for (shared.done.items) |d| {
        if (d.anim) |an| an.destroy();
        if (d.surface) |sf| c.SDL_DestroySurface(sf);
    }
    app.cursors.deinit();
    shared.clearCounts();
    for (shared.count_done.items) |cd| gpa.free(cd.path);
}

/// The few Xlib calls x11Unstick makes, from the libX11 SDL has already
/// loaded: looked up the first time they are wanted, never on Wayland,
/// nothing to link.
const Xlib = struct {
    const Display = anyopaque;
    const PropertyNotify = 28;
    const ConfigureNotify = 22;
    const PropertyNewValue = 0;
    const StructureNotifyMask: c_long = 1 << 17;
    const PropertyChangeMask: c_long = 1 << 22;

    const ConfigureEvent = extern struct {
        type: c_int,
        serial: c_ulong = 0,
        send_event: c_int = 1,
        display: ?*Display,
        event: c_ulong,
        window: c_ulong,
        x: c_int,
        y: c_int,
        width: c_int,
        height: c_int,
        border_width: c_int = 0,
        above: c_ulong = 0,
        override_redirect: c_int = 0,
    };
    const PropertyEvent = extern struct {
        type: c_int,
        serial: c_ulong = 0,
        send_event: c_int = 1,
        display: ?*Display,
        window: c_ulong,
        atom: c_ulong,
        time: c_ulong = 0,
        state: c_int,
    };
    /// XEvent: any of them, padded to 24 longs.
    const Event = extern union {
        configure: ConfigureEvent,
        property: PropertyEvent,
        pad: [24]c_long,
    };

    sync: *const fn (*Display, c_int) callconv(.c) c_int,
    flush: *const fn (*Display) callconv(.c) c_int,
    getGeometry: *const fn (*Display, c_ulong, *c_ulong, *c_int, *c_int, *c_uint, *c_uint, *c_uint, *c_uint) callconv(.c) c_int,
    translateCoordinates: *const fn (*Display, c_ulong, c_ulong, c_int, c_int, *c_int, *c_int, *c_ulong) callconv(.c) c_int,
    internAtom: *const fn (*Display, [*:0]const u8, c_int) callconv(.c) c_ulong,
    sendEvent: *const fn (*Display, c_ulong, c_int, c_long, *Event) callconv(.c) c_int,

    var loaded: ?Xlib = null;
    var tried = false;

    fn get() ?Xlib {
        if (tried) return loaded;
        tried = true;
        const so = c.SDL_LoadObject("libX11.so.6") orelse return null;
        var x: Xlib = undefined;
        inline for (.{
            .{ "sync", "XSync" },
            .{ "flush", "XFlush" },
            .{ "getGeometry", "XGetGeometry" },
            .{ "translateCoordinates", "XTranslateCoordinates" },
            .{ "internAtom", "XInternAtom" },
            .{ "sendEvent", "XSendEvent" },
        }) |f| {
            const p = c.SDL_LoadFunction(so, f[1]) orelse return null;
            @field(x, f[0]) = @ptrCast(p);
        }
        loaded = x;
        return x;
    }
};
