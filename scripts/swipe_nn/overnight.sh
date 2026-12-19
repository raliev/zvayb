#!/bin/zsh
# Overnight run on the Mac: train on all Yandex swipes, export, evaluate, report.
cd "$(dirname "$0")"
PY=${PYTHON:-python3}   # override: PYTHON=/path/to/venv/bin/python ./overnight.sh
REPORT="$PWD/overnight_report.txt"
{
echo "started $(date)"
$PY train.py --data nn_data --out nn_ckpt --steps 200000 --batch 256 --eval-every 4000 --warmup 1000 --max-hours 7 2>&1 | grep -vi warn
echo "training finished $(date)"
$PY export_coreml.py --ckpt nn_ckpt/encoder.pt 2>&1 | grep -E "checkpoint|parity|wrote|rror"
cd ../..
swift build -c release --product swipe-eval 2>&1 | grep error:
E=.build/release/swipe-eval
D=scripts/swipe_nn/nn_data
echo "--- held-out real swipes (5000)"
echo -n "classic:      "; $E --log $D/holdout.jsonl | grep -oE "top-1 [0-9.]+%   top-3 [0-9.]+%"
echo -n "neural:       "; $E --log $D/holdout.jsonl --nn iOS/NN | grep -oE "top-1 [0-9.]+%   top-3 [0-9.]+%   [0-9.]+ ms"
echo "--- weight sweep on tuning split (2000)"
for c in "0.5 0.05" "0.7 0.1" "1.0 0.2" "0.3 0.05" "0.7 0"; do
  set -- ${=c}
  echo -n "prior=$1 geo=$2: "; $E --log $D/tune2k.jsonl --nn iOS/NN --nn-prior $1 --nn-geo $2 | grep -oE "top-1 [0-9.]+%   top-3 [0-9.]+%"
done
echo "finished $(date)"
} > "$REPORT" 2>&1
