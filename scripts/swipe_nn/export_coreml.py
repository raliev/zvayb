#!/usr/bin/env python3
"""Exports the trained encoder for the keyboard (run on the Mac):

  python export_coreml.py --ckpt nn_ckpt/encoder.pt     # writes iOS/NN/SwipeEncoder.mlmodelc

Input points[1, 160, 2] (layout units, resampled every 0.2 key widths, padded
with the last point); output logprobs[1, 160, 34] (33 letters + CTC blank).
"""
import argparse, os, shutil, subprocess, tempfile
import numpy as np
import torch
import coremltools as ct
from model import SwipeEncoder, Config
from common import MAX_FRAMES

ap = argparse.ArgumentParser()
ap.add_argument("--ckpt", required=True)
ap.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "..", "..", "iOS", "NN"))
args = ap.parse_args()

ck = torch.load(args.ckpt, map_location="cpu")
model = SwipeEncoder(Config(**ck["config"]))
model.load_state_dict(ck["model"])
model.eval()
print(f"checkpoint: step {ck.get('step')}, val ctc {ck.get('val_ctc', float('nan')):.3f}, "
      f"greedy acc {ck.get('greedy_acc', 0) * 100:.1f}%, {sum(p.numel() for p in model.parameters()) / 1e6:.2f}M params")

example = torch.rand(1, MAX_FRAMES, 2) * torch.tensor([11.0, 4.5])
traced = torch.jit.trace(model, example)
mlmodel = ct.convert(
    traced,
    inputs=[ct.TensorType(name="points", shape=(1, MAX_FRAMES, 2), dtype=np.float32)],
    outputs=[ct.TensorType(name="logprobs", dtype=np.float16)],
    minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.transform.FP16ComputePrecision(
        op_selector=lambda op: op.op_type not in ("layer_norm", "softmax", "log", "reduce_log_sum_exp", "exp")),
    convert_to="mlprogram",
)
mlmodel.short_description = "Zvayb swipe encoder (CTC)"

os.makedirs(args.out, exist_ok=True)
target = os.path.join(args.out, "SwipeEncoder.mlmodelc")
with tempfile.TemporaryDirectory() as tmp:
    pkg = os.path.join(tmp, "SwipeEncoder.mlpackage")
    mlmodel.save(pkg)
    shutil.rmtree(target, ignore_errors=True)
    subprocess.run(["xcrun", "coremlcompiler", "compile", pkg, tmp], check=True, capture_output=True)
    shutil.move(os.path.join(tmp, "SwipeEncoder.mlmodelc"), target)

with torch.no_grad():
    ref = model(example).numpy()
got = ct.models.CompiledMLModel(target).predict({"points": example.numpy()})["logprobs"].astype(np.float32)
diff = np.abs(got - ref)
print(f"parity: mean |diff| {diff.mean():.3f}, max {diff.max():.3f}, argmax agreement {(got.argmax(-1) == ref.argmax(-1)).mean():.3f}")
assert diff.mean() < 0.5, "Core ML output diverges from PyTorch"
size = sum(os.path.getsize(os.path.join(d, x)) for d, _, fs in os.walk(target) for x in fs)
print(f"wrote {os.path.normpath(target)} ({size / 1e6:.1f} MB)")
