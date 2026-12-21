#!/usr/bin/env python3
"""Builds the decoder's binary resources in Sources/SwipeCore/Resources:

  <lang>_dawg.bin      every known word form as a minimized DAWG
                       ru: OpenCorpora via pymorphy3-dicts-ru (CC-BY-SA) + frequent subtitle words
                       en: frequent subtitle words + contractions
  <lang>_freq.bin      word frequencies (FrequencyWords, OpenSubtitles 2018)
  <lang>_charlm.bin    4-gram character model: "how Russian/English does this look",
                       used to rank prefixes and to spell words not in the dictionary
  <lang>_variants.txt  swiped key -> spellings: en "dont" -> "don't", ru "почемуто" -> "почему-то"
  (ru_spelling.txt, which picks "ёлка" over "елка", is built afterwards by build_spelling.py)

Usage: pip install -r scripts/requirements.txt
       scripts/build_model.py --lang ru [--freq ru_full.txt] [--forms oc_forms.txt] [--hyphen-freq words.txt]
       scripts/build_model.py --lang en [--freq en_full.txt]
"""
import argparse, math, os, re, struct, sys, urllib.request
import numpy as np

# Alphabets must match Language.swift. The boundary symbol (word start/end) is len(alphabet).
LANGS = {
    "ru": dict(alphabet="абвгдежзийклмнопрстуфхцчшщъыьэюяё", word=r"^[а-яё]+$", min_extra=5),
    "en": dict(alphabet="abcdefghijklmnopqrstuvwxyz", word=r"^[a-z]+$", min_extra=3),
}
ALPHABET = CODE = BOUNDARY = SYMBOLS = WORD = None   # set in main() for the chosen language
FREQ_URL = "https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/content/2018/{lang}/{lang}_full.txt"
# The subtitle list splits "почему-то" into "почему" + "то", so hyphenated words
# are counted in a Leipzig web corpus (CC-BY) instead, rescaled to subtitle counts.
HYPHEN_URL = "https://downloads.wortschatz-leipzig.de/corpora/rus-ru_web-public_2019_1M.tar.gz"
HYPHEN = re.compile(r"^[а-яё]+(-[а-яё]+)+$")
# Productive hyphenated forms kept even when the corpus never saw them.
PARTICLE = re.compile(r"^(кое-|кой-|по-)|-(то|либо|нибудь|ка|таки|де|с)$")

# The subtitle tokenizer splits "don't" into "don" + "'t", so contractions are
# listed by hand: swiped key -> spelling, plus a token whose count stands in for
# the contraction's frequency (scaled).
EN_CONTRACTIONS = [
    ("dont", "don't", "don", 1), ("cant", "can't", "can", .15), ("wont", "won't", "won", .5),
    ("isnt", "isn't", "isn", 1), ("arent", "aren't", "aren", 1), ("wasnt", "wasn't", "wasn", 1),
    ("werent", "weren't", "weren", 1), ("doesnt", "doesn't", "doesn", 1), ("didnt", "didn't", "didn", 1),
    ("hasnt", "hasn't", "hasn", 1), ("havent", "haven't", "haven", 1), ("hadnt", "hadn't", "hadn", 1),
    ("couldnt", "couldn't", "couldn", 1), ("wouldnt", "wouldn't", "wouldn", 1),
    ("shouldnt", "shouldn't", "shouldn", 1), ("mustnt", "mustn't", "mustn", 1), ("aint", "ain't", "ain", 1),
    ("im", "I'm", "i", .15), ("ive", "I've", "i", .04), ("ill", "I'll", "i", .05), ("id", "I'd", "i", .03),
    ("youre", "you're", "you", .08), ("youve", "you've", "you", .02), ("youll", "you'll", "you", .02),
    ("youd", "you'd", "you", .01), ("hes", "he's", "he", .15), ("shes", "she's", "she", .15),
    ("its", "it's", "it", .25), ("were", "we're", "we", .1), ("weve", "we've", "we", .03),
    ("well", "we'll", "we", .04), ("wed", "we'd", "we", .01), ("theyre", "they're", "they", .1),
    ("theyve", "they've", "they", .02), ("theyll", "they'll", "they", .02), ("theyd", "they'd", "they", .01),
    ("thats", "that's", "that", .2), ("whats", "what's", "what", .25), ("wheres", "where's", "where", .2),
    ("whos", "who's", "who", .15), ("theres", "there's", "there", .2), ("heres", "here's", "here", .1),
    ("lets", "let's", "let", .4), ("hows", "how's", "how", .05), ("hed", "he'd", "he", .02),
    ("shed", "she'd", "she", .02), ("hell", "he'll", "he", .02), ("shell", "she'll", "she", .02),
    ("itll", "it'll", "it", .01), ("thatll", "that'll", "that", .01), ("wouldve", "would've", "would", .03),
    ("couldve", "could've", "could", .03), ("shouldve", "should've", "should", .03), ("yall", "y'all", "you", .002),
]
# Keys that are also ordinary words, so both spellings are offered.
EN_REAL_WORDS = {"well", "its", "ill", "id", "were", "wed", "shed", "hell", "shell", "lets", "cant", "wont"}
# Contraction stems the tokenizer leaves behind; not words on their own.
EN_JUNK = {"don", "didn", "doesn", "isn", "wasn", "weren", "couldn", "wouldn", "shouldn", "hasn",
           "haven", "hadn", "aren", "mustn", "ain", "ll", "ve", "re"}
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "SwipeCore", "Resources")
NO_CHILDREN = 0xFFFFFF


