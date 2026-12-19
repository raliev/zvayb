#!/usr/bin/env python3
"""Converts a trained checkpoint to the files the keyboard loads (run on the Mac):

  iOS/LM/ContextLM.mlmodelc   compiled Core ML model, int8 weights
  iOS/LM/lm_vocab.txt         token per line, in id order
  iOS/LM/lm_merges.txt        BPE merges by rank ("a b")

  python export_coreml.py --ckpt ckpt/model.pt --tokenizer data/tokenizer.json

The model takes ids[16, 48] (one candidate per row, context + candidate,
right-aligned) and returns log-probs for the last 8 positions [16, 8, vocab].
"""
import argparse, json, os, shutil, subprocess, tempfile
import numpy as np
import torch
import coremltools as ct
from model import GPT, Config
from common import CONTEXT, SCORE_POSITIONS, BATCH

ap = argparse.ArgumentParser()
ap.add_argument("--ckpt", required=True)
ap.add_argument("--tokenizer", required=True)
ap.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "..", "..", "iOS", "LM"))
ap.add_argument("--no-quantize", action="store_true")
args = ap.parse_args()

ck = torch.load(args.ckpt, map_location="cpu")
config = Config(**ck["config"])
gpt = GPT(config)
gpt.load_state_dict(ck["model"])
gpt.eval()
print(f"checkpoint: step {ck.get('step')}, val loss {ck.get('val_loss', float('nan')):.3f}, "
      f"{sum(p.numel() for p in gpt.parameters()) / 1e6:.1f}M params")


class Scorer(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, ids):
        logits = self.m(ids)[:, -SCORE_POSITIONS:, :]
        return torch.log_softmax(logits.float(), dim=-1)


example = torch.zeros((BATCH, CONTEXT), dtype=torch.int32)
scorer = Scorer(gpt).eval()   # eval mode: explicit masked attention, which converts cleanly
traced = torch.jit.trace(scorer, example.long())
mlmodel = ct.convert(
    traced,
    inputs=[ct.TensorType(name="ids", shape=(BATCH, CONTEXT), dtype=np.int32)],
    outputs=[ct.TensorType(name="logprobs", dtype=np.float16)],
    minimum_deployment_target=ct.target.iOS17,
    # fp16 everywhere except normalization and log-softmax: in fp16 small
    # probabilities underflow to 0 and log(0) wrecks the scores.
    compute_precision=ct.transform.FP16ComputePrecision(
        op_selector=lambda op: op.op_type not in ("layer_norm", "softmax", "log", "reduce_log_sum_exp")),
    convert_to="mlprogram",
)
if not args.no_quantize:
    cfg = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpLinearQuantizerConfig(mode="linear_symmetric"))
    mlmodel = ct.optimize.coreml.linear_quantize_weights(mlmodel, config=cfg)
mlmodel.short_description = "Swibe context model for swipe candidates"

os.makedirs(args.out, exist_ok=True)
with tempfile.TemporaryDirectory() as tmp:
    pkg = os.path.join(tmp, "ContextLM.mlpackage")
    mlmodel.save(pkg)
    target = os.path.join(args.out, "ContextLM.mlmodelc")
    shutil.rmtree(target, ignore_errors=True)
    subprocess.run(["xcrun", "coremlcompiler", "compile", pkg, tmp], check=True, capture_output=True)
    shutil.move(os.path.join(tmp, "ContextLM.mlmodelc"), target)

tok = json.load(open(args.tokenizer, encoding="utf-8"))
vocab = tok["model"]["vocab"]
by_id = [None] * (max(vocab.values()) + 1)
for t, i in vocab.items():
    by_id[i] = t
with open(os.path.join(args.out, "lm_vocab.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(t or "<unused>" for t in by_id) + "\n")
with open(os.path.join(args.out, "lm_merges.txt"), "w", encoding="utf-8") as f:
    for m in tok["model"]["merges"]:
        f.write((m if isinstance(m, str) else " ".join(m)) + "\n")

# Parity check against PyTorch (int8 weights add small noise).
ids = np.random.RandomState(0).randint(2, config.vocab, (BATCH, CONTEXT)).astype(np.int32)
with torch.no_grad():
    ref = scorer(torch.from_numpy(ids).long()).numpy()
got = ct.models.CompiledMLModel(target).predict({"ids": ids})["logprobs"].astype(np.float32)
diff = np.abs(got - ref)
print(f"parity: mean |diff| {diff.mean():.3f}, max {diff.max():.3f}, "
      f"top-1 agreement {(got.argmax(-1) == ref.argmax(-1)).mean():.3f}")
assert diff.mean() < 0.5, "Core ML output diverges from PyTorch"

size = sum(os.path.getsize(os.path.join(d, x)) for d, _, fs in os.walk(target) for x in fs)
print(f"wrote {os.path.normpath(args.out)} (model {size / 1e6:.1f} MB)")
