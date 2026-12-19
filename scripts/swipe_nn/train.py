#!/usr/bin/env python3
"""Trains the swipe encoder with CTC on shards from prepare_yandex.py.

  python train.py --data nn_data --out nn_ckpt                    # CUDA
  python train.py --data nn_data --out nn_ckpt --steps 2000 --batch 128   # smoke test

Reports CTC loss and greedy (dictionary-free) word accuracy on the real-user
validation swipes; keeps the best checkpoint in nn_ckpt/encoder.pt.
"""
import argparse, glob, math, os, time
import numpy as np
import torch
import torch.nn.functional as F
from model import SwipeEncoder, Config
from common import BLANK, ALPHABET

ap = argparse.ArgumentParser()
ap.add_argument("--data", default="nn_data")
ap.add_argument("--out", default="nn_ckpt")
ap.add_argument("--steps", type=int, default=150_000)
ap.add_argument("--batch", type=int, default=512)
ap.add_argument("--lr", type=float, default=2e-3)
ap.add_argument("--warmup", type=int, default=2000)
ap.add_argument("--eval-every", type=int, default=2000)
ap.add_argument("--channels", type=int, default=192)
ap.add_argument("--no-compile", action="store_true")
ap.add_argument("--max-hours", type=float, default=0, help="stop after this long; the LR schedule follows elapsed time")
args = ap.parse_args()

device = "cuda" if torch.cuda.is_available() else ("mps" if torch.backends.mps.is_available() else "cpu")
torch.manual_seed(0)


def load(paths):
    parts = [np.load(p) for p in paths]
    return {k: np.concatenate([p[k] for p in parts]) for k in ("points", "frames", "labels", "label_len")}


train = load(sorted(glob.glob(os.path.join(args.data, "train_*.npz"))))
val = load([os.path.join(args.data, "valid.npz")])
N = len(train["frames"])
print(f"device {device}; {N} train swipes, {len(val['frames'])} real validation swipes")

model = SwipeEncoder(Config(channels=args.channels)).to(device)
print(f"{sum(p.numel() for p in model.parameters()) / 1e6:.2f}M params")
opt = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=0.01)
fwd = torch.compile(model) if device == "cuda" and not args.no_compile else model


def batch(d, idx, augment):
    p = torch.from_numpy(d["points"][idx].astype(np.float32)).to(device)
    if augment:   # small affine jitter: different hand sizes and offsets
        B = p.size(0)
        s = 1 + 0.06 * (torch.rand(B, 1, 2, device=device) - 0.5)
        o = 0.15 * (torch.rand(B, 1, 2, device=device) - 0.5)
        c = p.mean(1, keepdim=True)
        p = (p - c) * s + c + o
    fr = torch.from_numpy(d["frames"][idx].astype(np.int64))
    ll = torch.from_numpy(d["label_len"][idx].astype(np.int64))
    lab = d["labels"][idx]
    tg = torch.from_numpy(np.concatenate([lab[i, :ll[i]] for i in range(len(idx))]).astype(np.int64))
    return p, fr, tg, ll


def ctc(logp, fr, tg, ll):
    return F.ctc_loss(logp.transpose(0, 1).float().cpu() if device == "mps" else logp.transpose(0, 1),
                      tg, fr, ll, blank=BLANK, zero_infinity=True)


def progress(s):
    p = (s - args.warmup) / max(1, args.steps - args.warmup)
    if args.max_hours:
        p = max(p, (time.time() - t0) / (args.max_hours * 3600))
    return min(1.0, p)


def lr_at(s):
    if s < args.warmup: return args.lr * s / args.warmup
    return args.lr * (0.05 + 0.475 * (1 + math.cos(math.pi * progress(s))))


@torch.no_grad()
def evaluate():
    model.eval()
    losses, hits, n = [], 0, len(val["frames"])
    for i in range(0, n, 512):
        idx = np.arange(i, min(n, i + 512))
        p, fr, tg, ll = batch(val, idx, False)
        logp = model(p)
        losses.append(ctc(logp, fr, tg, ll).item())
        best = logp.argmax(-1).cpu().numpy()
        for j, k in enumerate(idx):
            seq, prev = [], -1
            for t in best[j, :val["frames"][k]]:
                if t != prev and t != BLANK: seq.append(int(t))
                prev = t
            ref = list(val["labels"][k, :val["label_len"][k]])
            hits += seq == ref
    model.train()
    return sum(losses) / len(losses), hits / n


os.makedirs(args.out, exist_ok=True)
best = float("inf")
t0 = time.time()
for step in range(1, args.steps + 1):
    for g in opt.param_groups: g["lr"] = lr_at(step)
    idx = np.random.randint(0, N, args.batch)
    p, fr, tg, ll = batch(train, idx, True)
    with torch.autocast("cuda", dtype=torch.bfloat16, enabled=device == "cuda"):
        logp = fwd(p)
    loss = ctc(logp.float(), fr.to(logp.device) if device == "cuda" else fr, tg.to(logp.device) if device == "cuda" else tg,
               ll.to(logp.device) if device == "cuda" else ll)
    opt.zero_grad(set_to_none=True)
    loss.backward()
    torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
    opt.step()
    done = step == args.steps or (args.max_hours and progress(step) >= 1.0)
    if step % args.eval_every == 0 or done:
        v, acc = evaluate()
        print(f"step {step}  train {loss.item():.3f}  val ctc {v:.3f}  greedy word acc {acc * 100:.1f}%  "
              f"({step * args.batch / (time.time() - t0):.0f} swipes/s)", flush=True)
        if v < best:
            best = v
            torch.save({"config": model.config.to_dict(), "model": model.state_dict(), "val_ctc": v,
                        "greedy_acc": acc, "step": step}, os.path.join(args.out, "encoder.pt"))
    if done:
        break
print(f"best val ctc {best:.3f}; copy {args.out}/encoder.pt to the Mac")
