#!/usr/bin/env python3
"""Compare two swipe-type runs: metrics side by side and every swipe whose result changed.

Usage: compare.py BEFORE AFTER [-o compare.md]
BEFORE/AFTER are run directories (or their run.json). The markdown is meant
for reading and for pasting into an LLM; it states up front whether the runs
are comparable (same texts, seed, samples, profile).
"""
import argparse, json, os, sys

CLS = ["ok", "pick", "form", "miss"]
NAMES = {"ok": "ok", "pick": "pick", "form": "form", "miss": "miss"}


def load(p):
    if os.path.isdir(p):
        p = os.path.join(p, "run.json")
    with open(p, encoding="utf-8") as f:
        return json.load(f)


def stats(run, key="cls", lang=None):
    s = dict(n=0, ok=0, pick=0, form=0, miss=0)
    for w in run["words"]:
        if lang and w.get("lang") != lang:
            continue
        for x in w["samples"]:
            s["n"] += 1
            s[x[key]] += 1
    s["effort"] = (s["pick"] + 2 * s["form"] + 3 * s["miss"]) / s["n"] if s["n"] else 0
    return s


def pct(s, k):
    return 100 * s[k] / s["n"] if s["n"] else 0


def describe(m):
    return (f"code {m['git']}{' +uncommitted' if m['gitDirty'] else ''}, seed {m['seed']}, {m['samples']} swipes/word, "
            f"profile {m['profile']} (noise {m['noise']}, cut {m['cut']}), context {m.get('contextModel') or 'off'} "
            f"(weights {m['ctxWeight']}/{m['priorWeight']}), neural {m.get('neuralDecoder') or 'off'}, compute {m['compute']}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("before")
    ap.add_argument("after")
    ap.add_argument("-o", "--out", default="-")
    a = ap.parse_args()
    A, B = load(a.before), load(a.after)
    ma, mb = A["meta"], B["meta"]
    out = []
    p = out.append

    p("# swipe-type: before vs after\n")
    p(f"- before: {describe(ma)}")
    p(f"- after: {describe(mb)}")
    same_texts = [d["sha256"] for d in A["docs"]] == [d["sha256"] for d in B["docs"]]
    same_swipes = same_texts and all(ma[k] == mb[k] for k in ("seed", "samples", "noise", "cut"))
    if not same_texts:
        p("- **Texts differ**: only the totals are comparable, not individual words.")
    elif not same_swipes:
        p("- Same texts but different swipe settings (seed/samples/noise/cut): the swipes themselves differ, "
          "so per-word changes are partly noise.")
    else:
        p("- Same texts and identical synthetic swipes: every difference below comes from the code, models or weights.")
    changed_fp = [k for k in sorted(set(ma["fingerprints"]) | set(mb["fingerprints"]))
                  if ma["fingerprints"].get(k) != mb["fingerprints"].get(k)]
    if changed_fp:
        p(f"- Changed files: {', '.join(changed_fp)}")
    p("")
    p("Classes per swipe: ok = first suggestion right; pick = among suggestions; form = right stem, ending fixed by hand; "
      "miss = retyped. Effort = mean of 0/1/2/3 for these (lower is better).\n")

    p("| set | swipes | ok | pick | form | miss | effort |")
    p("|---|---|---|---|---|---|---|")
    langs = sorted({w["lang"] for r in (A, B) for w in r["words"] if w.get("lang") and w["samples"]})
    for label, key, lang in [("all", "cls", None)] + [(l, "cls", l) for l in langs] + [("all, no context", "plainCls", None)]:
        sa, sb = stats(A, key, lang), stats(B, key, lang)
        cells = []
        for k in CLS:
            d = pct(sb, k) - pct(sa, k)
            cells.append(f"{pct(sa, k):.1f} → {pct(sb, k):.1f} ({d:+.1f})")
        d = sb["effort"] - sa["effort"]
        verdict = "better" if d < -1e-9 else "worse" if d > 1e-9 else "same"
        p(f"| {label} | {sa['n']} → {sb['n']} | " + " | ".join(cells) + f" | {sa['effort']:.3f} → {sb['effort']:.3f} ({d:+.3f}, {verdict}) |")
    p("")

    if not same_texts:
        write(out, a.out)
        return

    better, worse, other = [], [], []
    for wa, wb in zip(A["words"], B["words"]):
        if not wa["samples"] or len(wa["samples"]) != len(wb["samples"]):
            continue
        for k, (xa, xb) in enumerate(zip(wa["samples"], wb["samples"])):
            ta, tb = (xa["cands"][0]["w"] if xa["cands"] else ""), (xb["cands"][0]["w"] if xb["cands"] else "")
            if xa["cls"] == xb["cls"] and ta == tb and xa.get("rank") == xb.get("rank"):
                continue
            row = (wa["i"], k + 1, wa["text"], xa["cls"], ta, xa.get("rank"), xb["cls"], tb, xb.get("rank"), (wa.get("context") or "")[-30:])
            da, db = CLS.index(xa["cls"]), CLS.index(xb["cls"])
            ra, rb = (xa.get("rank") if xa.get("rank") is not None else 99), (xb.get("rank") if xb.get("rank") is not None else 99)
            (better if (db, rb) < (da, ra) else worse if (db, rb) > (da, ra) else other).append(row)

    p(f"Swipes changed: {len(better)} better, {len(worse)} worse, {len(other)} different first word with the same class.\n")
    for title, rows in (("Worse", worse), ("Better", better), ("Same class, different first word", other)):
        if not rows:
            continue
        p(f"## {title}\n")
        p("| # | swipe | word | before | first word before | after | first word after | context |")
        p("|---|---|---|---|---|---|---|---|")
        for i, k, t, ca, ta, ra, cb, tb, rb, ctx in rows:
            fa = f"{ca}" + (f" (rank {ra + 1})" if ca == "pick" else "")
            fb = f"{cb}" + (f" (rank {rb + 1})" if cb == "pick" else "")
            ctx = ctx.replace("\n", "⏎").replace("|", "\\|")
            p(f"| {i} | {k} | {t} | {fa} | {ta} | {fb} | {tb} | …{ctx} |")
        p("")
    write(out, a.out)


def write(lines, path):
    text = "\n".join(lines) + "\n"
    if path == "-":
        sys.stdout.write(text)
    else:
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)


if __name__ == "__main__":
    main()
