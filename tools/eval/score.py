#!/usr/bin/env python3
"""Score `Chinwag --eval` outputs. Standard library only.

  score.py check  CHECKLIST.json  HYP.tsv [HYP2.tsv ...]   known right/wrong words at known times
  score.py wer    REF.tsv HYP.tsv [--from S] [--to S]      word error rate per side vs a hand transcript
  score.py agree  A.tsv B.tsv [--from S] [--to S] [--show] how often two outputs agree, and where not
  score.py names  VOCAB.txt BASE.tsv HYP.tsv               where a vocabulary run added list words

TSV lines: start-seconds, side (You/Them), lowest word confidence or -, text. A hand transcript
(REF.tsv) uses the same columns; its times only need to be roughly right (within a turn).

CHECKLIST.json is a list of {"t": secs, "who": "Them", "want": ["chairs"], "bad": ["shares"],
"label": "...", "window": 25}. "want" and "bad" are alternatives; matching is on lowercased text
of that side's lines starting within `window` seconds (default 25) of t.

Keep checklists, hand transcripts and outputs next to the call, not in the repo: they hold call
content.
"""
import json, re, sys
from difflib import SequenceMatcher

FILLERS = {"um", "uh", "er", "erm", "ah", "mm", "hmm", "mhm", "uh-huh", "mm-hmm"}


def load(path):
    rows = []
    for line in open(path, encoding="utf-8"):
        if line.startswith("#") or not line.strip():
            continue
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 4:
            continue
        rows.append((float(parts[0]), parts[1], parts[2], parts[3]))
    return rows


def words(text):
    text = text.lower().replace("’", "'")
    text = re.sub(r"(?<=\d),(?=\d)", "", text)          # 10,000 -> 10000
    toks = re.findall(r"[a-z0-9']+", text)
    return [t.strip("'") for t in toks if t.strip("'") and t not in FILLERS]


def side_words(rows, who, lo, hi):
    out = []
    for t, w, _, text in rows:
        if w == who and lo <= t <= hi:
            out += words(text)
    return out


def edit_distance(ref, hyp):
    prev = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        cur = [i] + [0] * len(hyp)
        for j, h in enumerate(hyp, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (r != h))
        prev = cur
    return prev[-1]


def opt(args, name, default):
    return float(args[args.index(name) + 1]) if name in args else default


def cmd_check(args):
    checks = json.load(open(args[0], encoding="utf-8"))
    hyps = [(p.rsplit("/", 1)[-1], load(p)) for p in args[1:]]
    totals = {name: [0, 0, 0] for name, _ in hyps}   # right, wrong-known, missing
    print("%-34s" % "check" + "".join("%-22s" % n[:21] for n, _ in hyps))
    for c in checks:
        win = c.get("window", 25)
        cells = []
        for name, rows in hyps:
            text = " ".join(x[3] for x in rows if x[1] == c["who"] and abs(x[0] - c["t"]) <= win)
            norm = " " + " ".join(words(text)) + " "
            def has(alts):
                return next((a for a in alts if " " + " ".join(words(a)) + " " in norm), None)
            got, bad = has(c["want"]), has(c.get("bad", []))
            if got:
                cells.append("right"); totals[name][0] += 1
            elif bad:
                cells.append("wrong: " + bad); totals[name][1] += 1
            else:
                cells.append("other"); totals[name][2] += 1
        print("%-34s" % c.get("label", c["want"][0])[:33] + "".join("%-22s" % x[:21] for x in cells))
    print()
    for name, (r, w, m) in totals.items():
        print("%-40s right %2d   known-wrong %2d   other %2d   of %d" % (name, r, w, m, len(checks)))


def cmd_wer(args):
    ref, hyp = load(args[0]), load(args[1])
    lo, hi = opt(args, "--from", 0), opt(args, "--to", 1e9)
    for who in ("You", "Them"):
        r, h = side_words(ref, who, lo, hi), side_words(hyp, who, lo, hi)
        if r:
            e = edit_distance(r, h)
            print("%-5s WER %.1f%%  (%d errors / %d reference words, %d output words)" % (who, 100 * e / len(r), e, len(r), len(h)))


def cmd_agree(args):
    a, b = load(args[0]), load(args[1])
    lo, hi = opt(args, "--from", 0), opt(args, "--to", 1e9)
    for who in ("You", "Them"):
        wa, wb = side_words(a, who, lo, hi), side_words(b, who, lo, hi)
        if not wa and not wb:
            continue
        sm = SequenceMatcher(None, wa, wb, autojunk=False)
        reps = [op for op in sm.get_opcodes() if op[0] == "replace"]
        print("%-5s agreement %.3f  words %d vs %d  replacements %d" % (who, sm.ratio(), len(wa), len(wb), len(reps)))
        if "--show" in args:
            for _, i1, i2, j1, j2 in reps:
                print("   %-30s | %s" % (" ".join(wa[i1:i2])[:30], " ".join(wb[j1:j2])[:40]))


def cmd_names(args):
    vocab = [l.strip() for l in open(args[0], encoding="utf-8") if l.strip() and not l.startswith("#")]
    base, hyp = load(args[1]), load(args[2])
    for term in vocab:
        key = " " + " ".join(words(term)) + " "
        first = " " + words(term)[0] + " " if words(term) else key
        def hits(rows, k):
            return [(t, w, x) for t, w, _, x in rows if k in " " + " ".join(words(x)) + " "]
        hb, hh = hits(base, first), hits(hyp, first)
        print("%-20s baseline %3d   with list %3d" % (term[:20], len(hb), len(hh)))
        base_times = [(t, w) for t, w, _ in hb]
        for t, w, x in hh:
            if not any(w == bw and abs(t - bt) < 10 for bt, bw in base_times):
                print("    new at %6.1f %-4s %s" % (t, w, x[:110]))


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print(__doc__); sys.exit(2)
    {"check": cmd_check, "wer": cmd_wer, "agree": cmd_agree, "names": cmd_names}[sys.argv[1]](sys.argv[2:])
