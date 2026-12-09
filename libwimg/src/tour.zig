//! "Zeig's mir" tours as data (docs/show-me-tours.md). The tour files are
//! built into libwimg, so both apps read the same steps. The step logic is a
//! pure function, tested against tours/fixtures.json.

const std = @import("std");

pub const tours = [_]struct { id: []const u8, json: []const u8 }{
    .{ .id = "uncategorized", .json = @embedFile("tours/uncategorized.json") },
};

const Step = struct { target: []const u8, event: []const u8 };
const Tour = struct { id: []const u8, steps: []const Step };

pub fn find(id: []const u8) ?[]const u8 {
    for (tours) |t| if (std.mem.eql(u8, t.id, id)) return t.json;
    return null;
}

/// The step after `event`. `step` is the current step (0-based; = steps.len
/// when done; -1 when skipped). "reset" starts over, "skip" ends the tour, the
/// current step's event moves on; any other event changes nothing, so a step's
/// event fired twice or out of order can't skip ahead. A finished or skipped
/// tour stays as it is.
pub fn next(id: []const u8, step: i32, event: []const u8) i32 {
    const json = find(id) orelse return step;
    var buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const parsed = std.json.parseFromSlice(Tour, fba.allocator(), json, .{ .ignore_unknown_fields = true }) catch return step;
    const steps = parsed.value.steps;
    const n: i32 = @intCast(steps.len);
    if (step < 0 or step >= n) return step;
    if (std.mem.eql(u8, event, "reset")) return 0;
    if (std.mem.eql(u8, event, "skip")) return -1;
    if (std.mem.eql(u8, event, steps[@intCast(step)].event)) return step + 1;
    return step;
}

/// How many steps a tour has (0 for an unknown id).
pub fn stepCount(id: []const u8) i32 {
    const json = find(id) orelse return 0;
    var buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const parsed = std.json.parseFromSlice(Tour, fba.allocator(), json, .{ .ignore_unknown_fields = true }) catch return 0;
    return @intCast(parsed.value.steps.len);
}

test "tours: the shared cases in tours/fixtures.json" {
    const Case = struct { name: []const u8, tour: []const u8, events: []const []const u8, step: i32, done: bool };
    var buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const cases = try std.json.parseFromSlice([]const Case, fba.allocator(), @embedFile("tours/fixtures.json"), .{});
    for (cases.value) |c| {
        var s: i32 = 0;
        for (c.events) |e| s = next(c.tour, s, e);
        const n = stepCount(c.tour);
        const done = s < 0 or (n > 0 and s >= n);
        if (s != c.step or done != c.done) {
            std.debug.print("case \"{s}\": step {d} done {}, expected {d} {}\n", .{ c.name, s, done, c.step, c.done });
            return error.TestUnexpectedResult;
        }
    }
}

test "tours: every tour parses and has steps with a target and an event" {
    for (tours) |t| {
        try std.testing.expect(stepCount(t.id) > 0);
        var buf: [16 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const p = try std.json.parseFromSlice(Tour, fba.allocator(), t.json, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqualStrings(t.id, p.value.id);
        for (p.value.steps) |s| {
            try std.testing.expect(s.target.len > 0 and s.event.len > 0);
        }
    }
}
