//! Practice mode for "Zeig's mir" tours (docs/show-me-tours.md): the real
//! screens run on made-up data in a separate database. While it is on, this
//! process may only open a database inside the practice folder, and nothing
//! may leave the device: no sync, no bank. The checks live here, below both
//! apps, so a mistake in a shell can't reach the user's real data.

const std = @import("std");

const max_path = 1024;

var root_buf: [max_path]u8 = undefined;
var root_len: usize = 0;

pub fn active() bool {
    return root_len > 0;
}

extern "c" fn realpath(noalias path: [*:0]const u8, noalias resolved: [*]u8) ?[*:0]u8;

/// The real path of `path` (links and ".." resolved), or null if it doesn't exist.
fn resolve(path: []const u8, out: *[max_path]u8) ?[]const u8 {
    if (path.len == 0 or path.len >= max_path) return null;
    var z: [max_path]u8 = undefined;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    const r = realpath(@ptrCast(&z), out) orelse return null;
    return std.mem.sliceTo(r, 0);
}

/// Turns practice mode on for this process. `dir` must exist; it is stored
/// resolved. Once on, it stays on until `end` (Android: never, the practice
/// process just exits). Returns false if `dir` doesn't exist or is "/".
pub fn begin(dir: []const u8) bool {
    var out: [max_path]u8 = undefined;
    const r = resolve(dir, &out) orelse return false;
    if (r.len <= 1) return false;
    @memcpy(root_buf[0..r.len], r);
    root_len = r.len;
    return true;
}

pub fn end() void {
    root_len = 0;
}

/// May this process open the database at `path`? Always outside practice.
/// In practice only a path whose folder (and the file itself, if it exists
/// already) resolves inside the practice folder: "..", symlinks and a
/// link named like the database don't get out.
pub fn allowsPath(path: []const u8) bool {
    if (!active()) return true;
    const root = root_buf[0..root_len];
    var out: [max_path]u8 = undefined;
    // The file may not exist yet: check its folder.
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return false;
    const dir = resolve(if (slash == 0) "/" else path[0..slash], &out) orelse return false;
    if (!inside(dir, root)) return false;
    // If it exists, the file itself must resolve inside too (it could be a link).
    var out2: [max_path]u8 = undefined;
    if (resolve(path, &out2)) |file| return inside(file, root);
    return true;
}

fn inside(p: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, p, root)) return true;
    return p.len > root.len and std.mem.startsWith(u8, p, root) and p[root.len] == '/';
}

// ============================================================
// Tests (they create files in a temporary folder via libc)
// ============================================================

extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn symlink(target: [*:0]const u8, link: [*:0]const u8) c_int;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fclose(f: *anyopaque) c_int;

fn tmpRoot(buf: *[256]u8) []const u8 {
    const t = "/tmp/wimg-practice-test-XXXXXX";
    @memcpy(buf[0..t.len], t);
    buf[t.len] = 0;
    const r = mkdtemp(@ptrCast(buf)) orelse @panic("mkdtemp");
    return std.mem.sliceTo(r, 0);
}

fn zpath(comptime fmt: []const u8, args: anytype, buf: []u8) [*:0]const u8 {
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch @panic("path");
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

test "practice: outside practice every path is allowed" {
    end();
    try std.testing.expect(allowsPath("/anything/wimg.db"));
}

test "practice: only the practice folder, no escape by .., symlink or a linked file" {
    var tb: [256]u8 = undefined;
    const base = tmpRoot(&tb);
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    _ = mkdir(zpath("{s}/practice", .{base}, &b1), 0o700);
    _ = mkdir(zpath("{s}/real", .{base}, &b1), 0o700);
    const real_db = zpath("{s}/real/wimg.db", .{base}, &b2);
    if (fopen(real_db, "w")) |f| _ = fclose(f);

    var pb: [512]u8 = undefined;
    try std.testing.expect(begin(std.mem.sliceTo(zpath("{s}/practice", .{base}, &pb), 0)));
    defer end();

    var p: [512]u8 = undefined;
    // Inside: allowed, also when the file doesn't exist yet.
    try std.testing.expect(allowsPath(std.mem.sliceTo(zpath("{s}/practice/wimg.db", .{base}, &p), 0)));
    // The real database: refused.
    try std.testing.expect(!allowsPath(std.mem.sliceTo(zpath("{s}/real/wimg.db", .{base}, &p), 0)));
    // "..": refused.
    try std.testing.expect(!allowsPath(std.mem.sliceTo(zpath("{s}/practice/../real/wimg.db", .{base}, &p), 0)));
    // A folder inside that links out: refused.
    _ = symlink(zpath("{s}/real", .{base}, &b1), zpath("{s}/practice/out", .{base}, &b2));
    try std.testing.expect(!allowsPath(std.mem.sliceTo(zpath("{s}/practice/out/wimg.db", .{base}, &p), 0)));
    // A file inside that is a link to the real database: refused.
    _ = symlink(zpath("{s}/real/wimg.db", .{base}, &b1), zpath("{s}/practice/linked.db", .{base}, &b2));
    try std.testing.expect(!allowsPath(std.mem.sliceTo(zpath("{s}/practice/linked.db", .{base}, &p), 0)));
    // A sibling whose name starts like the practice folder: refused.
    _ = mkdir(zpath("{s}/practice-other", .{base}, &b1), 0o700);
    try std.testing.expect(!allowsPath(std.mem.sliceTo(zpath("{s}/practice-other/wimg.db", .{base}, &p), 0)));
    // A relative path: refused.
    try std.testing.expect(!allowsPath("wimg.db"));
}

test "practice: a missing folder or / can't become the practice folder" {
    try std.testing.expect(!begin("/no/such/folder/anywhere"));
    try std.testing.expect(!begin("/"));
    try std.testing.expect(!active());
}
