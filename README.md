# SayType

Tiny macOS menu-bar dictation app using Apple native on-device speech, with an optional on-device **Bilingual (English + 中文)** mode on Apple Silicon.

## How SayType compares to Wispr Flow

| | SayType (v0.3.0) | Wispr Flow |
|---|---|---|
| **Privacy & offline** | **100% on-device** — audio never leaves your Mac, works offline (after one-time model download for Bilingual), no account | Cloud-processed — requires internet and sends audio/app context to servers (Privacy Mode available) |
| **Price & limits** | **Free & unlimited** | Free tier capped at 2,000 words/week; Pro is \$15/month (\$144/year) |
| **Stop-to-paste latency** | **~0.6–1 s** (Apple) / **~1.5–2 s** (Bilingual, ~5 s clip on Apple M2 8 GB; ~230–280 ms raw model decode) | Cloud network + ASR + LLM round-trip |
| **Mixed English + 中文** | **Mid-sentence switching** (1-word insertions and clause switches) in Bilingual mode; small on-device model can occasionally translate a word at a language boundary | Documents one language per dictation; handles familiar loanwords via cloud LLM, mid-sentence switching not guaranteed |
| **AI rewriting & tone** | Verbatim dictation (keeps your words as spoken) | Removes filler words ("um"/"uh"), auto-edits self-corrections, adapts tone per app |
| **Context & vocabulary** | Local `dictionary.json` hints | Uses active-app context (cloud) |
| **Platforms & languages** | macOS 26+ (Bilingual mode: Apple Silicon, EN+ZH) | macOS, Windows, iOS, Android; 100+ languages |

