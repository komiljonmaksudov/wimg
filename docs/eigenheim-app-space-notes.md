# Eigenheim app space: notes from wimg

What wimg needed while syncing through Eigenheim's app space (eigenheim
`docs/app-space.md`) and the contract doesn't give yet. Nothing here was changed
in the eigenheim repo.

1. **No batch put.** A first sync writes one record per row: thousands of binder
   calls for a few years of bookings, each with its own seal and write. A
   `put_many` (a list of key/body pairs, one answer per key) would make that one
   call per page.
2. **No way to ask which version is installed.** Eigenheim 0.4.2 has no
   app-space provider. wimg now checks `resolveContentProvider("<pkg>.appspace")`
   and says "update Eigenheim". A `hello` call answering the contract version
   would let apps tell "too old" from "some call is missing".
3. **An app can't see how close it is to a cap.** 20,000 live records and
   40,000 rows per app (`docs/limits.md`); wimg writes one record per
   transaction, account, pattern and snapshot. Eigenheim's own screen shows
   records and size, but the app only learns it on `full`. A `usage` call
   (records, rows, bytes, caps) would let wimg warn early.
4. **`at` is Eigenheim's time, not the writer's.** wimg merges by its own
   per-field times inside the body, so this is fine for wimg, but the docs
   could say that `at` is only for ordering the feed.
5. **A delete carries nothing.** A delete made offline competes with an edit
   only by write count. wimg re-sends its delete when it sees it lost to an
   older edit; a delete with an optional body (the writer's time) would avoid
   that round.
