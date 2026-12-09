# Plan: live echo removal that follows the real delay

## The problem

During a call, Chinwag takes the other side out of the mic with SpeexDSP (`LiveEcho` in
`Sources/Echo.swift`). It hands the canceller the computer audio 50 ms ahead of the mic
(`EchoCanceller.lead`), which was tuned on Mac mini speakers where the echo arrived 38 ms late.
The canceller can only model an echo that lands within its 300 ms tail after the reference.

On MacBook built-in speakers in a Teams call (9 Dec 2026) the echo arrived **300 ms** late and
drifted to 313 ms over the hour. That is 350 ms after the reference, past the tail, so live
removal took almost nothing out: the mic transcript picked up the other side's words and "You"
lines repeated "Them" lines.

Playback and transcribing again were fixed in `bffd298`: `EchoCanceller.delay` measures the
delay from the audio, and `clean` shifts the reference to suit. On that call this took 4–29 dB of
echo out of the other side's lines. The live path still uses the fixed 50 ms.

## Goal

Live transcripts on laptop speakers about as clean as with headphones: no "Them" words in "You"
lines during stretches where only the other side talks, and your own voice unchanged.

## Steps

### 1. Collect delays from real calls

- After each call, when the audio is packed, run `EchoCanceller.delay` on the saved files and
  log it to debug.log with the output device and the app (`echo delay 300 ms
BuiltInSpeakerDevice Teams`).
- Save the last measured delay for each output device in UserDefaults (`echoDelay.<output UID>`).
- No change to behaviour. A week of calls shows the spread across devices and apps
  (built-in speakers, AirPods, external monitors, Bluetooth).

### 2. Start from the remembered delay

- `LiveEcho` gets a variable `offset` in place of `lead`: `offset = 1408 - delay` samples, the
  same rule `clean` uses (it puts the echo 88 ms after the reference, where the canceller was
  tuned). Without a remembered delay it stays at the current 50 ms.
- With a long delay the offset goes negative: the reference comes from the past, so the mic
  never waits for it, and live text gets slightly faster.
- When `followOutputDevice` switches device, change to that device's remembered delay and
  reset the canceller (`speex_echo_state_reset`), since the old echo model no longer applies.

### 3. Measure while the call runs

- Every 5 s, on a background queue, run `delay` over the last 15 s of mic and computer audio
  (about 50 ms of work with vDSP).
- Accept an estimate only when it has a clear peak. Keep the median of the last three.
  Change the offset only when it moves by more than 20 ms, so drift is followed and the canceller
  isn't disturbed by noise.
- On a change over 100 ms, reset the canceller. On a smaller one let it adapt, after testing
  that it does.
- Save each accepted value as the device's remembered delay.

### 4. Test on saved calls before shipping

- Add `--live-echo-test <meeting id>`: feed the saved files through `LiveEcho` in 20 ms chunks
  with simulated arrival times (and some jitter), and write the cleaned mic.
- Measure the echo left, the same way the playback fix was checked: correlation with the
  computer audio at the echo delay, before and after.
- Run the cleaned mic through the speech engine (tools/eval). Count the other side's words in
  "You" lines during stretches where only the other side talks.
- Check your own voice: on "You" lines with no computer audio, the level changes by less than
  1 dB.
- Calls to use: the 9 Dec Teams call (300 ms) and a Mac mini call (38 ms), so the old case doesn't
  get worse.

### 5. Text safety net (optional, only if step 4 leaves gaps)

- After a call, drop words from a "You" line when the same run of words (4 or more) is in a
  "Them" line within 2 s. This catches echo the canceller missed. It runs on text only, and
  the dropped words stay in the previous version.

## Out of scope

- A longer canceller tail (say 600 ms) in place of measuring. It costs more CPU, settles more
  slowly and suppresses more of your own voice. Keep it as a fallback if measuring proves
  unreliable.
- macOS voice processing (`AVAudioEngine` voice processing I/O). It only knows about audio the
  app itself plays, not the meeting app's.

## Size

About a day: half a day for steps 1–3, half a day for the test hook and the eval runs. Step 1 can
ship on its own first, to start collecting delays.

## Progress (9 Dec 2026)

Built steps 1–4. Step 1 is always on. Steps 2–3 sit behind the `liveEchoTracking` default, off
until turned on (`defaults write uk.chinwag.Chinwag liveEchoTracking -bool true`).

Changes from the plan, from testing:

- Delays differ by app as well as device. The same MacBook speakers gave about 150 ms in
  Google Meet and WhatsApp, and 310 ms in Teams. Delays are remembered for each device and app,
  with the device alone as a fallback.
- Peaks at 700 ms or more were false on real calls, so they're ignored. Five post-call stretches
  need two that agree, and the value is the one most stretches agree on (within 10 ms), not the
  median.
- Live readings overlap (15 s every 5 s), so a stray stretch showed up 3–4 times in a row and
  briefly switched the delay to 49 or 793 ms. Now the first lock needs 3 readings that agree; a
  move after that needs 7 of the last 12 (a minute).

`--live-echo-test` results (echo left in the mic on the other side's lines, against the raw mic;
your voice alone):

| Call | Echo delay | Fixed 50 ms | Tracking | Your voice |
|---|---|---|---|---|
| Teams, 58 min | 300–315 ms | −0.4 dB | **−15.0 dB** (worst quarter −10.8) | −0.3 dB both |
| Meet, 67 min | 165–181 ms | −26.6 dB | −26.0 dB | −0.4 dB both |
| Meet, 69 min | ~129 ms | −15.5 dB | −15.6 dB | −0.3 dB both |
| Meet, 24 min | ~95 ms | −1.7 dB | −1.7 dB | −0.4 dB both |

Tracking fixes the long-delay case and matches fixed on the others. Delays on saved calls
(`--echo-delays`): Meet 95–180 ms, WhatsApp 130–150 ms, Zoom 120–170 ms, Teams ~310 ms.

Left: step 5, only if transcripts still show echo with tracking on.
