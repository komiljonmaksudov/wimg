# Should wimg become a bank? (2026-12-11)

The question: instead of reading other banks forever, build a bank (or neobank)
of our own — by the community, for the community, open source in spirit like
Vim, connected to your AI agents, maybe not even a "bank" at all. Revenue from
a subscription that gives members more than basic banking.

Analysis by a research agent (Fable 5.2, high effort, with web sources), kept
as written. Facts as of 2026-12-11; see "Where the facts are uncertain" at the
end before relying on a number.

**Short verdict:** No bank, and no licence of any kind for now. The
agent-connected part of the idea is the valuable part, and wimg can build it
without a licence. The part that holds people's money cannot be done by one
person: the law requires at least two approved managers and €5m, and realistic
costs are several times that.

## 1. Why banking is complex

The complexity comes from one fact: a bank holds other people's money and lends
it out. Everything else follows.

- **Deposit-taking is a licensed activity.** Taking repayable money from the
  public without a licence is illegal, however good the intentions. Vim can be
  free because it never holds anyone's money; open-sourcing the code doesn't
  remove the custody problem.
- **Capital and liquidity (CRR/CRD).** A CRR credit institution needs at least
  €5m initial capital ([§33 KWG](https://lxgesetze.de/kwg/33)), then ongoing
  capital ratios and liquidity buffers. The €5m is a legal floor, not a budget.
- **Licensing.** You apply at BaFin and the ECB decides. The legal limit is 6
  months from a complete application and 12 at most
  ([ECB](https://www.bankingsupervision.europa.eu/banking/authorisation/html/index.en.html));
  KPMG puts the real process at 12–18 months
  ([KPMG](https://klardenker.kpmg.de/financialservices-hub/die-gruendung-einer-bank-ein-leitfaden-fuer-angehende-finanzunternehmen/)),
  after preparation. A bank needs at least two full-time managers with banking
  experience (§33 KWG, from the statute, not re-checked).
- **Deposit guarantee.** €100,000 per person per bank, funded by bank
  contributions ([BaFin/EdB](https://edb-banken.de/en/what-we-do)).
- **AML/KYC.** Identity checks, transaction monitoring, sanctions screening and
  suspicious-activity reports. This is where N26 and Solaris got into trouble.
- **Rails.** SEPA settles through central bank accounts (TARGET). Card schemes
  need a licensed issuer or a sponsor bank.
- **Fraud liability.** The institution refunds unauthorised payments first and
  argues later.

**What protects people:** the licence requirement, capital and liquidity rules,
the deposit guarantee, safeguarding, fraud refunds.

**What works as a moat:**
- Compliance cost doesn't shrink for small banks.
- The management and "fit and proper" requirements exclude solo founders.
- The card-scheme duopoly.
- Non-banks get no central bank account for safeguarding customer funds
  ([ECB, 2024](https://www.ecb.europa.eu/press/intro/news/html/ecb.mipnews240719.en.html)).

Most rules are both protection and moat.

## 2. The licence ladder

| Step | Lets you | Capital | Time and cost |
|---|---|---|---|
| Software only (wimg today) | Read via FinTS on the user's device | none | none |
| AISP (§34 ZAG) | Read accounts via PSD2 APIs | none; liability insurance ([§36 ZAG](https://www.gesetze-im-internet.de/zag_2018/__36.html)) | months; data passes your server |
| PISP | Trigger payments from others' accounts | €50k (from memory of §12 ZAG) | similar, plus security audits |
| Payment institution | Payment accounts, transfers | €125k ([§12 ZAG](https://www.gesetze-im-internet.de/zag_2018/__12.html)) | 6–18 months (consultancy estimate) |
| E-money institution (EMI) | Stored balances, IBANs, cards via sponsor | €350k | at least 9 months ([Forvis Mazars](https://www.forvismazars.com/de/en/services/consulting/management-consulting/regulatory-compliance/das-antragsverfahren-bei-der-bafin)) |
| Full bank | Deposits, lending, deposit guarantee | €5m minimum | 12–18 months plus preparation |
| Cooperative bank (eG) | Same as a bank | same €5m, raised as member shares | same, plus auditing association and protection scheme |

- **EMI cost.** One consultancy estimates €55k–140k for year one in Lithuania,
  excluding capital ([Zitadelle](https://www.zitadelleag.com/services/payment-licensing/lithuania-emi)).
  A vendor figure, not an official one.
- **EMI limits.** No lending from customer money, no deposit guarantee, and
  customer funds must sit at a bank. An EMI still depends on a bank.
- **Cooperative route.** It changes who owns the bank, not what the bank must
  satisfy. Not a shortcut.
- **Banking-as-a-Service (Solaris, Swan, Treezor, Unit in the US).** The
  partner holds the licence and you build the product. Nearly everyone starts
  here because it turns years and millions into months and a monthly fee.
  Swan's listings show €900–2,990 a month; sources conflict
  ([Swan](https://swan.io/pricing)).

## 3. Precedents

**Community and ethical banks**
- **GLS Bank**: founded 1974 as a cooperative. In 2025: 388,217 customers,
  about 154,000 members, €11.6bn balance sheet
  ([GLS](https://www.gls.de/media/PDF/Presse/2026_02_26_Bilanzpressekonferenz_GLS_Bank_FINAL.pdf)).
  Proof that it works, over 50 years.
- **Ökobank**: a cooperative that fell after three large loan defaults; GLS
  absorbed it in 2003
  ([Tagesspiegel](https://www.tagesspiegel.de/wirtschaft/okobank-das-alternative-geldhaus-ist-gescheitert-und-muss-seine-eigenstandigkeit-aufgeben-688972.html)).
- **Bank für Gemeinwohl (Austria)**: the closest to this idea. About 6,000
  members put in roughly €4.2m. It needed about €6m to apply and €15m to
  launch; in 2018 the regulator refused even the first-step payment licence
  ([Der Standard](https://www.derstandard.at/2000072710815/gemeinwohl-gegen-goliath-schwerer-rueckschlag-fuer-ethikbank),
  [geldmarie](https://www.geldmarie.at/ad-hoc/18016911-bank-genossenschaft-fuer-gemeinwohl-versus-fma.html)).
- **Fidor**, the "community bank": sold to BPCE and wound down in 2023
  ([vzhh](https://www.vzhh.de/themen/finanzen/fidor-bank-stellt-geschaeftsbetrieb-ein)).
- **Tomorrow**: still runs on Solaris, no licence of its own
  ([Tomorrow](https://support.tomorrow.one/en/support/solutions/articles/15000012003-are-you-really-a-real-bank-)).

**Neobanks that got their own licence**
- **N26**: started on Wirecard Bank, own licence July 2016
  ([N26](https://n26.com/en-de/blog/2-years-banking-license-n26)). In December
  2025 BaFin again found serious deficiencies and installed a special monitor;
  the founders have left management
  ([IT-Finanzmagazin](https://www.it-finanzmagazin.de/schon-wieder-bafin-ruegt-gravierende-maengel-bei-n26-und-untersagt-kreditneugeschaeft-in-den-niederlanden-237741/)).
- **bunq**: licence 2014, the founder paid from his own pocket; sources give
  €45m to over €100m ([Wikipedia](https://en.wikipedia.org/wiki/Bunq)).
- **Monzo**: about £35m raised by its full licence in 2017
  ([Monzo](https://monzo.com/blog/2017/04/05/banking-licence)).
- **Revolut**: a UK bank only since March 2026
  ([Revolut](https://www.revolut.com/en-AT/news/revolut_launches_uk_bank/)).

**Open source in spirit**
- **GNU Taler** is the real "Vim of payments": the software is free and only
  the operation is licensed. GLS withdrew as its euro issuer in January 2026. A
  new Taler Operations AG in Bochum is reported to be seeking an EMI licence
  and investors of €50k or more. Secondary sources only, no BaFin confirmation
  ([report](https://zeli.app/de/story/50197404)).

**Agent-native**
- **Mercury**: on partner banks for years; conditional US charter approval in
  April 2026, with a reported $300m capital condition
  ([OCC](https://www.occ.treas.gov/topics/charters-and-licensing/interpretations-and-decisions/2026/cd1372.pdf),
  [S&P](https://www.spglobal.com/market-intelligence/en/news-insights/articles/2026/9/us-bank-charter-approvals-more-than-double-2025-levels-as-fintechs-lead-surge-106023885)).
- **Column**: bought an existing small bank (from memory, not re-checked).
- **Stripe**: seeking limited charters, not a full bank
  ([TechCrunch](https://techcrunch.com/2025/04/08/no-stripe-is-not-becoming-a-bank/)).
- **Agent payments** (Visa Intelligent Commerce, Mastercard Agent Pay, the
  Stripe/OpenAI protocol, x402, Google AP2) all run on existing licensed rails
  ([Mastercard](https://www.mastercard.com/news/europe/en/perspectives/en/2026/europe-is-building-the-foundations-for-trusted-agentic-commerce/)).
- **Banks adding MCP servers:** Danske
  ([The Paypers](https://thepaypers.com/fintech/news/danske-bank-pilots-mcp-server-for-corporate-ai-banking-access)),
  Griffin, Grasshopper, Meow
  ([TNW](https://thenextweb.com/news/meow-technologies-agentic-banking-ai-agents)).
- Nobody needed a new bank to be agent-native. The agent layer is the cheap part.

**Failures**
- **Solaris**: worth $1.6bn in 2021, then a rescue. SBI holds 99.69%, BaFin
  must approve new clients, two clients make up about 80% of revenue
  ([tech.eu](https://tech.eu/2026/06/05/huge-wave-coming-over-financial-services-industry-says-boss-of-europes-first-ai-native-bank/),
  [dealroom](https://dealroom.co/news/163810-solaris-valuation-rebounds-to-500m-fueling-co-founder-s-suit-against-sbi/)).
  Trade Republic left for its own licence in 2023; Vivid also moved to its own.
- **Synapse** (US): middleware between fintechs and banks. Ledgers didn't
  match; $65–96m of customer money was missing
  ([NBC](https://www.nbcnews.com/business/consumer/-no-money-thousands-americans-see-savings-vanish-synapse-fintech-crisi-rcna181419)).
- Lesson: sitting on a bank is fragile, but the fragility is in ledgers and
  compliance, which you would own entirely as a bank.

## 4. Can you replace the stack without being a bank?

- **Stablecoins under MiCA.** A euro stablecoin may only be issued by a bank or
  an EMI ([MiCA Art. 48](https://www.esma.europa.eu/publications-and-data/interactive-single-rulebook/mica/article-48-requirements-offer-public-or)).
  Same ladder, with reserves partly in banks.
- **EMI wallet.** Possible, but funds sit at a bank, cards need a sponsor, no
  deposit guarantee.
- **Direct rail access for non-banks.** The Eurosystem decided to let non-bank
  payment firms into TARGET, start planned for October 2025. Go-live not
  confirmed.
- **Digital euro.** Council and Parliament reached a provisional deal on
  10 December 2026.
  - All payment service providers may distribute it, including e-money
    institutions ([eunews](https://www.eunews.it/en/2026/12/10/european-parliament-and-council-reach-agreement-on-the-digital-euro/)).
  - Basic services are free. The ECB sets the holding limit; about €3,000 has
    been discussed.
  - A pilot is planned for the second half of 2027; the 2029 issuance target
    was dropped ([Cointelegraph](https://cointelegraph.com/news/eu-council-parliament-reach-deal-digital-euro-rules)).
  - The first real non-bank wallet role with central bank money behind it. It
    still needs a payment or EMI licence, wallets link to a bank account, and
    formal adoption is pending.
- **PSD3/PSR.** Not yet in the Official Journal in any source found; would
  apply around late 2028
  ([Addleshaw Goddard](https://www.addleshawgoddard.com/en/insights/insights-briefings/2026/financial-regulation/financial-regulation-in-the-know-payments-september-2026/psd3-new-era-eu-payment-services-regulation/)).

So "without a bank" really means "with a smaller licence, on top of banks or
the central bank".

## 5. Fit with wimg, and a staged path

One person with no funding cannot legally run any of the licensed steps. But
wimg already has what the agent-native products lack: the user's data from
every bank, on the user's device, readable by an agent.

- **Stage 0 — now, €0.** Make wimg the agent layer over the banks people
  already have. Richer MCP read tools: budgets, recurring payments, forecasts,
  "what changed this month". Measure whether anyone connects an agent.
- **Stage 1 — 6–18 months, a few hundred active users.** Payments without
  holding money: the agent drafts a SEPA transfer, wimg sends it over FinTS
  from the phone, the user approves it in the bank's TAN app. Desktop FinTS
  programs have long done this without a licence, because the vendor never
  touches credentials or orders (no explicit BaFin statement found). BaFin's
  test for payment initiation is transmitting payment orders
  ([BaFin ZAG guidance](https://www.bafin.de/ref/19579218)); a server-side MCP
  that triggers payments would likely cross that line. Get a written legal
  opinion before shipping.
- **Stage 2 — thousands of paying members.** Partner rather than license:
  offer the agent interface to GLS, Taler Operations, or a BaaS provider. Needs
  a company and someone who owns compliance.
- **Stage 3 — co-founders with banking and compliance experience, plus
  €1–2m.** A payment or EMI licence, timed for PSD3 and the digital euro (2028
  or later). A digital-euro wallet is the natural target.
- **Stage 4 — a bank.** Only as a cooperative with thousands of members and
  €15m or more. Not on the horizon.

**What a subscription can honestly sell:** hosted sync and MCP, agent features
(monthly review, price-rise alerts, drafted transfers), a supporter membership.
Not "banking". At €3 a month, 1,000 members is about €36k a year before store
fees: a part-time income, not a licence budget.

## If I were you

Keep the mission and drop the bank. Build what the idea was actually about:
banking that agents can use, owned by the user, on top of the accounts people
already have.

Low-cost next steps:
1. Add three to five MCP read tools and count how many users connect an agent.
2. Prototype an agent-drafted, user-approved FinTS transfer against your own
   account.
3. One hour with a ZAG lawyer on two questions: device-side payment
   initiation, and whether server-side MCP decryption touches
   account-information rules.
4. Email Taler Operations and GLS's innovation team; wimg is a natural client
   for both.
5. Read the digital euro text when it is published and note what a wallet
   provider needs.

## Where the facts are uncertain

- TARGET access for non-banks: go-live not confirmed.
- PSD3/PSR: publication date not confirmed.
- Taler's BaFin application: secondary sources only.
- Swan and EMI cost figures: vendor numbers that conflict.
- Mercury's $300m condition: from one garbled S&P snippet.
- Digital euro details: press reports of a one-day-old provisional deal.
- Licence-free device-side payment initiation: the agent's reading, not a BaFin
  statement.
- From memory, not re-checked: the PISP €50k figure and the Column purchase.
- No recent founding of a new German cooperative bank found; absence of
  evidence only.

## Related

- `.claude/rules/banking-aggregators.md` — PSD2/AISP research (Nov 2026),
  Enable Banking (Finnish; asked about a free own-accounts API, no answer).

## Open questions to explore

- Which MCP tools would you yourself use weekly? Start there.
- Does any wimg user connect an agent at all? (Count it before building more.)
- Transfer prototype: which FinTS segment (HKCCS, SEPA single transfer) and how
  does the TAN step look for Comdirect?
