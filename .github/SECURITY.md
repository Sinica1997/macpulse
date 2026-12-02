# Security and privacy

## Supported code

Security fixes target the latest source on `main`. Older commits and locally built app copies should be updated before comparing behavior; editing the checkout does not update an already compiled native app.

## Report a vulnerability

Please do not publish exploit details, private paths, credentials or real user data in a public issue. If private vulnerability reporting is enabled for this repository, use [GitHub's private reporting form](https://github.com/Sinica1997/macpulse/security/advisories/new). If it is unavailable, open an issue stating only that you need a private security contact, without the sensitive details.

A useful report includes the affected commit, macOS version, the relevant feature, expected impact and minimal reproduction using synthetic files. Explain whether the issue can escape a cleanup selection, follow a symlink, bypass an ownership check, expose credentials or send data without a user action.

Maintainers will assess reports as availability permits. No response deadline or bug bounty is promised.

## Local data

Storage scanning and performance monitoring run locally. The scanner reads filesystem metadata and directory listings rather than document contents. Historical paths, application names and usage information are still personal data.

Default locations:

| Data | Location |
|---|---|
| History, settings and AI configuration | `~/Library/Application Support/MacPulse/` |
| Interface data and disposable caches | `~/Library/Caches/MacPulse/` |
| Backend logs | `~/Library/Logs/MacPulse/` |
| AI API keys and local signing private key | macOS Keychain |

Use the bundled launcher (`/Applications/MacPulse.app/Contents/MacOS/MacPulse storage`) or `python3 macpulse.py storage` in a source checkout to inspect effective paths without creating data. Environment variables may override them. Do not attach these directories to public issues. Local history is not an encrypted vault; its protection depends on the user's account and macOS security settings.

Full Disk Access expands the set of readable directories. It does not remove system protections or guarantee complete APFS accounting. Root privileges are not needed for ordinary storage monitoring. Optional Homebrew operations can request privileges through Homebrew's normal system flow.

## Optional network activity

Core scans, storage comparisons and performance sampling do not require an AI endpoint. AI requests happen when a user configures a provider and invokes an AI action, including connection tests and model listing.

Storage analysis can send paths, names, sizes, timestamps, directory summaries, the selected comparison span and local association evidence. Whole-system and per-application performance analysis can send selected app or process names, resource readings, recent trends and device information. These requests do not send file contents, but path names alone can reveal sensitive information. Performance prompt settings offer field selection and a request preview.

API keys are stored in Keychain rather than `ai.json`. Custom headers, proxies and endpoint settings may also be sensitive. Requests ask the provider not to store data with `store: false`; the actual retention policy is controlled by that provider. Prefer HTTPS: an HTTP endpoint transmits request data and credentials without transport encryption.

AI results are advice. They do not automatically delete files, approve a cleanup plan or remove local protection. Homebrew searches and package-management operations may independently access Homebrew services and configured software sources when requested.

## Cleanup and restoration

File cleanup defaults to Trash and records supported operations locally. Restoration depends on the original Trash items still existing and the original path being available. Emptying Trash, permanent deletion and Homebrew maintenance cannot be reversed through MacPulse cleanup history.

Use synthetic fixtures for security testing. Do not run proof-of-concept cleanup against actual documents, applications or system-managed paths.
