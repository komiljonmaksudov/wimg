const std = @import("std");
const builtin = @import("builtin");
const fints = @import("fints.zig");

pub const HttpError = error{
    ConnectionFailed,
    RequestFailed,
    ResponseTooLarge,
    Base64Error,
    OutOfMemory,
    NoCallback,
};

/// Callback type for platform-native HTTP POST.
/// Parameters: url, url_len, body, body_len, out_buf, out_buf_len
/// Returns: bytes written to out_buf, or -1 on error.
pub const HttpCallback = *const fn (
    [*]const u8, // url
    u32, // url_len
    [*]const u8, // body (Base64-encoded)
    u32, // body_len
    [*]u8, // out_buf (for Base64-encoded response)
    u32, // out_buf_len
) callconv(.c) i32;

/// Stored callback — set by platform (Swift on iOS, or Zig stdlib fallback on native tests).
var http_callback: ?HttpCallback = null;

/// Set the HTTP callback. Called once from Swift at app init.
pub fn setCallback(cb: HttpCallback) void {
    http_callback = cb;
}

/// The apps keep one lock in front of libwimg (every call goes through it). A
/// bank request or a wait for app approval takes seconds to minutes, so the bank
/// calls hand the lock back for that time: `release` returns what `reacquire`
/// needs to take it again (the app's hold count). Unset (tests, the sync
/// server): nothing happens. Only safe where the caller holds nothing shared:
/// no slice from `jsonExtractString`'s ring, nothing from the return arena.
pub const ReleaseFn = *const fn () callconv(.c) u32;
pub const ReacquireFn = *const fn (u32) callconv(.c) void;
var release_cb: ?ReleaseFn = null;
var reacquire_cb: ?ReacquireFn = null;

pub fn setLockCallbacks(release: ?ReleaseFn, reacquire: ?ReacquireFn) void {
    release_cb = release;
    reacquire_cb = reacquire;
}

pub fn releaseLock() u32 {
    return if (release_cb) |r| r() else 0;
}

pub fn reacquireLock(token: u32) void {
    if (reacquire_cb) |a| a(token);
}

/// Send a FinTS message to the bank server.
/// The raw FinTS message is Base64-encoded before sending.
/// The Base64-encoded response is decoded before returning.
pub fn sendFintsMessage(
    allocator: std.mem.Allocator,
    url: []const u8,
    message: []const u8,
    out_buf: []u8,
) HttpError!usize {
    // Base64-encode the outgoing message
    const encoder = std.base64.standard.Encoder;
    const enc_size = encoder.calcSize(message.len);
    const enc_buf = allocator.alloc(u8, enc_size) catch return HttpError.OutOfMemory;
    defer {
        std.crypto.secureZero(u8, enc_buf); // the request carries the PIN
        allocator.free(enc_buf);
    }
    _ = encoder.encode(enc_buf, message);

    if (http_callback) |cb| {
        // Use file-level static to avoid stack overflow on iOS GCD threads
        const S = struct {
            // A first statement fetch over months is several hundred KB (CAMT).
            var resp_b64_buf: [5 * 1024 * 1024]u8 = undefined;
            var clean_buf: [5 * 1024 * 1024]u8 = undefined;
        };
        // The network round trip runs without libwimg's lock (other pages read
        // meanwhile). enc_buf is from the caller's page allocator, S is used by
        // bank calls only, and only one bank call runs at a time (root.zig).
        const resp_b64_len = blk: {
            const token = releaseLock();
            defer reacquireLock(token);
            break :blk cb(
                url.ptr,
                @intCast(url.len),
                enc_buf.ptr,
                @intCast(enc_buf.len),
                &S.resp_b64_buf,
                @intCast(S.resp_b64_buf.len),
            );
        };

        if (resp_b64_len <= 0) return HttpError.RequestFailed;
        const resp_data = S.resp_b64_buf[0..@intCast(resp_b64_len)];

        // Strip whitespace/newlines from Base64 response (some banks add line breaks)
        var clean_len: usize = 0;
        for (resp_data) |c| {
            if (c != '\n' and c != '\r' and c != ' ' and c != '\t') {
                S.clean_buf[clean_len] = c;
                clean_len += 1;
            }
        }

        // Base64-decode the cleaned response
        const decoded_len = fints.base64Decode(out_buf, S.clean_buf[0..clean_len]) orelse return HttpError.Base64Error;
        return decoded_len;
    }

    // Every platform sets the HTTP callback (URLSession on iOS, OkHttp on Android).
    return HttpError.NoCallback;
}

// ============================================================
// Tests (integration only — gated by env var)
// ============================================================

test "sendFintsMessage integration with Subsembly" {
    // Only run when WIMG_FINTS_INTEGRATION is set.
    if (std.c.getenv("WIMG_FINTS_INTEGRATION") == null) return;

    // Build a simple anonymous init message against Subsembly FinTS Dummy
    var session = fints.FintsSession.init(
        "99000354",
        "https://fints.subsembly.net/fints",
        "testuser",
        "123456",
    );
    session.product_id_len = 25;
    @memcpy(session.product_id[0..25], "F7C4049477F6136957A46EC28");

    var msg_buf: [4096]u8 = undefined;
    const msg_len = fints.buildAnonInit(&session, &msg_buf) orelse {
        return error.TestUnexpectedResult;
    };

    var out_buf: [65536]u8 = undefined;
    const resp_len = sendFintsMessage(
        std.testing.allocator,
        session.urlSlice(),
        msg_buf[0..msg_len],
        &out_buf,
    ) catch |err| {
        std.debug.print("Integration test failed (expected if no network): {}\n", .{err});
        return;
    };

    // Should get some response
    try std.testing.expect(resp_len > 0);
    // Response should start with HNHBK
    try std.testing.expect(std.mem.startsWith(u8, out_buf[0..resp_len], "HNHBK"));
}

const LockTest = struct {
    var log: [8]u8 = undefined;
    var n: usize = 0;
    var got_token: u32 = 0;
    fn release() callconv(.c) u32 {
        log[n] = 'r';
        n += 1;
        return 3; // e.g. the app held the lock three times
    }
    fn reacquire(t: u32) callconv(.c) void {
        log[n] = 'a';
        n += 1;
        got_token = t;
    }
    fn http(_: [*]const u8, _: u32, _: [*]const u8, _: u32, out: [*]u8, _: u32) callconv(.c) i32 {
        log[n] = 'h';
        n += 1;
        @memcpy(out[0..4], "SElB"); // base64 "HIA"
        return 4;
    }
};

test "a bank request gives libwimg's lock back for the network round trip" {
    setCallback(LockTest.http);
    defer http_callback = null;
    setLockCallbacks(LockTest.release, LockTest.reacquire);
    defer setLockCallbacks(null, null);
    LockTest.n = 0;
    var out: [16]u8 = undefined;
    const len = try sendFintsMessage(std.testing.allocator, "https://bank.example", "HNHBK", &out);
    try std.testing.expectEqualStrings("HIA", out[0..len]);
    // Released before the request, taken back after it, with the app's token.
    try std.testing.expectEqualStrings("rha", LockTest.log[0..LockTest.n]);
    try std.testing.expectEqual(@as(u32, 3), LockTest.got_token);
}
