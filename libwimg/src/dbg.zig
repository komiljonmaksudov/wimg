const std = @import("std");
const builtin = @import("builtin");

/// Debug output (FinTS traces), Debug builds only. The traces show account
/// numbers, ids and the start of bank answers: never in a release build, or in
/// someone else's program that uses the FinTS module (its stderr may be a log).
pub fn print(comptime fmt: []const u8, args: anytype) void {
    if (builtin.mode == .debug) std.debug.print(fmt, args);
}