*Comparison as of December 2026 based on [Wispr Flow's public pricing and docs](https://wisprflow.ai). Not affiliated with Wispr; trademarks belong to their owners.*

## Download or update

Download **SayType-macOS-universal.zip** from the [latest release](https://github.com/murmer-blip/SayType/releases/latest). Requires macOS 26 or later; the download includes Apple silicon and Intel binaries.

To update, quit SayType from its menu-bar menu, unzip the download, and replace the existing **SayType.app** in Applications (or wherever you installed it). Open the replacement app. Your personal hints and saved preferences stay on your Mac. This is a manual update; there is no automatic updater.

The release is signed with an Apple Development certificate and is not notarized. If macOS blocks opening it, follow the launch instructions on the release page. Allow the requested permissions if macOS asks again after updating.

## MVP

- Hotkey: `Option+Space`
- Press once to record, press again to finish and paste.
- Caps Lock is captured when recording starts; when it is on, the final transcript is pasted in uppercase.
- Dictation temporarily uses the clipboard, then restores its previous contents after a short delay. Any newer copy you make is preserved. Apps that take longer than half a second to read a paste may need you to dictate again.
- Two dictation modes in the menu bar:
  - **Follow Keyboard (Apple)** (default): uses Apple's built-in on-device speech recognition, follows the current macOS keyboard/input source (`Control+Space` for Simplified Chinese, English fallback), and prepares speech models in the background at launch so your first recording starts right away.
  - **Bilingual (English + 中文)** (optional, Apple Silicon only): transcribes mixed English and Mandarin in one pass without switching keyboards. Choosing it in the menu bar offers a one-time ~680 MB on-device model download from Hugging Face (may not work from mainland China), and prepares it in the background when active. You can remove the downloaded model anytime from the menu.
- The menu-bar icon changes color and symbol for ready, hotkey, preparing, recording, finishing, pasting, finished, and error states.

## First launch

A three-page quick walkthrough opens once: click a text field, press `Option+Space`, wait for the orange microphone in the menu bar, speak, then press `Option+Space` again to paste. It also explains Caps Lock and lets you save private vocabulary hints, download and enable **Bilingual (English + 中文)** (on Apple Silicon), and turn on **Start SayType at login**.

The **Open walkthrough on launch** checkbox is off by default; first use always opens the walkthrough. Reopen it with **Quick Walkthrough…** in the SayType menu, or change **Show Walkthrough on Launch** there. The menu also has **Start at Login**.

## Spoken formatting and emoji

SayType enables Apple's native emoji recognition and automatic punctuation.
Say **“new line”** for a line break and **“new paragraph”** for a blank line.
Whitespace from the recognizer, including tabs and leading/trailing line breaks,
is preserved through transcription, vocabulary replacements, and paste.
Everything is pasted as plain Unicode text, with no rich-text formatting.

English examples verified with Apple's on-device recognizer:

- “Taiwan emoji” or “Taiwanese flag emoji” → 🇹🇼
- “smiley emoji” → 😊
- “smiling emoji” → 🙂
- “laughing emoji” → 😆
- “face with tears of joy emoji” → 😂
- “thumbs up emoji” → 👍

Use these native names without the old “insert” prefix. Wording matters: “Taiwan flag emoji” was
left as words in testing, while the two alternatives above produced the flag.
Recognition and command coverage depend on Apple's language and OS support;
the complete system Dictation command list is not guaranteed by the speech API.
Preserving a tab character does not move focus or send a Tab keystroke.

Bilingual mode mirrors Apple's documented spoken formatting and emoji commands using a built-in post-pass. Minor differences from Apple's native engine may exist.

## Build

```bash
scripts/test.sh
scripts/install-dev.sh
```

To build the distributable app for both architectures, run `scripts/build-app.sh --universal`. The app is written to `build/SayType.app` by default.

`scripts/install-dev.sh` installs and opens the app at `~/Applications/SayType.app` by default. Use `SAYTYPE_DEV_APP=/path/to/SayType.app` to choose a different stable dev path.

To start SayType automatically after a restart and sign-in, turn on **Start SayType at login** in the walkthrough, or **Start at Login** in the menu. New registrations use macOS Login Items; if macOS requires approval, SayType opens that settings pane directly. Existing installs using the per-user LaunchAgent are recognized, and switching Start at Login off disables that older setup too.

The optional command-line install remains available:

```bash
SAYTYPE_INSTALL_LOGIN_ITEM=1 scripts/install-dev.sh
```

This installs a per-user LaunchAgent at `~/Library/LaunchAgents/com.matthewowusu.saytype.login.plist`. You can inspect or remove it with:

```bash
scripts/install-login-item.sh --status
scripts/install-login-item.sh --uninstall
```

Use **Enable dictation…** in the walkthrough to grant Microphone, Speech Recognition, and Accessibility. Accessibility is needed so SayType can observe `Option+Space` globally and post `Command+V` after copying the transcript. The shortcut becomes available after Accessibility is granted without relaunching the app.

## Microphone

By default SayType records from the macOS default input (System Settings → Sound → Input), including Bluetooth and virtual devices, in both Follow Keyboard and Bilingual modes. To pin a specific input, use **Microphone** in the menu bar menu; the list is read live from CoreAudio each time it opens. The choice is saved by CoreAudio device UID in the `selectedAudioInputDeviceUID` user default (String; absent means **System Default**). If the selected input is disconnected, SayType uses the current default and switches back automatically on the next dictation after it reconnects.

```bash
defaults read com.matthewowusu.saytype selectedAudioInputDeviceUID   # current choice
defaults delete com.matthewowusu.saytype selectedAudioInputDeviceUID # back to System Default
```

## Domain vocabulary

SayType loads domain terminology from:

```text
~/Library/Application Support/SayType/dictionary.json
```

If the file does not exist, SayType creates an empty local dictionary. `hints` are passed to the active speech recognizer (both Apple and Bilingual modes) as short contextual phrases, and optional `replace` entries are exact phrase rewrites applied before the transcript is pasted. Edits are picked up at the start of the next dictation session.

The walkthrough lets you add one word or phrase per line with **Save hints**, or open the file in TextEdit with **Open hint file**. Added terms are recognition hints only; existing entries and replacements are preserved. Up to 100 unique hint phrases are supported (up to 30 are passed per session in Bilingual mode). The save action reports a full list or malformed file instead of overwriting it. Personal hints stay on the current Mac and are not shared with other users or bundled into the app.

## Signing

macOS Accessibility trust is tied to the app's code identity. The build script auto-detects a real codesigning identity, preferring `Apple Development`, then `Developer ID Application`, then any valid codesigning identity.

If there is no valid identity, SayType is signed ad-hoc and macOS may ask for Accessibility again after rebuilds. Either add an Apple Development certificate through Xcode or run:

```bash
scripts/create-local-signing-identity.sh
scripts/install-dev.sh
```

The local identity helper creates a `SayType Local Development` code-signing certificate in your login keychain, which may trigger a macOS authentication prompt once.
