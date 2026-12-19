"""Shared definitions for the context language model. Text normalization must
match ContextLM.swift exactly: the keyboard feeds the model the same way."""
import re

CONTEXT = 48        # tokens per row the phone model sees (fixed shape for the Neural Engine)
SCORE_POSITIONS = 8 # log-probs returned for the last positions: candidates up to 7 tokens + word end
BATCH = 16          # candidates scored per call
BOS = "<s>"
UNK = "<unk>"

_drop = re.compile(r"[^а-яa-z0-9 .,!?'\-]+")
_space = re.compile(r"\s+")


def normalize(text: str) -> str:
    """lowercase, ё->е, keep letters/digits/basic punctuation, collapse spaces."""
    t = text.lower().replace("ё", "е")
    t = _drop.sub(" ", t)
    return _space.sub(" ", t).strip()
