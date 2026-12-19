# Context model (experimental)

A small transformer (~10M parameters, ~10 MB int8) that re-ranks swipe
candidates by the preceding words. It is off by default: Zvayb app →
«Голосовой ввод и Claude» → «Экспериментально» → «Контекстная модель».

## 1. Train on the GPU machine (e.g. RTX 5090)

```bash
python -m venv venv && . venv/bin/activate
pip install torch --index-url https://download.pytorch.org/whl/cu128   # Blackwell needs CUDA 12.8+
pip install -r requirements-train.txt

python prepare.py --out data          # downloads ~5 GB, normalizes, trains the tokenizer
python train.py --data data --out ckpt
```

`train.py` prints validation loss every 1000 steps and keeps the best
checkpoint in `ckpt/model.pt`. Defaults: d_model 320, 6 layers, 60k steps of
512×48 tokens (~1.5B tokens). Bigger models score better but must still fit the
keyboard's memory: stay at or below ~15M parameters.

Copy `ckpt/model.pt` and `data/tokenizer.json` (and `data/val_sentences.txt`
for evaluation) to the Mac.

## 2. Export on the Mac

```bash
pip install -r requirements-export.txt
python export_coreml.py --ckpt model.pt --tokenizer tokenizer.json   # writes iOS/LM/
```

The script checks that Core ML output matches PyTorch.

## 3. Measure

```bash
swift run -c release swipe-eval --sentences val_sentences.txt --lm iOS/LM --n 2000
```

Reports top-1 accuracy with and without the context model on held-out
sentences; tune `--ctx-weight` / `--prior-weight` and copy the best values into
`ContextRerank.Weights`.

Then rebuild the iOS app: the extension bundles `iOS/LM` automatically.
