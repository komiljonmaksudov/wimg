# TestFlight — wimg iOS

> **Local Xcode archives no longer work.** Apple requires iOS 26 SDK
> (Xcode 26 + macOS 26) for all App Store Connect uploads. Builds now run
> on GitHub Actions `macos-26` runners — see [`ci-testflight.md`](ci-testflight.md).

## Prerequisites

- Apple Developer account (paid, $99/year)
- App registered in App Store Connect (Bundle ID: `com.wimg.app`)
- App Store Connect API key configured as GitHub secrets — see `ci-testflight.md`

## Upload a New Build (via CI)

1. Run `./scripts/release.sh patch --push` (bumps `MARKETING_VERSION` together
   with the Android `versionName`, tags, pushes). CI sets
   `CURRENT_PROJECT_VERSION` to a Unix timestamp on every build.
2. Wait ~10-15 min for CI to archive + upload, then another 5-15 min for
   Apple to process the build.
3. App Store Connect → TestFlight → your test group → Builds → **+** → select
   the new build.

## First-Time Setup (already done)

1. Register Bundle ID at developer.apple.com/account/resources/identifiers
2. Create app in App Store Connect (appstoreconnect.apple.com)
3. Create internal test group (TestFlight → Internal Testing → +)
4. Add testers by Apple ID email
5. Testers install the TestFlight app on their iPhone and accept the invite

## Encryption Compliance

Decided 2026-11-20: libwimg encrypts sync data itself (XChaCha20-Poly1305, a
standard algorithm not provided by iOS); wimg is not offered in France, so Apple
needs no documentation and keeps none (its "App Encryption Documentation" form
saves nothing for that answer). `ITSAppUsesNonExemptEncryption: true` then made the
upload fail ("Invalid Export Compliance Code", v1.0.0), so the key is left out:
each uploaded build shows "Missing Compliance" in App Store Connect; answer
"standard encryption algorithms instead of, or in addition to, Apple's" and not
in France. TestFlight testers get a build only after that answer.
Since 2026-12-04 CI answers it: the `ios-compliance` job waits for Apple to
process the build and attaches the newest approved declaration with that answer
(`scripts/asc-encryption.ts`, App Store Connect API). That answer creates no
declaration (1.0.6, 2026-12-11: none found), so the script then copies
`usesNonExemptEncryption` from the newest build answered by hand onto the new
build. If neither works (API change), it warns and the answer is given by hand.
Since 2026-12-09 the same job also runs `scripts/asc-appstore.ts`: creates the
App Store version, attaches the build, sets "What's New" from
`docs/play-whats-new/` and submits for review (automatic release after
approval), only when the notes are for this version. Listing and
answers: `docs/app-store-listing.md`.

## Notes

- Internal testing: up to 100 testers, no Apple review, builds available immediately after processing
- External testing: up to 10,000 testers, first build requires beta review (~24h)
- Privacy manifests: `wimg/PrivacyInfo.xcprivacy`, `wimgWidget/PrivacyInfo.xcprivacy`
  (UserDefaults reasons CA92.1 + 1C8F.1; keep the collected data in step with App Privacy)
- `embed: false` for libwimg.xcframework — it's a static library (.a), linked at compile time
- App icon must be 1024x1024 PNG with no alpha channel
- iPhone only (`TARGETED_DEVICE_FAMILY: "1"`, 2026-11-20): no iPad screenshots or iPad review
