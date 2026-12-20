#!/usr/bin/env python3
"""Builds <lang>_bigram.bin, the word bigram model of the phrase-swipe mode.

For every word pair seen at least --min-count times in a Leipzig Wortschatz
sentence corpus it stores -ln P(word | previous word). "<s>" stands for the
start of a clause. The decoder interpolates it with the unigram frequencies
from <lang>_freq.bin.

Format (little endian): "BIGR", u32 count, u64 keys[count] sorted, u8 costs[count].
key = fnv1a(prev) * 0x9E3779B97F4A7C15 ^ fnv1a(word) (wrapping, 64 bit);
cost = round(-ln P * 8), clamped to 255. Words are lowercased, ё -> е.

Usage: scripts/build_bigrams.py --lang ru [--corpus rus-ru_web-public_2019_1M.tar.gz] [--min-count 3]
"""
import argparse, collections, math, os, re, struct, sys, tarfile, tempfile, urllib.request

CORPORA = {
    "ru": ("https://downloads.wortschatz-leipzig.de/corpora/rus-ru_web-public_2019_1M.tar.gz", r"[а-яё]+(?:-[а-яё]+)*"),
    "en": ("https://downloads.wortschatz-leipzig.de/corpora/eng_news_2020_1M.tar.gz", r"[a-z]+(?:'[a-z]+)?"),
}
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "SwipeCore", "Resources")
MASK = (1 << 64) - 1


def fnv1a(s):
    h = 0xcbf29ce484222325
    for b in s.encode("utf-8"):
        h = ((h ^ b) * 0x100000001b3) & MASK
    return h


def sentences(path):
    tar = tarfile.open(path)
    member = next(m for m in tar.getmembers() if m.name.endswith("-sentences.txt"))
    for line in tar.extractfile(member):
        yield line.decode("utf-8").split("\t", 1)[-1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lang", default="ru", choices=CORPORA)
    ap.add_argument("--corpus", help="local Leipzig *.tar.gz")
    ap.add_argument("--min-count", type=int, default=3)
    a = ap.parse_args()
    url, pattern = CORPORA[a.lang]
    path = a.corpus or os.path.join(tempfile.gettempdir(), url.rsplit("/", 1)[1])
    if not os.path.exists(path):
        print("downloading", url, file=sys.stderr)
        urllib.request.urlretrieve(url, path)

    word = re.compile(pattern)
    uni, bi = collections.Counter(), collections.Counter()
    for s in sentences(path):
        # Clauses: a phrase swipe never crosses sentence punctuation.
        for chunk in re.split(r"[.!?;:()\"«»—]", s.lower().replace("ё", "е")):
            ws = ["<s>"] + word.findall(chunk)
            if len(ws) < 2:
                continue
            uni.update(ws[:-1])
            bi.update(zip(ws, ws[1:]))

    entries = []
    for (p, w), c in bi.items():
        if c >= a.min_count:
            key = ((fnv1a(p) * 0x9E3779B97F4A7C15) & MASK) ^ fnv1a(w)
            entries.append((key, min(255, round(-math.log(c / uni[p]) * 8))))
    entries.sort()
    out = os.path.join(OUT, f"{a.lang}_bigram.bin")
    with open(out, "wb") as f:
        f.write(b"BIGR" + struct.pack("<I", len(entries)))
        f.write(struct.pack(f"<{len(entries)}Q", *(k for k, _ in entries)))
        f.write(bytes(c for _, c in entries))
    print(f"{out}: {len(entries)} bigrams, {os.path.getsize(out) / 1e6:.1f} MB", file=sys.stderr)


if __name__ == "__main__":
    main()
