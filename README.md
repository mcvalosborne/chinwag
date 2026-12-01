# Chinwag

Free dictation and call notes for Mac. Everything runs on your Mac: no account, no servers, nothing uploaded.

**Download:** [chinwag.uk](https://chinwag.uk) or the [latest release](https://github.com/mcvalosborne/chinwag/releases/latest). Apple silicon, macOS 14 or later. The app is signed and notarised by Apple.

## What it does

- **Dictation.** Hold Right ⌥ (or any key you pick), talk, let go. The text appears wherever your cursor is. Tap instead of holding to talk hands-free.
- **Call notes.** Record a Zoom, Meet, Teams, FaceTime, Slack, Discord or WhatsApp call. You get a transcript that says who said what: **You** from your microphone, the others from your Mac's sound, told apart as Speaker 1, Speaker 2 and so on. Rename them once and it sticks.
- **History, vocabulary and clean-up.** Every snippet is kept on your Mac to search and copy. Teach it names it mishears. Filler words come out, and on macOS 26 with Apple Intelligence an optional tidy-up pass runs on Apple's on-device model.

## Privacy

- Speech is turned into text by [whisper.cpp](https://github.com/ggml-org/whisper.cpp) running Whisper large-v3-turbo on your Mac's GPU.
- Speakers are told apart by [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx), also on your Mac.
- The only network request Chinwag makes is downloading the speech model (574 MB) on first launch. The sidebar shows a running count of bytes uploaded. It stays at 0.
- History lives in `~/Library/Application Support/Chinwag`. Call transcripts are Markdown files in its `meetings` folder.

Don't take our word for it: read the code, or turn your Wi‑Fi off after the model downloads.

Recording calls has legal rules in most places. Tell the other people first.

## Build from source

Needs Homebrew and the Xcode Command Line Tools (not full Xcode).

```
git clone https://github.com/mcvalosborne/chinwag ~/chinwag && ~/chinwag/install.sh
```

This installs `whisper-cpp`, downloads the model, and builds `~/Applications/Chinwag.app`. Then allow **Microphone** and **Accessibility** in System Settings → Privacy & Security. Call recording also asks for **System Audio Recording** (macOS 14.4+).

A source build is signed ad hoc, so macOS forgets the Accessibility permission after each rebuild. Tick it again.

To build the disk image: `brew install cmake create-dmg`, then `./dmg.sh`. Add `--notarize` with a Developer ID certificate and a notarytool keychain profile (`NOTARY_PROFILE`).

## Support it

Chinwag is free. If it saves you a subscription, you can [chip in what you like](https://chinwag.uk/#tip).

## Licence

MIT. See [LICENSE](LICENSE). whisper.cpp and the Whisper weights are MIT; sherpa-onnx is Apache 2.0.
