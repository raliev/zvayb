# Neural swipe decoder (experimental, Russian)

A ~2M-parameter encoder (dilated convolutions + small transformer) turns a
trajectory into per-frame letter probabilities (CTC). On the phone a
dictionary-constrained search over those probabilities adds candidates the
classic decoder misses, and every candidate is scored by
CTC probability + word frequency + a little geometry (`NeuralDecoder`).
Off by default: Swibe app → «Голосовой ввод и Claude» → «Экспериментально» →
«Нейросетевой декодер (RU)».

Data: Yandex Cup 2023 NeuroSwipe (~6M training swipes, 10k real validation
swipes): https://disk.yandex.ru/d/IYiSpLob-zAxqg (`data.zip`, 1.7 GB).

## 1. Train on the GPU machine (e.g. RTX 5090)

```bash
python -m venv venv && . venv/bin/activate
pip install torch --index-url https://download.pytorch.org/whl/cu128   # Blackwell needs CUDA 12.8+
pip install -r requirements-train.txt

python prepare_yandex.py --zip data.zip --out nn_data     # all training swipes, a few minutes
python train.py --data nn_data --out nn_ckpt
```

`train.py` reports CTC loss and dictionary-free word accuracy on the real
validation swipes every 2000 steps and keeps the best `nn_ckpt/encoder.pt`.
Defaults: 150k steps × 512 swipes (~13 passes over the data). Copy
`nn_ckpt/encoder.pt` to the Mac.

## 2. Export and measure on the Mac

```bash
python export_coreml.py --ckpt encoder.pt        # writes iOS/NN/SwipeEncoder.mlmodelc
swift run -c release swipe-eval --log valid_ours.jsonl --nn iOS/NN   # real Yandex swipes in our layout
```

Tune `--nn-prior` / `--nn-geo` and copy the best values into
`NeuralDecoder.Params`, then rebuild the iOS app.

Smoke run for reference (Mac, 300k swipes, 6000 steps × 128, ~20 min):
dictionary-free 65.8%; with the dictionary on 5000 held-out real swipes,
top-1 77.8% → 83.7%, top-3 85.6% → 90.4%.
