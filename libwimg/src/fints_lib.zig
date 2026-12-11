//! FinTS 3.0 for Zig, without wimg: the protocol engine wimg uses on iOS and
//! Android, with no database and no app around it. Pure Zig, no allocations in
//! the hot path, HTTP through a callback you provide (the bank's TLS stays with
//! your platform). Tested with Comdirect; see .claude/rules/fints.md in the wimg
//! repo for the wire-format notes.
//!
//! Before talking to a real bank you need your own FinTS product registration
//! (free, from the Deutsche Kreditwirtschaft: registrierung@hbci-zka.de). Put it
//! in `session.product_id`. wimg's registration is wimg's and must not be reused.
//!
//! Rough flow (wimg's own, in libwimg/src/root.zig `wimg_fints_*`):
//!   1. `http.setCallback(yourPost)`: POST the bytes, return the answer.
//!   2. `banks.findByBlz(blz)` → URL; `FintsSession.init(blz, url, user, pin)`.
//!   3. Sync dialog, auth dialog, TAN if `ParsedResponse` asks for one.
//!   4. Statement request (`HKKAZ` → `mt940.parseMt940`, `HKCAZ` → `camt.parseCamt`).
//!   5. Dialog end, `session.clearPin()`.

const std = @import("std");

pub const protocol = @import("fints.zig");
pub const http = @import("fints_http.zig");
pub const banks = @import("banks.zig");
pub const mt940 = @import("mt940.zig");
pub const camt = @import("camt.zig");
/// The booking that MT940 and CAMT parse into (amount in cents, date, text).
pub const Transaction = @import("types.zig").Transaction;

pub const FintsSession = protocol.FintsSession;
pub const ParsedResponse = protocol.ParsedResponse;

test {
    std.testing.refAllDecls(@This());
}
