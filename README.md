# SayType

Tiny macOS menu-bar dictation app using Apple native on-device speech.

## MVP

- Hotkey: `Option+Space`
- Press once to record, press again to finish and paste.
- Caps Lock is captured when recording starts; when it is on, the final transcript is pasted in uppercase.
- Dictation temporarily uses the clipboard, then restores its previous contents after a short delay. Any newer copy you make is preserved. Apps that take longer than half a second to read a paste may need you to dictate again.
- Uses macOS 26 `SpeechAnalyzer` + `DictationTranscriber`.
- The menu-bar icon changes color and symbol for ready, hotkey, preparing, recording, finishing, pasting, finished, and error states.

## First launch

A three-page quick walkthrough opens once: click a text field, press `Option+Space`, wait for the orange microphone in the menu bar, speak, then press `Option+Space` again to paste. It also explains Caps Lock and lets you save private vocabulary hints and turn on **Start SayType at login**.

The **Open walkthrough on launch** checkbox is off by default; first use always opens the walkthrough. Reopen it with **Quick Walkthrough…** in the SayType menu, or change **Show Walkthrough on Launch** there. The menu also has **Start at Login**.

## Spoken emojis

Say **“insert [description] emoji”** anywhere in your dictation. SayType converts the
command after recording finishes, before pasting:

- “See you in Taiwan insert Taiwan emoji” → “See you in Taiwan 🇹🇼”
- “Great work insert celebration emoji” → “Great work 🎉”
- “Thanks insert thumbs up emoji” → “Thanks 👍”
- “insert thumbs up medium skin tone emoji” → “👍🏽”

Names, country names, everyday aliases and search keywords work; you don't need an
emoji code. Ambiguous descriptions automatically use the best match, without a
picker. Small spelling/recognition errors are tolerated. Commands without a useful
match stay as spoken text. Say **“literal insert Taiwan emoji”** to paste the words
“insert Taiwan emoji” instead. The command and search descriptions currently use English.

Search runs entirely offline against 3,781 fully qualified Unicode Emoji 16.0
sequences, with English names and keywords from CLDR 46. Personal vocabulary stays
in your local dictionary. The catalog ships with the Unicode license; regenerate it
with `python3 scripts/generate-emoji-catalog.py` (requires internet access).

## Build

```bash
scripts/test.sh
scripts/install-dev.sh
```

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

## Domain vocabulary

SayType loads domain terminology from:

```text
~/Library/Application Support/SayType/dictionary.json
```

If the file does not exist, SayType creates an empty local dictionary. `hints` are passed to Apple's speech recognizer as short contextual phrases, and optional `replace` entries are exact phrase rewrites applied before the transcript is pasted. Edits are picked up at the start of the next dictation session.

The walkthrough lets you add one word or phrase per line with **Save hints**, or open the file in TextEdit with **Open hint file**. Added terms are recognition hints only; existing entries and replacements are preserved. Up to 100 unique hint phrases are supported. The save action reports a full list or malformed file instead of overwriting it. Personal hints stay on the current Mac and are not shared with other users or bundled into the app.

## Signing

macOS Accessibility trust is tied to the app's code identity. The build script auto-detects a real codesigning identity, preferring `Apple Development`, then `Developer ID Application`, then any valid codesigning identity.

If there is no valid identity, SayType is signed ad-hoc and macOS may ask for Accessibility again after rebuilds. Either add an Apple Development certificate through Xcode or run:

```bash
scripts/create-local-signing-identity.sh
scripts/install-dev.sh
```

The local identity helper creates a `SayType Local Development` code-signing certificate in your login keychain, which may trigger a macOS authentication prompt once.
