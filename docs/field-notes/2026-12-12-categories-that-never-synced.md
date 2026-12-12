# Categories the rules set never reached the server

## What we saw
The first wimg Sync run through the new sync engine on the Poco (2026-12-12) wanted to push 104 records the server already had: 103 bookings and 1 account. The server copies had category 0, the phone had a real category, and both had the same `updated_at`. 93 of them dated from 2026-11-17.

## How we measured
The engine's own state (`sync-wimg.db`: what the server holds per record, the outbox) pulled from the phone and compared with the outbox field by field; only field names and category numbers printed, no bank data. A log line with pulled/pushed counts per run, and a run from an empty engine state as the check.

## Cause
Two bugs met:
- libwimg's `setCategoryById` (used by `wimg_auto_categorize` and on import) changed the category without moving `updated_at`. When new default rules sorted old bookings, the old sync never saw a change, so the server and every other device kept category 0. Silent for a month.
- The engine broke the tie (same time, two values) the same way on every device, but kept the old time. wimg's server only keeps a row that is newer, so it dropped the push without an error, and the engine recorded the push as done.

## Fix
- `setCategoryById` sets `updated_at` to now.
- `SyncEngine.merge`: when a tie picks between two different values, the result is 1 ms newer than both, so every backend takes it.

## Proof
On the Poco after the fix, a run from an empty engine state: `pulled 0, pushed 0`, so the server and the phone agree on all 3,317 rows. Unit test `SyncTieTest` builds the same case.

## Lesson
A write that skips `updated_at` is invisible to last-write-wins sync. Nothing fails, devices just drift apart. And a server that ignores "not newer" rows makes a tie a silent no-op, so a merge that resolves a tie has to produce something strictly newer.
