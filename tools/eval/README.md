# Speech engine test bench

Compare engines and settings on a real call you recorded, without changing the call.

```
build/Chinwag.app/Contents/MacOS/Chinwag --eval <call id> [--engine whisper|parakeet] [--model file]
    [--vocab names.txt] [--prefix "text"] [--from secs] [--to secs] --out run.tsv
build/Chinwag.app/Contents/MacOS/Chinwag --eval <call id> --doubts [--cache heard.json]
```

- The call is cut into turns exactly as "transcribe again" cuts it. Whisper runs in its own
  whisper-server (port 8179, or `CHINWAG_EVAL_PORT`), so the running app is untouched.
- `--doubts` prints what the second opinion would mark on the saved transcript, without saving.
- Score with `score.py` (standard library only): `check` against a checklist of known right/wrong
  words, `wer` against a hand transcript, `agree` between two runs, `names` for words a name list added.

Keep checklists, hand transcripts and outputs next to the call
(`~/Library/Application Support/Chinwag/eval/`), never in this repo: they hold call content.

## Findings so far (one 67-minute two-person call, December 2026)

Checklist of 22 spots where Chinwag and another app's transcript disagreed and the right answer was
clear from context (biased towards hard spots, so only useful for comparing runs):

| Run | Right | Known wrong |
|---|---|---|
| Live transcript as saved | 8 | 13 |
| Whisper large-v3-turbo q5, "transcribe again" path | 12 | 6 |
| Parakeet TDT 0.6B v3 (f16 and q8 agree 99.5%) | 7–8 | 3 |

- The post-call pass beat the live text on everyday words and kept the names. Now the default.
- Parakeet fixes everyday English and writes proper punctuation, but misses names and numbers
  Whisper gets (a company name, a year). Whisper and Parakeet disagree
  on about 5 words a minute; where they disagree is where the errors are. That's the second opinion.
- A name list in Whisper's prompt (the call's names, best case) fixed 5 names but broke 3 everyday
  words and added a name where none was said. Not shipped. Instead, words that sound like a name
  you know (vocabulary, people, invite, title) get a "maybe <name>" mark: on the same call, 5
  suggestions, all right. Ordinary dictionary words are never suggested as names.
- The second opinion marks names and numbers the engines heard differently: 51 spots on 43 lines
  over 67 minutes, and they include every name and number error in the checklist. Copying
  Parakeet's punctuation onto run-on lines (only where both heard the same word) fixed 46 of 120.
- A punctuated sentence at the front of Whisper's prompt halved run-on lines (102 → 55) but
  dropped about 200 words and fell from 12 to 7 right on the checklist. Not shipped.
