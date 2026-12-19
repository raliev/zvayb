#!/usr/bin/env python3
"""Downloads corpora, normalizes them, trains the BPE tokenizer and writes
token streams for train.py.

  python prepare.py --out data            # full run (several GB download)
  python prepare.py --out data --small    # quick smoke test

Sources (open licenses; see README): OpenSubtitles 2018 monolingual (OPUS) for
conversational text, Leipzig Wortschatz news + Wikipedia for written text.
"""
import argparse, gzip, io, os, random, sys, tarfile, urllib.request
import numpy as np
from tokenizers import Tokenizer, models, pre_tokenizers, decoders, trainers
from common import normalize, BOS, UNK

FULL = {
    "ru": [("opensubs", "https://object.pouta.csc.fi/OPUS-OpenSubtitles/v2018/mono/ru.txt.gz", 30_000_000),
           ("news", "https://downloads.wortschatz-leipzig.de/corpora/rus_news_2022_1M.tar.gz", 1_000_000),
           ("wiki", "https://downloads.wortschatz-leipzig.de/corpora/rus_wikipedia_2021_1M.tar.gz", 1_000_000)],
    "en": [("opensubs", "https://object.pouta.csc.fi/OPUS-OpenSubtitles/v2018/mono/en.txt.gz", 10_000_000),
           ("news", "https://downloads.wortschatz-leipzig.de/corpora/eng_news_2023_1M.tar.gz", 1_000_000)],
}
SMALL = {
    "ru": [("news", "https://downloads.wortschatz-leipzig.de/corpora/rus_news_2020_30K.tar.gz", 30_000)],
    "en": [("news", "https://downloads.wortschatz-leipzig.de/corpora/eng_news_2020_30K.tar.gz", 30_000)],
}


def log(*a): print(*a, file=sys.stderr, flush=True)


def download(url, cache):
    os.makedirs(cache, exist_ok=True)
    path = os.path.join(cache, url.rsplit("/", 1)[1])
    if not os.path.exists(path):
        log("downloading", url)
        tmp = path + ".part"
        urllib.request.urlretrieve(url, tmp)
        os.replace(tmp, path)
    return path


def lines_from(path, limit):
    """Yields raw sentences: OPUS .txt.gz has one per line; Leipzig tar has
    *-sentences.txt with 'id<TAB>sentence'."""
    n = 0
    if path.endswith(".txt.gz"):
        with gzip.open(path, "rt", encoding="utf-8", errors="ignore") as f:
            for line in f:
                yield line
                n += 1
                if n >= limit: return
    else:
        with tarfile.open(path) as tar:
            member = next(m for m in tar.getmembers() if m.name.endswith("-sentences.txt"))
            for raw in io.TextIOWrapper(tar.extractfile(member), encoding="utf-8", errors="ignore"):
                yield raw.split("\t", 1)[-1]
                n += 1
                if n >= limit: return


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="data")
    ap.add_argument("--small", action="store_true")
    ap.add_argument("--vocab", type=int, default=8192)
    ap.add_argument("--val-lines", type=int, default=20_000)
    args = ap.parse_args()
    sources = SMALL if args.small else FULL
    os.makedirs(args.out, exist_ok=True)
    cache = os.path.join(args.out, "downloads")

    text_path = os.path.join(args.out, "corpus.txt")
    log("normalizing")
    seen, count = set(), 0
    with open(text_path, "w", encoding="utf-8") as out:
        for lang, items in sources.items():
            for name, url, limit in items:
                kept = 0
                for raw in lines_from(download(url, cache), limit):
                    t = normalize(raw)
                    if len(t) < 3 or t.count(" ") > 60:
                        continue
                    h = hash(t)
                    if h in seen:          # subtitles repeat a lot ("да.", "что?")
                        continue
                    seen.add(h)
                    out.write(t + "\n")
                    kept += 1
                log(f"  {lang}/{name}: {kept} lines")
                count += kept
    seen.clear()

    log("training tokenizer")
    tok = Tokenizer(models.BPE(unk_token=UNK))
    tok.pre_tokenizer = pre_tokenizers.Metaspace(replacement="▁", prepend_scheme="always")
    tok.decoder = decoders.Metaspace(replacement="▁", prepend_scheme="always")
    alphabet = list("абвгдежзийклмнопрстуфхцчшщъыьэюяabcdefghijklmnopqrstuvwxyz0123456789.,!?'-▁")
    trainer = trainers.BpeTrainer(vocab_size=args.vocab, special_tokens=[BOS, UNK],
                                  initial_alphabet=alphabet, min_frequency=2, show_progress=False)
    def corpus_lines():   # training from the file directly would keep "\n" inside tokens
        with open(text_path, encoding="utf-8") as f:
            for line in f:
                yield line.rstrip("\n")
    tok.train_from_iterator(corpus_lines(), trainer)
    tok.save(os.path.join(args.out, "tokenizer.json"))
    bos = tok.token_to_id(BOS)

    log("encoding")
    with open(text_path, encoding="utf-8") as f:
        lines = f.read().splitlines()
    random.Random(0).shuffle(lines)
    val, train = lines[:args.val_lines], lines[args.val_lines:]
    with open(os.path.join(args.out, "val_sentences.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(val) + "\n")
    for name, part in (("val", val), ("train", train)):
        ids = []
        for i in range(0, len(part), 100_000):
            for enc in tok.encode_batch(part[i:i + 100_000]):
                ids.append(bos)
                ids.extend(enc.ids)
        arr = np.array(ids, dtype=np.uint16)
        arr.tofile(os.path.join(args.out, f"{name}.bin"))
        log(f"  {name}: {len(part)} lines, {len(arr) / 1e6:.1f}M tokens")
    log("done")


if __name__ == "__main__":
    main()
