#!/usr/bin/env python3
"""Trains the context model on the token streams from prepare.py.

  python train.py --data data --out ckpt            # CUDA (RTX 5090: bf16 + torch.compile)
  python train.py --data data --out ckpt --steps 300 --batch 64   # smoke test (CPU/MPS)

Writes ckpt/model.pt (weights + config) whenever validation loss improves.
"""
import argparse, json, math, os, time
import numpy as np
import torch
from model import GPT, Config
from common import CONTEXT

ap = argparse.ArgumentParser()
ap.add_argument("--data", default="data")
ap.add_argument("--out", default="ckpt")
ap.add_argument("--steps", type=int, default=60_000)
ap.add_argument("--batch", type=int, default=512)
ap.add_argument("--lr", type=float, default=1.5e-3)
ap.add_argument("--warmup", type=int, default=1000)
ap.add_argument("--eval-every", type=int, default=1000)
ap.add_argument("--d-model", type=int, default=320)
ap.add_argument("--layers", type=int, default=6)
ap.add_argument("--heads", type=int, default=5)
ap.add_argument("--no-compile", action="store_true")
args = ap.parse_args()

device = "cuda" if torch.cuda.is_available() else ("mps" if torch.backends.mps.is_available() else "cpu")
torch.manual_seed(0)
tok = json.load(open(os.path.join(args.data, "tokenizer.json"), encoding="utf-8"))
config = Config(vocab=max(tok["model"]["vocab"].values()) + 1, context=CONTEXT,
                d_model=args.d_model, n_layer=args.layers, n_head=args.heads)

train = np.memmap(os.path.join(args.data, "train.bin"), dtype=np.uint16, mode="r")
val = np.memmap(os.path.join(args.data, "val.bin"), dtype=np.uint16, mode="r")


def batch(data, n):
    ix = np.random.randint(0, len(data) - CONTEXT - 1, n)
    x = np.stack([data[i:i + CONTEXT] for i in ix]).astype(np.int64)
    y = np.stack([data[i + 1:i + 1 + CONTEXT] for i in ix]).astype(np.int64)
    return torch.from_numpy(x).to(device), torch.from_numpy(y).to(device)


model = GPT(config).to(device)
print(f"device {device}, {sum(p.numel() for p in model.parameters()) / 1e6:.1f}M params, "
      f"{len(train) / 1e6:.0f}M train tokens")
opt = torch.optim.AdamW(model.parameters(), lr=args.lr, betas=(0.9, 0.95), weight_decay=0.1, fused=device == "cuda")
step_model = torch.compile(model) if device == "cuda" and not args.no_compile else model
amp = torch.autocast("cuda", dtype=torch.bfloat16) if device == "cuda" else torch.autocast("cpu", enabled=False)


def lr_at(s):
    if s < args.warmup: return args.lr * s / args.warmup
    p = (s - args.warmup) / max(1, args.steps - args.warmup)
    return args.lr * (0.1 + 0.45 * (1 + math.cos(math.pi * p)))


@torch.no_grad()
def evaluate(n=50):
    model.eval()
    losses = []
    for _ in range(n):
        x, y = batch(val, min(args.batch, 256))
        with amp:
            _, loss = model(x, y)
        losses.append(loss.item())
    model.train()
    return sum(losses) / len(losses)


os.makedirs(args.out, exist_ok=True)
best = float("inf")
t0 = time.time()
for step in range(1, args.steps + 1):
    for g in opt.param_groups: g["lr"] = lr_at(step)
    x, y = batch(train, args.batch)
    with amp:
        _, loss = step_model(x, y)
    opt.zero_grad(set_to_none=True)
    loss.backward()
    torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
    opt.step()
    if step % args.eval_every == 0 or step == args.steps:
        v = evaluate()
        tps = step * args.batch * CONTEXT / (time.time() - t0)
        print(f"step {step}  train {loss.item():.3f}  val {v:.3f}  ({tps / 1e6:.2f}M tok/s)", flush=True)
        if v < best:
            best = v
            torch.save({"config": config.to_dict(), "model": model.state_dict(), "val_loss": v, "step": step},
                       os.path.join(args.out, "model.pt"))
print(f"best val loss {best:.3f}; copy {args.out}/model.pt and {args.data}/tokenizer.json to the Mac")
