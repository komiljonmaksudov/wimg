# Unemployment benefit showed up as a reference number

## What we saw
On the Poco, a credit from the Arbeitsagentur was titled with its reference
("0…/…/… 26.11.26-…"), a freenet direct debit with "Kd.… Wir sagen Danke.".
In Gehaltsmonat the payer could only be picked by that number.

## How we measured
A python-fints fetch of the last 7 days (`~/Desktop/fints-lightning-talk/probe_names.py`)
printing per booking only the amount, the first 30 characters of the reference and
where a name sits in the CAMT (camt.052.001.08, Comdirect).

## Cause
wimg took the description from `<Ustrd>` only. The name is in
`RltdPties/Cdtr/Pty/Nm` (debits) or `RltdPties/Dbtr/Pty/Nm` (credits), upper case,
cut into 27-character pieces joined by a space ("ARBEIT-SE RVICE-HAUS"). For
Hetzner and Fly.io the name is "KLARNA BANK AB", the payment service in between.

## Fix
The CAMT parser puts the name in front, "NAME · text", when the text doesn't
already start with it, it isn't a card payment, and the name isn't Klarna. The
piece breaks of upper-case names are removed, XML entities decoded. The id is
still hashed from the text alone, and recurring and salary keys skip the name
(`booking.withoutName`), so older bookings keep their ids and keys. The title
also drops a SEPA "End-to-End-Ref" tail.

## Proof
Unit tests with invented names shaped like the probe's output; all libwimg tests
pass. Not yet seen in the app: needs a release (the Poco runs the Play build).

## Lesson
The reference text is not the payer. Before trusting one CAMT field for row
titles, print which fields a real answer fills.
