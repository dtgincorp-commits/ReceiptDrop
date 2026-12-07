> **DRAFT FOR LAWYER REVIEW — not legal advice.** For the DPDP Act, 2023 and DPDP Rules, 2025.
> First question for the lawyer: does DATA TECHNOLOGY GROUP INC. need a consent notice at all,
> given the app keeps receipts only on the user's phone and we receive nothing? If yes, this
> is the text; it is not built into the app yet (it would be one screen, shown once, before
> the first receipt is saved — and re-shown when a cloud AI provider is first switched on).

# Consent notice (in-app, standalone screen)

**Before you start — how Receipts4Tax uses your information**

Receipts4Tax keeps your receipts **on this iPhone**. DATA TECHNOLOGY GROUP INC. does not
receive them.

**What is kept on your phone, and why**
- Receipt photos and PDFs — to keep a copy of each receipt for your records.
- Vendor, date, amount, currency, category and your notes — to organise and total your
  expenses and to export them for your accountant.

**What can leave your phone — only if you allow it**
- *Reading receipts with a cloud AI service (optional, off by default):* if you add your own
  API key for Anthropic, OpenAI, Google, Perplexity or Microsoft, each receipt is sent to that
  company to be read. These companies are **outside India** (mainly in the USA).
- *Exchange rates:* to convert a foreign-currency receipt, the app asks a rates service
  (Frankfurter, in the EU) for one date's rate. Only the date and currency codes are sent —
  never your receipt.

**Your choices**
- You can withdraw consent at any time, as easily as you gave it: remove an AI key in
  Settings, or delete receipts or the whole app.
- You can see, correct, export or delete your records yourself in the app.
- Questions or complaints: our Grievance Officer, [name], at [email]. If you are not
  satisfied, you can complain to the **Data Protection Board of India** [link].
- Receipts4Tax is for people **18 and over**.

Full privacy policy: [link]

[ **I agree** ]   [ Not now ]

---

*Implementation notes (for the developer, not the user):* show it once per install before
the first save; "Not now" must still let the user browse but not save; record the consent
date on the device; add "Withdraw consent / review notice" under Settings → Help & Privacy;
re-show the cloud-AI paragraph as its own consent when a provider key is first added.
