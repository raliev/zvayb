#!/usr/bin/env python3
"""Converts Yandex Cup 2023 (NeuroSwipe) swipes into training shards.

  python prepare_yandex.py --zip data.zip --out nn_data              # all ~6M train swipes
  python prepare_yandex.py --zip data.zip --out nn_data --limit 300000

Each shard (npz): points float16 [N, 160, 2] in our layout units, resampled
every 0.2 key widths and padded with the last point; frames uint8 [N];
labels int8 [N, 32] (letter codes, -1 padded); label_len uint8 [N].
valid.npz holds the real-user validation swipes (labels from valid.ref).
"""
import argparse, io, json, os, sys, zipfile
from multiprocessing import Pool
import numpy as np
from common import ALPHABET, MAX_FRAMES, resample, frames_for, grid_mapper

CODE = {c: i for i, c in enumerate(ALPHABET)}
MAX_LABEL = 32
_mappers = {}


def convert(args):
    line, word = args
    d = json.loads(line)
    c = d["curve"]
    word = (word if word is not None else d.get("word", "")).strip().lower().replace("ё", "е")
    if not word or len(word) > MAX_LABEL or any(ch not in CODE for ch in word):
        return None
    g = c["grid"]
    key = (g.get("grid_name"), g["width"], g["height"])
    if key not in _mappers:
        try:
            _mappers[key] = grid_mapper(g)
        except (KeyError, ZeroDivisionError):
            return None
    f = _mappers[key]
    pts = [f(x, y) for x, y in zip(c["x"], c["y"])]
    if len(pts) < 2:
        return None
    n = frames_for(pts)
    if n < len(word):          # CTC needs at least one frame per letter
        return None
    r = resample(pts, n)
    arr = np.empty((MAX_FRAMES, 2), dtype=np.float16)
    arr[:n] = r
    arr[n:] = r[-1]
    lab = np.full(MAX_LABEL, -1, dtype=np.int8)
    lab[:len(word)] = [CODE[ch] for ch in word]
    return arr, n, lab, len(word)


def write(out, name, rows):
    pts, fr, lab, ll = zip(*rows)
    np.savez(os.path.join(out, name), points=np.stack(pts), frames=np.array(fr, np.uint8),
             labels=np.stack(lab), label_len=np.array(ll, np.uint8))
    print(f"  {name}: {len(rows)} swipes", file=sys.stderr, flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--zip", required=True)
    ap.add_argument("--out", default="nn_data")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--shard", type=int, default=500_000)
    ap.add_argument("--workers", type=int, default=os.cpu_count())
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    z = zipfile.ZipFile(args.zip)

    with Pool(args.workers) as pool:
        refs = z.read("valid.ref").decode("utf-8").split("\n")
        lines = z.read("valid.jsonl").decode("utf-8").splitlines()
        rows = [r for r in pool.map(convert, zip(lines, refs), chunksize=500) if r]
        write(args.out, "valid.npz", rows)

        def train_lines():
            with z.open("train.jsonl") as f:
                for i, line in enumerate(io.TextIOWrapper(f, encoding="utf-8")):
                    if args.limit and i >= args.limit:
                        return
                    yield line, None
        rows, shard = [], 0
        for r in pool.imap(convert, train_lines(), chunksize=2000):
            if r:
                rows.append(r)
            if len(rows) >= args.shard:
                write(args.out, f"train_{shard:03d}.npz", rows); rows, shard = [], shard + 1
        if rows:
            write(args.out, f"train_{shard:03d}.npz", rows)


if __name__ == "__main__":
    main()