def log(*a): print(*a, file=sys.stderr, flush=True)


def load_freq(path, lang):
    lines = open(path, encoding="utf-8") if path else \
        urllib.request.urlopen(FREQ_URL.format(lang=lang)).read().decode("utf-8").splitlines()
    freq = {}
    for line in lines:
        p = line.split()
        if len(p) == 2 and WORD.match(p[0].lower()):
            w = p[0].lower()
            freq[w] = freq.get(w, 0) + int(p[1])
    return freq


def load_forms(path):
    """Plain and hyphenated OpenCorpora forms."""
    if path:
        words = open(path, encoding="utf-8").read().split()
    else:
        import pymorphy3
        m = pymorphy3.MorphAnalyzer()
        words = (w.lower() for w, *_ in m.dictionary.iter_known_words())
    words = set(words)
    return {w for w in words if WORD.match(w)}, {w for w in words if HYPHEN.match(w)}


def load_hyphen_freq(path):
    """word -> count for a Leipzig corpus: its *-words.txt, or the .tar.gz holding it."""
    if path and not path.endswith(".tar.gz"):
        lines = open(path, encoding="utf-8")
    else:
        import io, tarfile, tempfile
        if not path:
            path = os.path.join(tempfile.gettempdir(), HYPHEN_URL.rsplit("/", 1)[1])
            if not os.path.exists(path):
                log("downloading", HYPHEN_URL); urllib.request.urlretrieve(HYPHEN_URL, path)
        tar = tarfile.open(path)
        member = next(m for m in tar.getmembers() if m.name.endswith("-words.txt"))
        lines = io.TextIOWrapper(tar.extractfile(member), encoding="utf-8")
    freq = {}
    for line in lines:
        p = line.rstrip("\n").split("\t")
        if len(p) == 3 and p[2].isdigit():
            w = p[1].lower()
            freq[w] = freq.get(w, 0) + int(p[2])
    return freq


# ---------- DAWG (Daciuk et al. incremental construction over sorted input) ----------

class Node:
    __slots__ = ("children", "final", "id")
    def __init__(self):
        self.children, self.final, self.id = {}, False, -1


