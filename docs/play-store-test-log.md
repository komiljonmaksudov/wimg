# Closed test log (Google Play)

Material for the production-access form: what testers did and said, what
changed, and which build shipped it. One line per event. Rules and draft
answers: [play-store-listing.md](play-store-listing.md).

Track "Closed testing – Alpha", testers via Testers Community (15 testers,
Google Group `testers-community@googlegroups.com`, 16-day program), feedback
channel dev@ (Play). Goal: at least 3 updates during the test, each with
release notes that name the change.

## Builds

| Date | Version (code) | What changed | Why |
| --- | --- | --- | --- |
| 2026-11-17 | 0.9.11 (116) | First test build: demo month as a salary month, English throughout (dates, wording), first start without flicker, phone language, 2×2 widget, merchant names for card payments, price-rise notification, squirrel moments, back through places, bank login says it goes straight to the bank | Own pass before the test (developer's phone, emulator, English sweep) |
| 2026-11-18 | 0.9.12 (117) | Statement files and Revolut import, category change moves the merchant's uncategorised bookings, calmer filter, bank search, rules fix | Tester feedback (Revolut, bank search) and own test |
| 2026-11-18 | 0.9.13 | New search with the total, pages by name, filter by amount / recurring / hidden | Own design pass (briefs 19, 21) |
| 2026-11-20 | 0.9.14 / 1.0.0 | Long first bank fetches no longer fail, bank texts sent as ISO-8859-1 (PINs and TAN media with special characters), CAMT asked first, privacy policy in English | Developer's own bank test |
| 2026-11-24 | 1.0.2 | "wimg empfehlen" and "Bei Google Play bewerten" in Über wimg | Testers Community report |
| 2026-12-01 | 1.0.4 | Bookings show who paid or was paid instead of a reference number, balance after pending bookings, a salary a week late asks whether the income changed, month widget fixed for a late salary | Developer's own use (late salary, unemployment benefit shown as a number) |
| 2026-12-03 | 1.0.5 | More automatic categories (cut words still match, PayPal and Klarna show the shop, ~85 new rules), Uncategorised sorted by merchant with one tap per merchant, payer names for MT940 banks, salary questions on iOS, "Kein Gehalt seit …" note | Developer's own use (94 % of a period uncategorised, rent standing order, unemployment benefit as income) |

## Form answers (paste into "Apply for production")

Applied 2026-12-02 13:53; Google reviews in about 7 days.

- **How did you recruit testers?** Through a testing community (Testers Community, 15 testers) and a few friends.
- **How easy was it to recruit?** Easy through the community; friends with a German bank were harder to find.
- **Describe the engagement.** Testers used every screen with demo data: overview, transactions with search and filters, recurring payments, monthly review, adding a cash entry, settings and the home screen widgets. Connecting a bank needs a German online-banking login, so I tested that myself with my own account (Comdirect, TAN and app approval, the daily background fetch). Friends tried importing statement files and a Revolut CSV.
- **Feedback and how you collected it.** Through Play's private feedback, WhatsApp and the testing service's report. Testers asked for Revolut import, a better bank search, clearer button wording, and share and rate options. The report found no crashes on any device.
- **Who is the app for?** People in Germany who want to see where their money goes without giving a third-party service their bank login. Everything stays on the phone.
- **How is it valuable?** It fetches bookings straight from the bank (FinTS), sorts them into categories, finds fixed costs and shows what is left until the next salary, with no account and no server holding the data.
- **Expected installs in the first year:** 1,000–10,000.
- **What changed based on the test?** Revolut and statement-file import, bank search with big banks first, renamed sign-in button, share and rate in Über wimg, fixes for long first bank fetches and special characters in PINs, payer names instead of reference numbers. Six updates shipped during the test (0.9.12 to 1.0.4).
- **How did you decide it is ready?** No crashes in the tester report, every tester request answered, and I use it daily with my own bank.

## Next update: "What's new" for Play (paste with the release)

DE:
- Kontoauszüge (MT940, CAMT) von jeder Bank und Revolut-CSV importieren
- Eine Kategorie für einen Umsatz gilt auch für die unsortierten Umsätze desselben Händlers
- Ruhigerer Filter in Umsätze
- Bankensuche: ING und große Banken zuerst
- Kategorien werden nicht mehr aus Wörtern wie „BELASTUNG“ gelernt

EN:
- Import bank statements (MT940, CAMT) from any bank, and Revolut CSV files
- A category given to one transaction also sorts the merchant's other uncategorised ones
- A calmer filter in Transactions
- Bank search: ING and big banks first
- Categories are no longer learned from words like "BELASTUNG"

GitHub release, add on top: "This APK has a new permanent signature. Uninstall the old wimg once (turn on Sync or save a backup file first), then install this one; later updates install over it."

## Feedback

| Date | From | What they said | What changed (build) |
| --- | --- | --- | --- |
| 2026-11-17 | Tester (friend, WhatsApp) | "Ich habe schon wimg" should read "Ich nutze wimg schon" | Button and Sync texts renamed (next update) |
| 2026-11-17 | Tester (friend, WhatsApp) | Searching "ing" puts ING far down the bank list; sort by how common a bank is | Search ranks name start, then word start, then BLZ, then contains; big banks first, also with an empty search (next update) |
| 2026-11-17 | Tester (friend, WhatsApp) | Wants to import Revolut ("Mit Revolut CSV") | Revolut CSV import built from the documented format, English and German headers (next update) |
| 2026-11-24 | Testers Community (report, 15 testers) | No crashes or bugs on any device. Suggested: share and rate options, exit confirmation on Back, a walkthrough, a longer description | "wimg empfehlen" and "Bei Google Play bewerten" in Über wimg (also on iOS). No exit dialog (Android's back guidelines advise against it), no extra walkthrough (onboarding + demo data already), description kept (already full) |
| 2026-11-17 | Developer | Learned rules "BELASTUNG"/"KARTENVERFÜGUNG" filed whole kinds of bookings into one category | Rules learned from the merchant only; bad rules removed on start (next update) |

## Pre-launch reports

| Date | Build | Issues | Fixed in |
| --- | --- | --- | --- |
