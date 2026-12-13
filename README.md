# Voice Chess — iPhone app

Blindfold chess against Stockfish. Say your move ("e2 e4", "knight f3", "castle kingside"),
the phone answers out loud.

Speech is understood on the phone by **Whisper** (OpenAI's model, run by whisper.cpp, offline), with Apple's recognizer as a second opinion. A matcher then picks the closest *legal* move to what was heard, and asks "Did you mean…?" when unsure. The app is about 250 MB because of the speech model.

## 1. Get the .ipa (free, no Mac needed)

1. Make a free account on github.com, then click **+ → New repository**, name it `voice-chess`,
   choose **Public**, click **Create repository**.
2. On the new repo page click **uploading an existing file** and drag in **everything inside this
   folder**, including the `.github` folder. Click **Commit changes**.
3. Open the **Actions** tab. The build "Build iPhone app (.ipa)" starts by itself (about 5–10 min).
   If it doesn't start, click it, then **Run workflow**.
4. When it has a green check, open it and download **VoiceChess-ipa** at the bottom.
   Unzip it: you get `VoiceChess.ipa`.

## 2. Put it on the iPhone (Sideloadly, on your PC)

Apple doesn't allow installing an unsigned app straight from Settings. A free tool signs it
with your own Apple ID:

1. On the PC install **Sideloadly** (sideloadly.io). On Windows it also needs **iTunes** and
   **iCloud** from apple.com (not the Microsoft Store versions).
2. Plug the iPhone in with a cable, unlock it, tap **Trust**.
3. Open Sideloadly, drag in `VoiceChess.ipa`, type your Apple ID, click **Start**.
   (Using a second, throwaway Apple ID is fine.)
4. On the iPhone:
   - **Settings → Privacy & Security → Developer Mode → On** (the phone restarts).
   - **Settings → General → VPN & Device Management →** your Apple ID → **Trust**.
5. Open **Voice Chess**, tap **Start new game**, allow Microphone and Speech Recognition.

With a free Apple ID the app stops opening after **7 days**: plug in and press Start in
Sideloadly again (your settings stay). A paid Apple Developer account ($99/yr) makes it last a year.

## Files
- `Sources/App.swift` — the native app: web view, voice detection, speech in/out
- `Sources/Whisper.swift` — on-device Whisper transcription
- `Resources/index.html` — the game (chess rules, Stockfish 10, move parser)
- `Resources/shim.js` — connects the game to Apple's speech
- `project.yml` — project definition (XcodeGen)
- `.github/workflows/build-ipa.yml` — the cloud build

Stockfish is GPLv3; chess.js is BSD-2.