def build_dawg(words):
    root, register, unchecked, prev = Node(), {}, [], ()
    counter = [0]

    def minimize(down_to):
        while len(unchecked) > down_to:
            parent, label, child = unchecked.pop()
            sig = (child.final, tuple((l, c.id) for l, c in sorted(child.children.items())))
            if sig in register:
                parent.children[label] = register[sig]
            else:
                child.id = counter[0]; counter[0] += 1
                register[sig] = child

    for n, w in enumerate(words):
        cp = 0
        while cp < len(w) and cp < len(prev) and w[cp] == prev[cp]:
            cp += 1
        minimize(cp)
        node = unchecked[-1][2] if unchecked else root
        for label in w[cp:]:
            child = Node()
            node.children[label] = child
            unchecked.append((node, label, child))
            node = child
        node.final = True
        prev = w
        if n % 500000 == 0:
            log(f"  dawg: {n}/{len(words)} words, {counter[0]} nodes")
    minimize(0)

    # Serialize: each node with children owns a contiguous run of edges.
    # Edge: bits 0-5 label, 6 last-edge-of-node, 7 target-is-final, 8-31 target's first edge.
    nodes = [root] + [n for n in register.values() if n.children]
    offset, pos = {}, 0
    for n in nodes:
        offset[id(n)] = pos
        pos += len(n.children)
    assert pos < NO_CHILDREN, "too many edges for 24-bit offsets"
    edges = np.zeros(pos, dtype="<u4")
    i = 0
    for n in nodes:
        items = sorted(n.children.items())
        for k, (label, c) in enumerate(items):
            target = offset[id(c)] if c.children else NO_CHILDREN
            edges[i] = label | ((k == len(items) - 1) << 6) | (c.final << 7) | (target << 8)
            i += 1
    return edges


# ---------- character 4-gram, interpolated absolute discounting ----------

def build_charlm(weighted_words, D=0.75):
    C4 = np.zeros((SYMBOLS,) * 4, dtype=np.float64)
    for w, weight in weighted_words:
        s = [BOUNDARY] * 3 + [CODE[c] for c in w] + [BOUNDARY]
        a = np.array(s)
        np.add.at(C4, (a[:-3], a[1:-2], a[2:-1], a[3:]), weight)

    def level(counts, lower):
        # counts: (..., next); lower broadcastable distribution over next
        total = counts.sum(-1, keepdims=True)
        types = (counts > 0).sum(-1, keepdims=True)
        with np.errstate(divide="ignore", invalid="ignore"):
            p = (np.maximum(counts - D, 0) + D * types * lower) / total
        return np.where(total > 0, p, lower)

    C1 = C4.sum((0, 1, 2))
    P1 = (C1 + 1) / (C1.sum() + SYMBOLS)
    P2 = level(C4.sum((0, 1)), P1[None, :])
    P3 = level(C4.sum(0), P2[None, :, :])
    P4 = level(C4, P3[None, :, :, :])
    # Start-of-word padding never predicts a boundary immediately.
    cost = -np.log(np.maximum(P4, 1e-12))
    return np.clip(np.round(cost * 16), 0, 255).astype(np.uint8)


