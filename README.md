# Chinwag

Free dictation and call notes for Mac. Everything runs on your Mac: no account, no servers, nothing uploaded.

**Download:** [chinwag.uk](https://chinwag.uk) or the [latest release](https://github.com/mcvalosborne/chinwag/releases/latest). Apple silicon, macOS 14 or later. The app is signed and notarised by Apple.

## What it does

<p align="center"><img src="docs/dictation.gif" width="640" alt="Dictating into a note: a recording bar appears, then the words are pasted in with the um taken out"></p>

- **Dictation.** Hold Right ⌥ (or any key you pick), talk, let go. The text appears wherever your cursor is. Tap instead of holding to talk hands-free.
- **Call notes.** Record a Zoom, Meet, Teams, FaceTime, Slack, Discord or WhatsApp call. You get a transcript that says who said what: **You** from your microphone, the others from your Mac's sound, told apart as Speaker 1, Speaker 2 and so on. Rename them once and it sticks. Calls name themselves: after the calendar event at the time (your Mac's calendars, including Google or Outlook added in Internet Accounts, past calls too), or after the people on the other side once they have names. An unnamed call suggests who it was with, from greetings like "Hi Sam", and your AI app can name calls too: with a Google Calendar or Outlook connector, the "Name calls from my calendar" prompt matches each call to its event and tells Chinwag who was invited.

<p align="center"><img src="docs/call-notes.gif" width="640" alt="A call starting prompt, a Call saved receipt, then a transcript labelled by speaker"></p>

- **Laptop speakers work.** On speakers, your microphone also picks up the other side. Chinwag measures how late their sound reaches your mic and follows it through the call, so their words don't turn up in your lines. Headphones still give the cleanest copy.
- **Listen and fix.** Click a line's time to play the call from there, line by line, with the echo taken out and the side not talking turned down. The pencil at the end of each line fixes its words.
- **A cleaner copy after the call.** When a call ends, Chinwag goes through the saved audio again, one whole turn at a time. On a real one-hour call this got more everyday words right than the live text, with the same names. The live version is kept as the previous version.
- **Double-check names and numbers.** Optionally, a second speech engine ([NVIDIA Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), also on your Mac) listens to the call again. Where it hears a name or number differently, the word is marked in orange so you know where to listen; click a line's time to hear it. The two engines make different mistakes: on our test call Whisper got the names right and Parakeet the everyday words, so where they disagree is where the errors are. Run-on lines also get Parakeet's punctuation, without changing a word.
- **Flag a moment.** Press the flag on the call strip when something matters. It shows in the transcript, and your AI app sees it.
- **History, vocabulary and clean-up.** Every snippet is kept on your Mac to search and copy. Teach it names it mishears. Filler words come out, and on macOS 26 with Apple Intelligence an optional tidy-up pass runs on Apple's on-device model.

## Privacy

