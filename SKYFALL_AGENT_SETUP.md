# Skyfall — Agent-Ready Quickstart & Setup Guide

> **For AI coding agents (Antigravity, Claude Code, Cursor, Codex, etc.):**
> If a user hands you this repo and says *"Set up Skyfall for me"*, follow **Steps 1–6** below in order. Do **not** skip Step 4 (personalization interview) — ask the user for their own wake word, daily apps, and domains, and store them locally in `~/.freefall/memory.json` (never commit personal data or API keys to git).

Skyfall is a hardened, low-latency macOS fork of [walidboulanouar/freefall](https://github.com/walidboulanouar/freefall) tuned for **100% hands-free Gemini Live voice + screen control** with local Apple Silicon wake-word listening (`Parakeet v3`), speaker-only macOS Acoustic Echo Cancellation, Draft-by-Default messaging, and fast two-tier delegated workflows (`gemini-3.5-flash-lite` primary + `gemini-helium` escalation).

---

## What's Upgraded in Skyfall (vs. Upstream Freefall)

- **Hands-Free Always-On Live Mode:** Local `Parakeet v3` listens offline at ~1–2% CPU until you say *"Hey Skyfall, go live"*, then streams audio + screen to Gemini Live. Say *"Stop listening"* / *"Go to sleep"* anytime to drop back to standby.
- **Speaker-Only macOS Acoustic Echo Cancellation (`VoiceProcessingIO`):** Automatically cancels video/ad/music speaker playback on built-in or external speakers (`duckingLevel = .min` so your videos stay full volume) while auto-bypassing AirPods, Bluetooth headphones, 3.5mm headphones, AirPlay, and custom USB mics.
- **~120 ms Local AX Clicking + Overlay Placeholders:** Attaches Electron/web overlay placeholders (`"Ask anything..."`, chat composers) directly onto empty `AXTextArea` nodes per window so clicks hit locally in ~120 ms instead of calling the ~1 s cloud grounder.
- **Side-by-Side Spatial Disambiguation:** Say *"text the chat on the right side"* or *"click the left panel"* — Live preserves spatial qualifiers and AX resolves left/right duplicate composers directly.
- **Draft-by-Default + 6-Version Draft Ring:** Saying *"text Alex ..."*, *"reply ..."*, or *"draft ..."* types visibly letter-by-letter **without pressing Enter** until you say *"Send it"*. Supports inline tail edits, mid-sentence rewrites, deterministic *"undo"* / *"go back"*, and auto-wipes on app/chat switch or password/card fields (`AXSecureTextField` / `SENSITIVE_FIELD`).
- **Hands-Free Voice Confirmation:** Only asks permission for `send` and `pay` (including subscription cancellations / billing buttons), and accepts spoken confirmation (*"Yes, do it"* / *"No"*) without clicking a button.
- **Precision Browser Tab & Window Controls:** Supports `tab switch "Name"`, `tab close "Name"`, `tab close "Name" 2` (exact count, right-to-left), `tab close "Name" all`, and `tab keep "Name"` with last-tab protection, horizontal scrolling, Electron-safe dragging, and Mission Control auto-exit.
- **Two-Tier Delegated Workflows:** Say *"Delegate this: ..."* for multi-app jobs. `gemini-3.5-flash-lite` runs routine steps (~0.8–1.2 s/turn) and automatically escalates to `gemini-helium` on hard/stalled turns, with live per-turn `frontmost_app`/tab awareness, Space-switch settling, cross-app `note` memory, and noise-tolerant `stale_target` checks.
- **DRM-Safe On-Demand Capture + Movable Reply Card:** Releases `ScreenCaptureKit` while idle (so Prime Video / Netflix / Apple TV+ never black out), sends static-screen heartbeats while active, and shows a compact Notch HUD + draggable floating reply card.

---

## Requirements

- **macOS 14+** (Apple Silicon M-series strongly recommended for local `Parakeet v3` wake-word STT)
- **Xcode Command Line Tools** (`xcode-select --install`) with Swift 5.10+
- **Python 3.11–3.13**
- **Google Gemini API Key** (`GEMINI_API_KEY` from [Google AI Studio](https://aistudio.google.com/apikey))

---

## Agent Setup Procedure (Steps 1–6)

### Step 1 — Build & Locally Sign `Freefall.app`

Run from the repository root:

```bash
FREEFALL_LOCAL_SIGN=1 scripts/install.sh
```

Then install HTTP/2 support in `.venv` for faster persistent Gemini connections:

```bash
.venv/bin/pip install "h2==4.4.1"
```

> **Why `FREEFALL_LOCAL_SIGN=1`?** It creates a one-time local self-signed code-signing identity on this Mac so macOS Accessibility, Screen Recording, and Keychain permissions persist cleanly across rebuilds.

### Step 2 — Install the Tuned Skyfall Config

```bash
mkdir -p ~/.config/freefall
cp config.example.toml ~/.config/freefall/config.toml
```

### Step 3 — Apply Recommended `Freefall.app` App Defaults

Apply the exact Skyfall HUD, voice, and Live presets (leaving `disclosureRecipients` untouched so the user explicitly reviews and accepts data disclosure in the app):

```bash
defaults write ai.freefall.app mode -string "drive"
defaults write ai.freefall.app captureMode -string "screen"
defaults write ai.freefall.app provider -string "Gemini"
defaults write ai.freefall.app model -string "gemini-3.5-flash-lite"
defaults write ai.freefall.app speechModel -string "parakeet:v3"
defaults write ai.freefall.app alwaysListening -bool true
defaults write ai.freefall.app allowLiveWithLocalSpeech -bool true
defaults write ai.freefall.app osAwareness -bool true
defaults write ai.freefall.app driveConsent -bool true
defaults write ai.freefall.app jobQueueEnabled -bool true
defaults write ai.freefall.app persistentBackgroundApprovals -bool true
defaults write ai.freefall.app hudStyle -string "notch_only"
defaults write ai.freefall.app showBuddy -bool false
defaults write ai.freefall.app followCursor -bool false
defaults write ai.freefall.app soundCuesOn -bool true
defaults write ai.freefall.app cdpWorkerEnabled -bool false
```

### Step 4 — Personalize for This User (Ask the User First!)

**Agent instructions:** Before launching, ask the user these 3 quick questions:

1. **Wake word:** Do you want to keep **"Skyfall"** (*"Hey Skyfall, go live"*), or pick another wake word?
   - If they pick another word, update `wake_words` in `~/.config/freefall/config.toml` (include common phonetic splits, e.g., `"hey <word>"`, `"okay <word>"`, `"ok <word>"`, `"<word>"`).
2. **Daily desktop apps:** Which desktop apps do you open/control most? (e.g., `WhatsApp`, `Discord`, `Slack`, `Spotify`, `Messages`, `ClickUp`, `Loom`, `Microsoft Teams`, `Google Chrome`, `Cursor`, `Antigravity` — verify exact `.app` names in `/Applications`!)
3. **Frequent websites/domains:** Which websites or web tools do you visit often so Skyfall opens the exact URL without guessing? (e.g., `amazon.com`, `github.com`, `mail.google.com`, `app.clickup.com`, `notion.so`, internal dashboards).

Then write their personalized local memory file to `~/.freefall/memory.json` with strict `0600` permissions (never inside the repo!):

```bash
mkdir -p ~/.freefall
cat <<'EOF' > ~/.freefall/memory.json
{
  "version": 1,
  "preferences": [
    "Draft-by-default: in chats, messages, and AI prompts, type the draft and wait for explicit 'send it' before pressing Enter.",
    "Keep replies brief and neutral; never apologize.",
    "Frequently used desktop apps: Google Chrome, WhatsApp, Slack, Discord, Spotify.",
    "Frequently used websites: Amazon (https://www.amazon.com), Prime Video (https://www.amazon.com/primevideo), Gmail (https://mail.google.com)."
  ],
  "tasks": []
}
EOF
chmod 600 ~/.freefall/memory.json
```

*(Replace the apps and websites lines inside `"preferences"` with the user's actual answers from Step 4!)*

### Step 5 — Launch `Freefall.app` & Complete One-Time macOS Setup

```bash
open app/build/Freefall.app
```

Guide the user through the 3 one-time UI clicks (agents cannot click macOS TCC prompts):

1. **API Key:** Open `Freefall.app` menu bar icon → **Settings** → **Gemini** → paste their own `GEMINI_API_KEY` (stored locally in macOS Keychain). If macOS pops up a Keychain access prompt, click **Always Allow**.
2. **Permissions:** In **System Settings → Privacy & Security**, grant `Freefall.app`:
   - **Accessibility**
   - **Screen & System Audio Recording**
   - **Microphone**
3. **Data Disclosure:** Accept the disclosure prompt in `Freefall.app` when first connecting.

### Step 6 — Verify Everything Is Running Cleanly

Confirm the brain booted with the right models and low standby CPU:

```bash
ps aux | grep -iE "[F]reefall|[f]reefall\.cli serve"
tail -n 20 ~/Library/Logs/Freefall/brain.log
```

You should see:
- `brain listening on ws://127.0.0.1:8765/v1/session (provider=gemini:gemini-3.5-flash-lite decider=local)`
- `Freefall.app` idling around **1–3% CPU**

---

## Everyday Voice Commands to Try First

1. **Wake up:** *"Hey Skyfall, go live"*
2. **Navigate:** *"Open Chrome"*, *"Go to Amazon"*, *"Switch to Gmail"*, *"Close 2 Amazon tabs"*, *"Close all tabs except the far left"*
3. **Draft & edit hands-free:** *"Draft a message saying I'll be there in 10 minutes"* → *"Actually make it 15 minutes"* → *"Send it"*
4. **Side-by-side windows:** *"Text the chat on the right side, ..."*
5. **Voice confirmation:** When Skyfall asks before sending/paying/cancelling, just say *"Yes, do it"* or *"No, cancel"*
6. **Multi-step delegated workflow:** *"Delegate this: open Chrome, go to Amazon, search for standing desk mat, open the first result, and tell me the price and rating"* (say *"Stop"* anytime to halt)
7. **Standby:** *"Stop listening"* (drops back to offline local wake-word standby)

---

## Troubleshooting

- **Check live logs anytime:** `tail -n 60 ~/Library/Logs/Freefall/brain.log`
- **Check delegated workflow traces:** `ls -lt ~/Library/Logs/Freefall/runs/`
- **Run test suites:**
  - Swift: `cd app && swift test --no-parallel`
  - Python: `.venv/bin/pytest tests/test_wave1_upgrades.py -q`
