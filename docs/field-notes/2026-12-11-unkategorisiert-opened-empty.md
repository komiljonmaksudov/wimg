# Unkategorisiert opened empty for a while

## What we saw
Übersicht › Unkategorisiert sometimes showed an empty page for a noticeable time before the list appeared, on Android and iOS.

## How we measured
A timing log around libwimg's lock (wait and hold per call, every thread) and on the page (first frame to list), on the emulator with 5,000 made-up bookings, release-like `bench` build and debug build. The query itself, timed in libwimg on the Mac: 7 ms over 8,000 bookings, 0.6 ms for one month.

## Cause
Not the query. Every call into libwimg goes through one lock, and the page keeps nothing from before, so it draws empty until its call gets the lock. At start (and after any change) Home, the Umsätze and Rückblick preloads and the widget writer each read every booking and **decoded the JSON while holding the lock**: 0.6–0.9 s each in the bench build, 1–2.4 s in debug. A tap in that window waited about 1 s on the emulator, more on a phone. On Android the fetch on open (bank fetch older than 4 h) is worse: bank calls hold the lock for the whole network round trip.

## Fix
- Home loads the Unkategorisiert list for the period it shows with its own data; the page starts from that (Android `ScreenCache`, iOS `UncatCache`).
- The full transaction list is copied under the lock and decoded after it (both apps).
- Android: the widget writer takes today's sum and count from `getSummaryRange(today, today)` instead of decoding every booking; Home no longer loads twice at start (once in `remember`, again in its effect).

## Proof
Emulator, bench build, tap 2 s after opening: before, `cache=false`, list after ~1 s of waiting; after, `cache=true`, the list is on the first frame. iOS `TourWalkthrough` UI test passes (it goes through the page).

## Lesson
With one lock in front of libwimg, the cost of a call is its hold time, and decoding is part of it unless it is moved out. A page that starts from nothing shows every wait as an empty screen: load what the next tap needs together with the page that offers it. Still open: bank calls hold the lock across the network (needs FinTS state and scratch memory of its own in libwimg).
