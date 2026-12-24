#!/usr/bin/env python3
"""Swipe journal (JSONL) -> table for analysis, with what each word finally became.

The journal records the decoder's candidates, the word inserted and its outcome
(kept / deleted / edited), but not the final text. That is recovered from the
next swipe's `context` (the text before the cursor then): if it still contains
this swipe's context, the token right after it is what the word turned into.
A deleted swipe followed by another one in the same place is a retry; the
retry chain's last word is what the user meant.

Usage: swipe_log_table.py swipes.jsonl [-o out.tsv|out.csv] [--replay ru.tsv en.tsv]
--replay merges `swipe-eval --replay` output (decoder re-run without and with
the context model) as columns noctx_top / ctx_top / ctx_effect.
"""
import argparse, csv, json, re, sys
from datetime import datetime

WORD = re.compile(r"[\w'-]+", re.U)


def norm(w):
    return w.lower().replace("ё", "е")


def tokens(s):
    return WORD.findall(s)


def prev_word(ctx):
    """Last word of the context if it directly precedes the cursor (same sentence)."""
    m = re.search(r"([\w'-]+)([^\w'-]*)$", ctx, re.U)
    if not m:
        return "", ""
    gap = m.group(2)
    return m.group(1), ("sentence" if re.search(r"[.!?\n]", gap) else "")


def final_word(cur, nxt):
    """Word at this swipe's place as seen in the next swipe's context, or None."""
    ctx = cur["context"]
    n = nxt["context"]
    anchor = ctx[-20:]
    if anchor:
        i = n.rfind(anchor)
        if i < 0:
            return None
        rest = n[i + len(anchor):]
    else:
        # Start of the field: the next context must start here too (not truncated).
        if len(n) >= 80:
            return None
        rest = n
    m = re.match(r"\s*([\w'-]+)", rest, re.U)
    return m.group(1) if m else ""


def siblings(a, b):
    """Same stem, different ending (пришла / пришли, другие / другое)."""
    a, b = norm(a), norm(b)
    if a == b or min(len(a), len(b)) < 3:
        return False
    k = 0
    while k < min(len(a), len(b)) and a[k] == b[k]:
        k += 1
    return k >= max(3, min(len(a), len(b)) - 3)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("log")
    ap.add_argument("-o", "--out", default="-")
    ap.add_argument("--replay", nargs="*", default=[])
    a = ap.parse_args()
    rows = [json.loads(l) for l in open(a.log, encoding="utf-8") if l.strip()]
    for r in rows:
        r["t"] = datetime.fromisoformat(r["date"].replace("Z", "+00:00"))

    out = []
    for i, r in enumerate(rows):
        nxt = rows[i + 1] if i + 1 < len(rows) else None
        gap = (nxt["t"] - r["t"]).total_seconds() if nxt else None
        fin = final_word(r, nxt) if nxt and gap < 600 else None
        retry_of = ""
        if i > 0 and rows[i - 1]["outcome"] == "deleted" and rows[i - 1]["context"] == r["context"] \
                and (r["t"] - rows[i - 1]["t"]).total_seconds() < 30:
            retry_of = str(i - 1)
        pw, pbreak = prev_word(r["context"])
        out.append(dict(
            idx=i, date=r["date"], gap_next=f"{gap:.0f}" if gap is not None else "",
            lang=r["language"], context=r["context"][-50:], prev=pw, prev_break=pbreak,
            top=r["candidates"][0] if r["candidates"] else "", word=r["word"], chosen=r["chosen"],
            outcome=r["outcome"], final=fin if fin is not None else "?", retry_of=retry_of,
            candidates=" | ".join(r["candidates"]),
        ))

    # Intended word: what the user ended up with at this place.
    for i, o in enumerate(out):
        if o["outcome"] == "deleted":
            # Follow the retry chain forward.
            j = i + 1
            while j < len(out) and out[j]["retry_of"] == str(j - 1) and out[j]["outcome"] == "deleted":
                j += 1
            o["intended"] = out[j]["final"] if j < len(out) and out[j]["retry_of"] == str(j - 1) else "?"
            if o["intended"] != "?" and j < len(out) and out[j]["final"] == "?":
                o["intended"] = out[j]["word"]
        elif o["final"] not in ("?", ""):
            o["intended"] = o["final"]
        elif o["outcome"] == "kept":
            o["intended"] = o["word"]
        else:
            o["intended"] = "?"

    for o in out:
        top, it = o["top"], o["intended"]
        cands = [norm(c) for c in o["candidates"].split(" | ")]
        if it == "?" or not top:
            kind = "unknown"
        elif norm(it) == norm(top) or norm(it).startswith(norm(top)) and o["outcome"] == "kept":
            kind = "ok"
        elif siblings(it, top):
            kind = "form"          # right stem, wrong ending: what context should fix
        elif norm(it) in cands:
            kind = "in_list"       # other word, but it was among the candidates
        else:
            kind = "miss"          # intended word not among candidates
        o["kind"] = kind
        o["rank"] = cands.index(norm(it)) if it != "?" and norm(it) in cands else ""

    replay = {}
    for path in a.replay:
        for line in open(path, encoding="utf-8"):
            p = line.rstrip("\n").split("\t")
            if len(p) == 5 and p[0].isdigit():
                replay[int(p[0])] = p
    for o in out:
        p = replay.get(o["idx"])
        o["noctx_top"], o["ctx_top"] = (p[2], p[3]) if p else ("", "")
        it = norm(o["intended"])
        if not p or it == "?":
            o["ctx_effect"] = ""
        else:
            fixed, broke = norm(p[3]) == it, norm(p[2]) == it
            o["ctx_effect"] = "fixes" if fixed and not broke else "hurts" if broke and not fixed else ""

    cols = ["idx", "date", "gap_next", "lang", "context", "prev", "prev_break", "top", "word", "chosen",
            "outcome", "final", "retry_of", "intended", "kind", "rank"] \
        + (["noctx_top", "ctx_top", "ctx_effect"] if a.replay else []) + ["candidates"]
    csv_out = a.out.endswith(".csv")
    # utf-8-sig so Excel and Numbers read Cyrillic in a .csv correctly.
    f = sys.stdout if a.out == "-" else open(a.out, "w", encoding="utf-8-sig" if csv_out else "utf-8", newline="")
    w = csv.DictWriter(f, fieldnames=cols, delimiter="," if csv_out else "\t")
    w.writeheader()
    w.writerows(out)


if __name__ == "__main__":
    main()
