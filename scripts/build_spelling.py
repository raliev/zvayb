#!/usr/bin/env python3
"""Builds Sources/SwipeCore/Resources/ru_spelling.txt from the DAWG written by
build_model.py and the OpenCorpora forms.

A swipe can't tell е from ё or ь from ъ (they share a key), and the dictionary
holds both spellings: "елка" (how most people type it) and "ёлка". The decoder
offers the proper spelling unless the plain one is a word of its own ("все"
and "всё", "небо" and "нёбо"). Two lists make that decision at run time:

  <word>\tplain    е/ь spelling that is a word of its own; kept next to its ё/ъ twin
  <word>\tdubious  ё/ъ spelling missing from OpenCorpora (a subtitle typo like
                   "ёще"); never preferred over the plain one

Only words whose swipe is shared with another dictionary word are listed.

Usage: scripts/build_spelling.py --forms oc_forms.txt
"""
import argparse, os, struct
import numpy as np

ALPHABET = "абвгдежзийклмнопрстуфхцчшщъыьэюяё"
RES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "SwipeCore", "Resources")


def dawg_words(path):
    data = open(path, "rb").read()
    n = struct.unpack("<I", data[4:8])[0]
    edges = np.frombuffer(data[8:8 + 4 * n], dtype="<u4")
    stack = [(0, "")]
    while stack:
        i, prefix = stack.pop()
        if i == 0xFFFFFF:
            continue
        while True:
            e = int(edges[i])
            w = prefix + ALPHABET[e & 0x3F]
            if e & 0x80:
                yield w
            stack.append((e >> 8, w))
            if e & 0x40:
                break
            i += 1


def fold(w): return w.replace("ё", "е").replace("ъ", "ь")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--forms", required=True, help="OpenCorpora forms, one per line")
    args = ap.parse_args()
    forms = set(open(args.forms, encoding="utf-8").read().split())
    vocab = set(dawg_words(os.path.join(RES, "ru_dawg.bin")))

    groups = {}
    for w in vocab:
        groups.setdefault(fold(w), []).append(w)
    plain, dubious = [], []
    for ws in groups.values():
        if len(ws) < 2:
            continue
        special = [w for w in ws if w != fold(w)]
        dubious += [w for w in special if w not in forms]
        if any(w in forms for w in special):
            plain += [w for w in ws if w == fold(w) and w in forms]
    with open(os.path.join(RES, "ru_spelling.txt"), "w", encoding="utf-8") as f:
        for w in sorted(plain):
            f.write(w + "\tplain\n")
        for w in sorted(dubious):
            f.write(w + "\tdubious\n")
    print(f"{len(plain)} plain, {len(dubious)} dubious")


if __name__ == "__main__":
    main()