- Speech is turned into text by [whisper.cpp](https://github.com/ggml-org/whisper.cpp) running Whisper large-v3-turbo on your Mac's GPU.
- The optional second engine is NVIDIA Parakeet TDT 0.6B v3, run by whisper.cpp's `parakeet-cli` on your Mac (a 670 MB download when you turn it on).
- Speakers are told apart by [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx), also on your Mac.
- Chinwag makes three kinds of network request, and none of them send anything about you:
  - the speech model download (574 MB), once, on first launch, and the second engine's (670 MB) if you turn it on;
  - an update check once a day, which asks GitHub for the latest version number (turn it off in Settings);
  - the update itself, only when you click Update. It's installed only if its checksum matches, it's signed by the same developer, and macOS accepts it as notarised.
- The sidebar shows a running count of bytes uploaded. It stays at 0.
- History lives in `~/Library/Application Support/Chinwag`. Call transcripts are Markdown files in its `meetings` folder.

Don't take our word for it: read the code, or turn your Wi‑Fi off after the model downloads.

Recording calls has legal rules in most places. Tell the other people first.

## Ask an AI about your calls

Chinwag can act as a local [MCP](https://modelcontextprotocol.io) server, so an AI app you already use can read your transcripts when you ask, including a call that's still going. "What did Tom say about the launch date?" "Catch me up on the last five minutes."

**Claude Desktop:** Settings → Connect an AI → Install, or download `Chinwag.mcpb` from the [latest release](https://github.com/mcvalosborne/chinwag/releases/latest) and open it. Claude asks you to confirm, and Chinwag shows up under Settings → Extensions.

**Claude Code:**

```
claude mcp add --scope user chinwag -- /Applications/Chinwag.app/Contents/MacOS/Chinwag --mcp
```

**Codex** (including Codex in the ChatGPT Mac app): `codex mcp add chinwag -- /Applications/Chinwag.app/Contents/MacOS/Chinwag --mcp`

**Cursor and other apps** that run local MCP servers: Settings → Connect an AI copies the config. The command is `Chinwag.app/Contents/MacOS/Chinwag` with the argument `--mcp`.

It gives the AI these tools: `list_calls`, `get_call`, `search` and `recent_dictations` read your calls and dictations, and `retranscribe_call` asks Chinwag to transcribe a call again from its saved audio. `rename_call`, `set_invited` (who was on the calendar invite) and `name_speaker` let it name calls and people. That one keeps the old transcript unless the new one covers at least as much of the call and keeps 90% of the words, and a replaced transcript is kept as the previous version (Restore previous version on the call screen). In `get_call`, words the engines weren't sure of are marked `[check: …]` and flagged moments say `FLAGGED`.

**Name calls from your calendar.** If your AI app can read your calendar (a Google Calendar or Outlook connector), ask it to "name my calls from my calendar" (in Claude Desktop, the `name_calls_from_calendar` prompt). It finds the event at each call's start time, names the call after it, and tells Chinwag who was invited: with one other person, the other side is named after them as a guess for you to confirm; with several, they're offered when you name speakers. Chinwag never sees your Google login. To have this happen by itself after every call instead, add your Google or Outlook account in System Settings → Internet Accounts with Calendars on, and turn on calendar naming in Chinwag.

**Notes from calls.** Ask your AI app for "notes from my last call" (in Claude Desktop, the `notes_from_call` prompt). It saves decisions, commitments, actions and open questions with `save_note`, each with the exact words from the transcript as its quote. Chinwag checks the quote is really in the call and refuses the note if not, so every note points at what was said, by whom, and when. A note can replace an older one (a date moved) and the old one is kept, so "what did we agree, and did it change?" has an answer: `list_notes` reads them back across calls. Notes show on the call screen and in its Markdown file, and live in `notes.jsonl`, a plain file that's only ever added to. It reads files on your Mac and opens no network port. Chinwag itself still uploads nothing, but the AI app sends whatever it reads to its own servers, so only connect one you're happy to share transcripts with. ChatGPT's chat and Grok Bot run connectors on their own computers, so they can't start it. Settings → Connect an AI has a prompt that points Grok Bot (or any AI app that can read files on your Mac) at the transcript files, and for ChatGPT you can copy a transcript from the call. Full guide: [connect Chinwag to Claude, ChatGPT, Codex, Cursor and Grok](https://chinwag.uk/blog/connect-chinwag-to-ai).

## Build from source

Needs Homebrew and the Xcode Command Line Tools (not full Xcode).

```
git clone https://github.com/mcvalosborne/chinwag ~/chinwag && ~/chinwag/install.sh
```

This installs `whisper-cpp`, downloads the model, and builds `~/Applications/Chinwag.app`. Then allow **Microphone** and **Accessibility** in System Settings → Privacy & Security. Call recording also asks for **System Audio Recording** (macOS 14.4+).

A source build is signed ad hoc, so macOS forgets the Accessibility permission after each rebuild. Tick it again.

To build the disk image: `brew install cmake create-dmg`, then `./dmg.sh`. Add `--notarize` with a Developer ID certificate and a notarytool keychain profile (`NOTARY_PROFILE`).

## Report a problem

In the app: Help → Report a Problem, or Settings → Report. Choose a [GitHub issue](https://github.com/mcvalosborne/chinwag/issues) (public) or an email to [hello@chinwag.uk](mailto:hello@chinwag.uk) (private). Both start with your versions filled in.

## Support it

Chinwag is free. If it saves you a subscription, you can [chip in what you like](https://chinwag.uk/#tip).

## Licence

MIT. See [LICENSE](LICENSE). whisper.cpp and the Whisper weights are MIT; sherpa-onnx is Apache 2.0; the echo canceller is from [SpeexDSP](https://github.com/xiph/speexdsp) (BSD-3, in `Vendor/speexdsp`).
