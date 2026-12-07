> **DRAFT FOR LAWYER REVIEW — not legal advice, not yet in force.**
> Prepared 2026-12-08 from what the app's code actually does (build 1.0.1 (4) plus the
> `audit/pre-release-fixes` branch). Items in **[brackets]** need a decision or a fact
> only you can supply. Replaces `PRIVACY.md` (dated August 18, 2026) once approved.

# Privacy Policy — Receipts4Tax

**Last updated:** [date of publication]

Receipts4Tax ("the app") is published by **DATA TECHNOLOGY GROUP INC.** ("we", "us"),
10752 Rogueriver Bnd, Tustin, CA 92782, United States.

**The short version:** your receipts are stored on your own iPhone. We do not run servers,
we have no user accounts, and we never receive your receipts, amounts or business details.
The only times data leaves your phone are the ones you choose, listed below.

## 1. What the app stores, and where

Everything you record is stored **only on your device**, in the app's storage and in a
container shared with the app's Share Extension:

- receipt photos and PDFs, and any extra pages you attach;
- the details read from them or typed by you — vendor, date, amount, currency, exchange
  rate, category, business type, comments and notes;
- your categories, settings and preferences;
- a short "fingerprint" of each receipt's printed numbers, used only to spot the same
  receipt saved twice.

Receipts and their spreadsheet (CSV) logs are visible in the iOS **Files** app under
*On My iPhone → Receipts4Tax*.

**Backups.** Receipt photos are excluded from iCloud and computer device backups on purpose.
The app makes its own backup archive (Settings → Archive & Backup), about once a week by
default. That archive is kept on your iPhone; it is copied off your phone only if your
iPhone's iCloud Backup is on, or if you save a copy elsewhere yourself (for example to
iCloud Drive). **If you lose your phone without an off-phone copy, your receipts cannot be
recovered — by you or by us.**

**Deleting.** Deleted receipts go to *Recently Deleted* and are erased automatically after
30 days, or at once if you empty it. Deleting the app removes everything it stored on your
device. Backup archives you copied elsewhere are yours to delete.

## 2. When data leaves your device

| When | What is sent | To whom | Your choice? |
|---|---|---|---|
| Reading a receipt with **Apple On-Device** (the default) | Nothing | — | — |
| Reading a receipt with a **cloud AI provider** you set up | The receipt image or its recognised text | The provider you chose: Anthropic, OpenAI, Google (Gemini), Perplexity or Microsoft (Azure) — under **your own** API key and account | Yes — off unless you add a key |
| Converting a foreign-currency receipt to your home currency | A date and two currency codes (e.g. "2026-11-27, INR, USD"). **No receipt content.** Like any website, the service sees your device's IP address | Frankfurter (api.frankfurter.dev), a free service publishing European Central Bank rates | Happens automatically when a receipt's currency differs from yours |
| Subscribing | Handled entirely by Apple (App Store). We receive no payment or card details | Apple | Yes |
| Sharing a receipt | Whatever you share | Whoever you send it to, through iOS sharing | Yes |

When you use a cloud AI provider, **that provider's terms and privacy policy govern the data
you send**, under your own account with them; we are not a party to that exchange and never
see it. Their policies: Anthropic <https://www.anthropic.com/legal/privacy>, OpenAI
<https://openai.com/policies/privacy-policy>, Google <https://policies.google.com/privacy>,
Perplexity <https://www.perplexity.ai/hub/legal/privacy-policy>, Microsoft
<https://privacy.microsoft.com/privacystatement>. These providers are based outside India
(mostly in the United States) — see section 6.

**API keys** you enter are stored in the iOS Keychain on your device and sent only to the
matching provider. You can remove them in Settings.

## 3. What we do not do

No analytics, advertising, tracking or crash-reporting software. No user accounts. No
selling or sharing of personal information. We do not receive your receipts, so we cannot
read, use, sell or lose them. [If you later add crash reporting or any server, this section
must change before that build ships.]

## 4. Permissions

- **Camera** — only to photograph a receipt when you choose to.
- **Photos** — the system photo picker; the app sees only the images you pick.
- [Only once "Check a Bill" ships — it is switched off in this release
  (`AppConstants.billItemizationEnabled = false`):] **Contacts** — only if you use "Check a
  Bill" quick-send: you pick one person in the system contact picker, and only that name and
  number are saved, on your device.

The app does not ask for location, microphone, health or tracking permission.

## 5. Your choices and rights

Because your data stays on your device, you control it directly: view, correct, export
(Files app or Archive & Backup) and delete it in the app at any time, and stop all
automatic transfers by keeping Apple On-Device extraction and removing any cloud API keys.

To ask us anything about your privacy, or to make a request under the laws below, write to
**[privacy contact email — e.g. privacy@dtgincorp.com; currently dtgincorp@gmail.com]** or use
*Settings → Help & Privacy → Contact Support* in the app. We will reply within
**[30 days — confirm with lawyer]**. Since we hold none of your receipt data, most requests
can be completed by you in the app; we will explain how.

## 6. India — Digital Personal Data Protection Act, 2023 and DPDP Rules, 2025

[Lawyer to confirm whether DATA TECHNOLOGY GROUP INC. is a "Data Fiduciary" for this app at
all, given it processes no personal data on its own systems. The text below is written to be
safe if it is.]

- **What personal data and why:** receipt photos and details you record, stored on your
  device to keep your expense and tax records; the optional transfers in section 2, each for
  the purpose stated there.
- **Consent:** the app shows a notice before your first receipt is saved [to be built — see
  the consent notice draft]. Sending receipts to a cloud AI provider happens only after you
  add your own key, which you can remove at any time in Settings — withdrawing is as easy as
  giving consent. Withdrawal does not affect processing already done.
- **Transfer outside India:** cloud AI providers and the exchange-rate service are located
  outside India (mainly the United States and the European Union).
- **Your rights:** to access information about your data, to correction and erasure, to
  nominate another person to exercise your rights, and to grievance redressal. Most of these
  you can do yourself in the app (section 5).
- **Grievance Officer:** [name], DATA TECHNOLOGY GROUP INC., [email], [address/phone]. We will
  respond within [the period the Rules require — lawyer to confirm].
- **Data Protection Board of India:** if you are not satisfied with our response, you may
  complain to the Data Protection Board of India [link to the Board's portal].
- **Age:** Receipts4Tax is intended for adults **18 and over**. We do not knowingly process
  the personal data of anyone under 18.

## 7. United States — California (CCPA/CPRA) and other state laws

- **Categories of personal information we collect:** none. Information you record stays on
  your device and is not received by us.
- **Sale or sharing:** we do not sell or "share" (for cross-context behavioural advertising)
  personal information, and have not in the past 12 months.
- **Sensitive personal information:** we do not collect it.
- **Your rights** to know, delete, correct and opt out, and not to be discriminated against
  for using them, can be exercised through the contact in section 5. Because we hold no data
  about you, we will confirm that and explain how to delete data on your device.
- [Lawyer: confirm whether CCPA thresholds even apply to the company; keep this section
  either way for transparency.]

## 8. Children

Receipts4Tax is a record-keeping tool for adults (18+) and is not directed at children.

## 9. Retention

We retain nothing, because we receive nothing. On your device, receipts are kept until you
delete them; the app never deletes a receipt on its own, except that items you delete are
erased from Recently Deleted after 30 days.

## 10. Changes

We will update this page and the date at the top, and note material changes in the app's
release notes.

## 11. Contact

DATA TECHNOLOGY GROUP INC., 10752 Rogueriver Bnd, Tustin, CA 92782, United States —
[privacy/support email].
