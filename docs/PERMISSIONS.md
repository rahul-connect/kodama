# Permissions — what Kodama asks, when, and how often (M7d audit)

Rule: before any macOS, Windows or Google prompt, Kodama shows a short screen of its own (what will be asked, why,
what is stored and where; `app/lib/core/permissions/permissions.dart`). Each permission is asked at most once per
install, no flow needs a browser or system click on every run, and a refusal is detected, explained calmly, and
never turns into a loop of prompts.

| What | When it is asked | How often | Kodama's own screen first | If the user refuses |
|---|---|---|---|---|
| **Keychain** (macOS) — the API keys | Creating items: no prompt. Reading them: no prompt while the app's signature stays the same. | Once per install with the stable signature (`app/tool/signing.sh`). Ad-hoc builds: once after each update (macOS sees a new app). | First save of a key ("Your keys stay in the Keychain"); after an update of an ad-hoc build, "Kodama was updated" before the first read. | `KeychainNotice`: what does not work now, **Try again**, and the Keychain Access steps if macOS does not ask again. Nothing reads the Keychain again until Try again. |
| **Credential Manager** (Windows) | Never prompts. | – | Same screen, says Windows does not ask. | – |
| **Files and Folders** (macOS TCC): Desktop, Documents, Downloads, external drives | The first time the engine reads a video there. | Once per folder (TCC remembers it for the app's signature, so the stable signature also keeps it across updates). | Before adding the first video from such a folder. | Job error `folder_denied`: where in System Settings to switch it on, or move the video. |
| **Colab sign-in** (Google, in the browser) | Settings / setup → Sign in to Colab. | Once: the Colab tool keeps the sign-in (its Keychain item). The runtime keeps an installed Colab tool as it is (no reinstall on updates), so macOS is not asked about the item again. | "Sign in to Google Colab" (what happens, that Kodama never sees the password). | Nothing breaks; Colab shows "Sign in" again, Kaggle / Manual still work. |
| **Kaggle** | Never prompts: a token pasted once into Settings (Keychain). | – | Keychain screen above. | – |
| **Google Drive** | Not used by the automatic providers (M7c: `colab drivemount` would ask on every new runtime, so Colab's GPU cache waits for Kodama's own Google sign-in, PRODUCT_SPEC §8). The **Manual** notebook mounts Drive in the user's own browser session (optional; upload works too). | Manual mode only, by design (the user runs the notebook by hand). | – | Upload the job zip instead. |
| **Network / firewall** | The engine listens on 127.0.0.1 only, which does not trigger the macOS or Windows firewall prompt. | Never. | – | – |
| **Gatekeeper** (first open of a self-signed / ad-hoc app) | Right-click → Open, once per download. | Once. A Developer ID + notarization (M7) removes it. | README. | – |
| **Notifications** (macOS) | Right after the first Dub (M7d): "Kodama can tell you when a dub is ready" — a finished dub, a partial one, a job that continues after a quota reset. | Once per install (`Perm.notifications`); macOS remembers the answer. | Yes (`askNotificationsOnce`, `app/lib/core/platform/notify.dart`). | "Not now" or macOS "Don't Allow": notifications stay off, nothing else changes, never asked again by Kodama (System Settings → Notifications can turn them on). Windows: not used yet. |
| **Download of the voice tools** ("This computer" as GPU, M7d) | When the user presses Download for This computer (Settings or the wizard), only on machines that pass the hardware check. | Every download is asked (it is ~11–14 GB). | Yes: what is downloaded, item by item with sizes, where it goes, that Settings can remove it (`LocalGpuPanel`). | Nothing is downloaded; Colab / Kaggle / Manual work as before. |

## What leaves this computer for the language model (M7e)

Not a prompt, but a privacy rule. The language model gets subtitle lines for the script (as before) and, **only when
the user presses "What happened?"** on a failed job, the last step's relevant log lines (≤ 40) and the job's plain
error. Before sending, the engine removes every key set in it and known key / token shapes (Bearer, `AIza…`, `gsk_…`,
`sk-…`, `ya29.…`, `token=…`), emails, file paths, web addresses, long ids and the video's and user's names
(`engine/src/kodama_engine/core/explain.py`, tests in `engine/tests/test_m7e.py`). The sheet says it was explained by the
user's language model and "What was sent" shows exactly those lines. Without a language model nothing is sent and the
plain message is shown.

## Keychain and updates: the trade-off

An ad-hoc signature has no certificate: its designated requirement is the build's own hash, so every new build is
a "different app" to the Keychain and macOS asks again. Local builds can therefore be signed with one self-signed
code-signing certificate (`app/tool/make_signing_cert.sh`, used by `build_release_mac.sh` and `install_dev_app.sh`).
The requirement becomes "bundle id `io.github.rahul-connect.kodama`, signed by this certificate", which stays the same
across builds and updates. **The GitHub release builds (M8b) are ad hoc**: CI uses no secrets, so after each update
macOS asks once more for the Keychain (Kodama says so first, "Kodama was updated"; README "Install").
- Gains (local builds): no Keychain (or Files and Folders) prompt after updates; no Apple account needed.
- Costs: Gatekeeper does not trust a self-signed certificate (first open: right-click → Open, as with ad hoc); the
  p12 must be kept safe and reused (a new certificate means one more prompt for every user); anyone with the p12
  could sign an app that reads Kodama's Keychain items, so it is a secret like any signing key.
- Later: a Developer ID certificate (M7) uses the same mechanism (one more prompt when switching) and adds
  notarization. Without the certificate the build scripts fall back to ad hoc and say so; the app then shows
  "Kodama was updated" before macOS asks.
