# Receipts4Tax — security checklist

Last checked: **2026-12-11**, against build **1.0.2 (11)** (`61bb497`).
Update this file whenever an item changes, the same way as `RELEASE_CHECKLIST.md`.

☑ = done and verified · ☐ = still to do · ◐ = optional / decide later

---

## 1. What the app is (why many risks don't apply)

1. No server, no login, no user accounts: nothing to break into remotely.
2. Receipts are stored only on the iPhone: photos and CSV files in Files → On My iPhone → Receipts4Tax.
3. Reading receipts happens on the phone (Apple's on-device model and text reader).
   Cloud AI is switched off for 1.0: `AppConstants.cloudAIEnabled = false` (`Shared/AppConstants.swift:149`).
4. The only internet calls made in 1.0:
   - exchange rates from `api.frankfurter.dev` (European Central Bank rates; only dates and currency codes are sent);
   - Apple's App Store for the subscription;
   - links the user taps: the privacy policy, the support page, and Apple's subscription page.

## 2. Done and verified

### Secrets and keys
1. ☑ **No API keys, passwords or private keys in the code.** Scanned 2026-12-11.
2. ☑ **None in git history either.** All 352 commits were scanned on 2026-12-11. Repeat the scan before each release (section 5).
3. ☑ **None in the app sent to Apple.** The 1.0.2 (11) app bundle was scanned: no keys, certificates or secret files.
4. ☑ **The app ships with no key of its own.** If cloud AI comes back, each user enters their own key, which is stored only in that iPhone's Keychain.
5. ☑ **App Store review notes contain no key.** They say "no API key"; the old `<KEY>` placeholder is gone.

### Network
6. ☑ **Every address uses HTTPS.** There are no App Transport Security exceptions in either `Info.plist`.
7. ☑ **`ITSAppUsesNonExemptEncryption = false` is correct.** The app uses standard HTTPS only.
8. ☑ **No third-party libraries.** No outside code means no known vulnerabilities inherited from packages.

### Data on the phone
9. ☑ **Receipt photos are excluded from iCloud device backups** (`LocalReceiptStore.excludeReceiptsFromBackup`). Backup zips live in a separate Backups folder.
10. ☑ **App-switcher cover** (`8aeada3`). When the app isn't active, the app switcher shows the logo instead of vendors and amounts.
    Known side effect: the cover also sits behind Apple's purchase sheet and permission prompts.
11. ☑ **Nothing is logged.** Test and debug screens are compiled only into development builds (`#if DEBUG`).

### Files coming in and going out
12. ☑ **CSV formula injection fixed** (`12678b0`). A vendor name like `=HYPERLINK(...)` can no longer run as a formula in Excel, Numbers or Sheets.
13. ☑ **Zip "path escape" blocked when unpacking** (`MinimalZipReader.sanitize`). A file inside a zip named `../x` is refused.
14. ☑ **Restore refuses tampered backups** (`8aeada3`). A category or file name in a backup that would reach outside the receipts folders (`../../Library`) is refused before anything changes.
    "Food/Meals"-style category names still restore. Covered by `RestoreSafetyTests` (8 tests).

### Permissions and privacy
15. ☑ **The camera is the only permission requested,** and only after an explanation screen. Photos and Contacts use Apple's pickers, which need no permission.
16. ☑ **Privacy manifests in both targets declare no data collected.** App Store Connect's App Privacy label should say "Data Not Collected".
17. ☑ **Privacy policy is live** at dtgincorp.com/privacy (Dec 9 Apple-only text). It's linked in Settings → Help & Privacy and on the paywall.

## 3. Owner to-do (only you can do these)

18. ☐ **Make sure the GitHub repo is private:** github.com/dtgincorp-commits/ReceiptDrop → Settings → General → visibility.
    GitHub isn't signed in on this Mac, so I couldn't check it.
19. ☐ **Delete API keys you made while testing cloud AI** (Anthropic, OpenAI, Gemini, Perplexity, Azure) if you no longer use them. Do it in each provider's dashboard.
20. ☐ **Two-factor sign-in on everything that can publish the app:** your Apple Account (Apple requires it for developers, so this is probably already on), GitHub, the dtgincorp.com Wix account, and the email account that receives Apple's messages.
21. ☐ **Limit who has access in App Store Connect:** Users and Access should list only people who need it, with the lowest role that works.

## 4. Open code items (not urgent; pick when convenient)

22. ◐ **Size limit on restore files.** A huge or malformed zip should show an error instead of filling storage.
    Low risk: the user has to pick the file themselves.
23. ◐ **Optional Face ID / passcode lock when opening the app,** for people who hand their unlocked phone to others.
24. ◐ **Stronger file protection.** Files currently use iOS's default protection: encrypted until the phone is first unlocked after a restart.
    "Complete" protection would also lock them whenever the phone is locked. That needs testing with the share extension and the overnight and auto-backup jobs, which run while the phone is locked.
25. ◐ **Only if cloud AI is switched back on:**
    - store keys with `…ThisDeviceOnly` (audit L1);
    - check the Azure address starts with `https://` (audit L2);
    - update the privacy policy and the App Store privacy label, because receipts would then leave the phone.

## 5. Before every release (repeat each time)

26. ☐ **Secret scan of the code and full history.** Expect no output:
    ```sh
    P='sk-ant-[A-Za-z0-9_-]{20,}|sk-(proj-)?[A-Za-z0-9_-]{32,}|AIza[0-9A-Za-z_-]{35}|pplx-[A-Za-z0-9]{32,}|AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{36}|-----BEGIN [A-Z ]*PRIVATE KEY-----'
    git grep -nIE "$P"; git rev-list --all | xargs -n 50 git grep -IhE "$P"
    ```
27. ☐ **No new internet addresses** in the code that aren't listed in section 1, and no App Transport Security exceptions.
28. ☐ **No new third-party packages** added without a review.
29. ☐ **New test or debug screens** are inside `#if DEBUG`.
30. ☐ **The App Store privacy label, the privacy manifests and the privacy policy still agree.**
31. ☐ **Review notes and screenshots** show no keys, real card numbers or personal data.
32. ☐ **Unit tests pass,** including `RestoreSafetyTests` and `CSVFormulaInjectionTests`.

## 6. If a key or password ever leaks

33. **Revoke it at the provider first.** Deleting it from the code or history doesn't help once it has been pushed.
34. **Create a new one if it's still needed,** and store it only in the iPhone's Keychain or a password manager, never in the code.
35. **Check the provider's usage and billing page** for activity you don't recognise.
36. **Note it here** with the date and what was done.

## History

- 2026-12-08: pre-release audit (`docs/AUDIT_2026-12-08.md`, OWASP MASVS): CSV injection fixed; L1–L3 opened.
- 2026-12-09: cloud AI switched off for 1.0; L1 and L2 only apply if it returns.
- 2026-12-11: restore safety check and app-switcher cover (L3) done; secret scan of code, history and build (11) clean; this checklist created.
- 2026-12-11: red-team review (proof-of-concept tests in untracked `security-tests/`). F1–F12 fixed on branch
  `security/red-team-fixes`, one commit each with tests (`ReceiptDropTests/SecurityFixTests.swift`):
  batch/Save-for-Later no longer drop same-day same-amount receipts (F1); queued photos excluded from backups (F2);
  PDF bitmaps capped at 4 MP (F3); images over 12.6 MP shrunk before decoding (F4); zip-bomb backups refused (F5);
  unsafe typed category names refused (F6); CSV quotes carriage returns (F7); cached subscription expires 16 days
  after its date (F8); exchange rates bounded (F9); free count kept in the Keychain (F10); Restore unzips off the
  main thread (F11); atomic photo writes (F12). 702 unit tests pass. Shipped in build 1.0.2 (12) (`661283e`).
  Still open: F13 password-protected backup export, F14 compile cloud AI out of Release builds.
