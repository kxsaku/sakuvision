# SakuVision — Brandon's one-time setup (at home)

Everything on the server side is already built and running. These are the steps only you can do.
Total about 30–40 minutes. Do them in order; tell Claude after each block.

## A. GitHub (from your phone, any time) — 3 min
1. github.com/new → name `sakuvision`, Public, no README/.gitignore/license → Create.
2. github.com/settings/personal-access-tokens/new → name `sakuvision-ci`, 90 days,
   Only select repositories → sakuvision. Repository permissions: Actions = Read-only,
   Contents = Read and write, Workflows = Read and write. Generate, copy (`github_pat_…`),
   paste to Claude with your GitHub username.

## B. Meta developer account + identity check — 10 min
1. Open wearables.developer.meta.com and click **Register** (top right), NOT Login. It sends you
   to work.meta.com to create a separate *Managed Meta Account* (work account) + organization
   (you are the admin; any name, e.g. "Saku"). Use a different email than your personal Meta
   account (precaution; Meta's docs don't say whether the same email works).
2. Complete Identity Verification (government photo ID + live selfie). Must be 18+.
3. Team → Members → your row → under "Meta account" click **Connect** → enter your glasses
   account email → **Get link** → open it while logged in as that account → accept.
   (Known Meta bugs right now: a signup code may be rejected, or "Couldn't use this email". If
   that happens, screenshot it and tell Claude — don't fight it.)

## C. Turn on Developer Mode for the glasses — 2 min
1. Glasses on, connected, in the Meta AI app.
2. Meta AI app → Settings → App Info → tap the app version number 5 times → turn on
   Developer Mode → Enable. The glasses may restart.
3. Optional (fewer future re-enables): Meta AI → your glasses → Device settings → Updates →
   turn off automatic updates. Developer Mode switches itself off after every glasses
   firmware update; Claude will ping you when that happens.

## D. iPhone: Developer Mode + pairing — 10 min
1. Tell Claude your iOS version (Settings → General → About → iOS Version).
2. iPhone Settings → Privacy & Security → Developer Mode → On → restart → confirm "Turn On".
   (If Developer Mode isn't listed yet, it appears after the first sideload attempt — Claude
   will tell you.)
3. Pairing file (Claude will walk you through live):
   - iOS 27+: idevice_pair can pair over Wi-Fi, no cable.
   - Otherwise: Saku-PC, plug iPhone in by USB, tap Trust, run idevice_pair
     (github.com/jkcoxson/idevice_pair, Windows .exe), export an **RPPairing** pairing file
     and turn on **Wireless Debugging**.
4. Keep Tailscale on as usual. Refresh only needs the phone unlocked on any Wi-Fi now and then.

## E. Apple ID for signing — 5 min
1. Create a NEW free Apple ID just for this (atvloadly's own advice: a "burner" account,
   never your main one). appleid.apple.com → Create.
2. Claude logs it into atvloadly; Apple sends a 2FA code to that account's phone number /
   device — read it to Claude.

## F. First launch — 5 min
1. Claude installs SakuVision onto the phone (over Wi-Fi via atvloadly).
2. If iOS asks: Settings → General → VPN & Device Management → trust the developer.
3. Open SakuVision → Settings → paste the server token Claude gives you (host is pre-filled).
4. Tap Connect Glasses → Meta AI opens → Allow → back in SakuVision. Allow camera/mic/speech.
5. Shortcuts app → Automation → + → Bluetooth → your glasses → Is Connected →
   Run Immediately → action "Open App: SakuVision". (Auto-starts it when you put the glasses on.)

## G. Test together — 20 min
Double-tap the glasses, ask "what is this?" while looking at something. Claude measures:
latency, double-tap with phone locked, camera start time, battery drain, music behaviour.
