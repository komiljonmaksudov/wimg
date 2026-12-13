# "Show me" tours — plan

Status: plan (2026-12-09). Build libwimg first; Android after ~20.12; iOS once
Android has held up. Modelled on Eigenheim's practice process
(`~/Desktop/kj/eigenheim/docs/architecture.md` › "Practice process").

A "Show me" button (What's new, and a permanent list in Einstellungen) starts a
short tour. The tour runs the real screens on made-up data: the user really
taps, sorts and undoes, and their own data is never opened.

**Why only one tour first:** tours are a guess (earned complexity). One tour for
1.0.5's new feature, then see whether it gets used before building more.

## First tour: Unkategorisiert by merchant

Starts on Übersicht. Four steps, then the end card:

| # | Target id | Tip | Done when (event) |
|---|---|---|---|
| 1 | `home.uncategorized` | Ausgaben ohne Kategorie. Tippe drauf. | `nav.uncategorized` |
| 2 | `uncat.row.0` (row `uncat.row.0`) | Tippe den Händler an. | `uncat.picker.open` |
| 3 | `category.panel` | Wähle eine Kategorie. | `uncat.sorted` |
| 4 | `dock.undo` | Alle 4 Umsätze sind sortiert. Nimm es zurück. | `undo.done` |

End card: "Du hast alle Umsätze eines Händlers auf einmal sortiert und es
zurückgenommen. Die Kategorie gilt auch für neue Umsätze. Zu finden:
Übersicht › Unkategorisiert."

Wrinkle: the Dock's undo row times out (`WimgMotion.UNDO_COUNTDOWN_MS`). In
practice it stays until the step is done.

## Second tour: Von Gehalt zu Gehalt (`tours/salary.json`)

The practice data already counts by salary (MUSTER GMBH, 3,250 € on the 27th).

| # | Target | Event |
|---|---|---|
| 1 | `period.button` (the ring) | `period.open` |
| 2 | `period.salary` (Erkanntes Gehalt) | `period.payer.open` (Ändern) |
| 3 | `period.payers` | `period.salary.chosen` |
| 4 | `period.mode` | `period.mode.calendar` |
| 5 | `period.mode` | `period.mode.salary` |

Step 4 shows the point by itself: in December by calendar month, income is
0 € and the band is in the red, because the salary came on 27 November.

## Tours are data

`tours/<id>.json`, one per tour, `tours/<id>.android.json` / `.ios.json` when a
platform differs (Eigenheim's `cleanup.json` format). Bundled into both apps
(Android assets, iOS resources from `project.yml`).

```json
{ "id": "uncategorized", "version": 1, "title": "Händler auf einmal sortieren",
  "start": "home", "seconds": 40,
  "steps": [ { "target": "home.uncategorized", "row": "home.uncategorized",
               "title": "Unkategorisiert", "text": "…", "gesture": "tap",
               "event": "nav.uncategorized" } ],
  "end": { "title": "…", "text": "…", "where": "Übersicht › Unkategorisiert" } }
```

`scripts/check-tours.ts` (CI `check` job): every tour parses, and every target
and event in it appears in the shell code (`tourTarget("…")`, `TourEvents.emit("…")`).

## libwimg (one place for both shells)

- **`tour.zig`**: a pure function, `wimg_tour_step(tour_json, state_json, event)`
  → new state `{step, count, done, skipped}`. It handles step order, Reset, Skip,
  the counter, and ignores events that belong to another step. Tests live in
  `tours/fixtures.json` (event sequences → expected state), and the Zig tests
  read that file. Tip placement stays in the shells: it's screen geometry. Both
  shells' tests read the shared placement cases in
  `tours/placement-fixtures.json` (the tip never covers the target's row or the
  bottom bar).
- **`practice.zig`, the guard.** `wimg_practice_begin(dir)` remembers the
  resolved practice folder. From then on, in that process:
  - `wimg_init` refuses any path that doesn't resolve inside that folder
    (symlinks and `..` are resolved first);
  - these calls refuse: `wimg_get_changes`, `wimg_apply_changes`,
    `wimg_derive_key` and every `wimg_fints_*`.

  So sync can't push made-up bookings and FinTS can't fetch real ones, whatever
  the shell does. `wimg_practice_cleanup(parent)` deletes only folders named
  `practice-*` inside `parent`: at the end of a tour, and on the next start
  after a crash. This needs tests for each case.
- **`seed.zig`**: `wimg_seed_demo(today_ymd)` writes made-up data into whichever
  database is open:
  - accounts (Girokonto, Bargeld), 6 months of bookings, recurring payments,
    the salary on the 27th, Gehaltsmonat on;
  - for the tour: one merchant with 4 uncategorised bookings at the top of
    Unkategorisiert ("KIOSK AM BAHNHOF"), plus a few smaller ones.

  It is ported from the two `DemoDataService`s (Kotlin 148 lines, Swift 183),
  which then call it, so demo mode and practice share one seed. It's
  deterministic for a given day and tested: counts, the tour merchant comes
  first, every amount is invented.

## Android: a `:practice` process

- `PracticeActivity` with `android:process=":practice"`, started with the
  tour id as an intent extra (not affected by Eigenheim's sandbox problem).
  libwimg is per process, so the main app's open database stays untouched.
- In `WimgApp`, when the process name ends in `:practice`:
  - `attachBaseContext` wraps the context, so `filesDir`, `cacheDir` and
    `getSharedPreferences(name)` go to `practice-<uuid>/` and `practice_<name>`.
    SharedPreferences files are shared on disk between processes, and 19 call
    sites read `"wimg"`, `"wimg_settings"` and others: all are caught here,
    none edited by hand;
  - `wimg_practice_begin` runs before anything opens a database;
  - no sync, no WorkManager, no widget writes, no notifications (`Practice.active`
    checked in `SyncService`, `BackgroundRefresh`, `WidgetDataWriter`, `Notifier`);
  - then `wimg_seed_demo`.
- The overlay is a Compose layer over the real navigation:
  - a dimmed backdrop with a hole around the target;
  - a tip with "2 / 4", Reset and Skip;
  - targets report their bounds through `Modifier.tourTarget(id)`.

  While a target is off screen (panel closed, page left), the dim goes away so
  the user can get back to it. `tourTarget` and `TourEvents.emit` do nothing
  outside practice.
- Ending (Done, Skip, back out): finish the activity, the process exits, and
  `wimg_practice_cleanup` deletes the folder. The main process also runs the
  cleanup at start.
- Tested on the emulator (check `/tmp/eh-emulator.lock`). On the Poco only
  after asking.

## iOS: switching stores in one process

An iOS app can't start a second copy of itself. Instead, a full-screen
practice root:
1. stop sync (close the WebSocket), pause background refresh, stop widget
   writes;
2. `wimg_close`, `wimg_practice_begin(tmp/practice-<uuid>)`, `wimg_init` the
   practice DB, `wimg_seed_demo`;
3. settings go to `UserDefaults(suiteName: "wimg.practice")`. There are 79 uses
   of `UserDefaults.standard` / `@AppStorage`, so they need one accessor first;
4. Done, Skip or the app going to the background → close the practice DB,
   clean up, `wimg_init` the real path, restart sync.

Leaks and their guards:
- **Sync:** guarded by libwimg itself (no `get_changes` in practice).
- **Background refresh firing mid-tour:** the task checks `Practice.active` and
  only reschedules; FinTS is refused by libwimg anyway.
- **Widgets and the App Group:** the writer is off in practice; the widget
  keeps the last real payload.
- **Caches** (`ScreenCache`-like state, `PeriodState`): cleared on entering
  and on leaving.
- **Crash mid-tour:** on start, `wimg_practice_cleanup`, and the real path is
  always the one opened first.

No launch arguments carry the tour id (Eigenheim's Mac lost them in the sandbox).

## Where tours live

- Über wimg › Neuigkeiten: a "Zeig's mir" button on the release that
  introduced the feature (release → tour id map in `tours/index.json`).
- Einstellungen › "Zeig's mir": the permanent list of all tours, so a tour is
  never only on one release note.
- Über wimg › Häufige Fragen: the same list on top, filtered by the question search.
- Suche: every tour is a page result (its title, "Zeig's mir", and the
  `words` field of the tour JSON), so "gehalt" finds the Gehaltsmonat tour.

## Order

1. This plan. ← done
2. libwimg: `tour.zig`, `practice.zig`, `seed.zig` + C ABI + tests, `check-tours.ts`.
3. Android: practice process, overlay, the Unkategorisiert tour, entry points.
4. iOS: the same tour.
5. Judge it before building tour two. wimg sends nothing home, so "is it used"
   can only come from testers and reviews: ask the Testers Community and two or
   three people directly.