def fnv1a64(s):
    h = 0xcbf29ce484222325
    for b in s.encode("utf-8"):
        h = ((h ^ b) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return h


def main():
    global ALPHABET, CODE, BOUNDARY, SYMBOLS, WORD
    ap = argparse.ArgumentParser()
    ap.add_argument("--lang", choices=LANGS, default="ru")
    ap.add_argument("--freq", help="local FrequencyWords <lang>_full.txt")
    ap.add_argument("--forms", help="ru: pre-dumped OpenCorpora forms, one per line")
    ap.add_argument("--hyphen-freq", help="ru: Leipzig *-words.txt or corpus .tar.gz for hyphenated words")
    args = ap.parse_args()
    cfg = LANGS[args.lang]
    ALPHABET = cfg["alphabet"]
    CODE = {c: i for i, c in enumerate(ALPHABET)}
    BOUNDARY = len(ALPHABET)
    SYMBOLS = BOUNDARY + 1
    WORD = re.compile(cfg["word"])
    lang = args.lang

    log("loading frequencies"); freq = load_freq(args.freq, lang)
    variants = {}
    if lang == "ru":
        log("loading OpenCorpora forms"); forms, hyphenated = load_forms(args.forms)
        vocab = set(forms)
        vocab |= {w.replace("ё", "е") for w in forms if "ё" in w}      # most people type е
        log("loading hyphenated word frequencies"); hfreq = load_hyphen_freq(args.hyphen_freq)
        # Rescale corpus counts to the subtitle list by the median ratio over common words.
        scale = float(np.median([freq[w] / c for w, c in hfreq.items() if c >= 1000 and freq.get(w, 0) >= 1000]))
        # Most OpenCorpora hyphenated forms are rare compounds and names; a variant
        # table of all 45k would cost the keyboard extension several MB of memory.
        hyphenated = {w for w in hyphenated if hfreq.get(w, 0) >= 2 or PARTICLE.search(w)}
        hyphenated |= {w for w, c in hfreq.items() if c >= 3 and HYPHEN.match(w)}
        hyphenated |= {w.replace("ё", "е") for w in hyphenated if "ё" in w}
        # Swiping can't type the hyphen: "почемуто" is how "почему-то" is swiped.
        for w in sorted(hyphenated):
            key = w.replace("-", "")
            if key not in variants:
                variants[key] = [key] if key in vocab else []
            variants[key].insert(len(variants[key]) - (key in vocab), w)
            if hfreq.get(w, 0) >= 2:
                freq[w] = max(2, round(hfreq[w] * scale))
        added = variants.keys() - vocab
        vocab |= added
        log(f"  {len(hyphenated)} hyphenated forms, corpus scale {scale:.1f}")
    else:
        forms = set()
        vocab = set()
        added = set()
        form_freq = {}
        for key, form, ref, scale in EN_CONTRACTIONS:
            vocab.add(key)
            form_freq[form.lower()] = max(2, int(freq.get(ref, 0) * scale))
            # Keep the plain key as an alternative only when it is a real word
            # ("well", "its"), not a misspelling ("dont").
            if key in EN_REAL_WORDS:
                variants[key] = [form, key]
            else:
                variants[key] = [form]
                freq.pop(key, None)
        for junk in EN_JUNK:   # stems are needed above, then dropped
            freq.pop(junk, None)
        freq.update(form_freq)
    extras = {w for w, c in freq.items() if c >= cfg["min_extra"] and len(w) > 1 and WORD.match(w)}
    vocab |= extras
    log(f"vocab: {len(vocab)} forms ({len(forms)} dictionary, {len(extras - forms)} from subtitles)")

    os.makedirs(OUT, exist_ok=True)

    log("building DAWG")
    edges = build_dawg(sorted(tuple(CODE[c] for c in w) for w in vocab))
    with open(os.path.join(OUT, f"{lang}_dawg.bin"), "wb") as f:
        f.write(b"DAWG" + struct.pack("<I", len(edges)) + edges.tobytes())
    log(f"  {len(edges)} edges, {len(edges) * 4 / 1e6:.1f} MB")

    log("writing frequencies")
    total = sum(freq.values())
    keep = vocab | {f.lower() for fs in variants.values() for f in fs}
    rows = sorted((fnv1a64(w), min(255, round(-math.log(c / total) * 8)))
                  for w, c in freq.items() if c >= 2 and w in keep)
    with open(os.path.join(OUT, f"{lang}_freq.bin"), "wb") as f:
        f.write(b"FREQ" + struct.pack("<I", len(rows)))
        f.write(np.array([h for h, _ in rows], dtype="<u8").tobytes())
        f.write(np.array([q for _, q in rows], dtype=np.uint8).tobytes())
    log(f"  {len(rows)} words")

    if variants:
        with open(os.path.join(OUT, f"{lang}_variants.txt"), "w", encoding="utf-8") as f:
            for key, fs in sorted(variants.items()):
                f.write(key + "\t" + "\t".join(fs) + "\n")

    log("training character model")
    # Keys like "почемуто" are not spellings; keep them out of the character model.
    plain = (w for w in vocab if w not in added or w in extras)
    lm = build_charlm((w, 1 + 0.5 * math.log1p(freq.get(w, 0))) for w in plain)
    with open(os.path.join(OUT, f"{lang}_charlm.bin"), "wb") as f:
        f.write(b"CHLM" + struct.pack("<I", SYMBOLS) + lm.tobytes())

    # Top words for tap completions.
    # Keys ("почемуто") are listed by their real spellings instead.
    listed = {w for w in vocab if w not in variants or w in variants[w]}
    listed |= {f for fs in variants.values() for f in fs if HYPHEN.match(f)}
    top = sorted(((w, c) for w, c in freq.items() if w in listed and (WORD.match(w) or HYPHEN.match(w))),
                 key=lambda x: -x[1])[:30000]
    with open(os.path.join(OUT, f"{lang}_words.txt"), "w", encoding="utf-8") as f:
        for w, c in top:
            f.write(f"{w}\t{c}\n")
    log("done")


if __name__ == "__main__":
    main()
