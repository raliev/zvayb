# Zvayb

A swipe keyboard for iPhone for Russian and English, built as a personal
project. It decodes gestures on the device with a classic geometric decoder,
an optional neural encoder, and an optional context language model. It also
has a voice button: you dictate a thought, and Claude sends back a short
message (or a translation) in the keyboard's language, optionally using your
latest screenshot as context.

The decoding core is plain Swift (Foundation only) and runs unchanged in a
macOS demo app, a command-line evaluation tool, and the iOS keyboard extension.

## Features

- **Swipe and tap typing** in Russian (ЙЦУКЕН) and English (QWERTY), with
  numbers and symbols pages. All layouts share one geometry, so switching
  pages or languages doesn't change the keyboard height.
- **Any word form.** The Russian dictionary holds 3.2M word forms from
  OpenCorpora in a 2 MB DAWG. Words missing from the dictionary can still
  be swiped: a character model spells the most Russian-looking (or
  English-looking) word along the path.
- **Hyphens and apostrophes without lifting the finger.** Swipe `почемуто`
  and get `почему-то` (also `всё-таки`, `кто-нибудь`, `по-моему`, …); swipe
  `dont` and get `don't`. After a hyphen typed by hand, the next swiped word
  attaches without a space.
- **Multi-touch input.** Fast overlapping taps (rollover), shift held together
  with a letter, a space-bar trackpad for moving the cursor, backspace repeat,
  and long-press alternates (`-` → `—`, `"` → `«`/`»` depending on context,
  `е` → `ё`, `ь` → `ъ`; a quick second tap on `ь` gives `ъ`).
- **ё and ъ through е and ь.** A swipe can't tell them apart, so the proper
  spelling is offered once: `ёлка`, `ещё`, `подъезд`. When the plain spelling
  is a word of its own (`все` / `всё`), both are offered.
- **Learning from corrections, retries and fixes.** If you delete a swiped
  word and type the right one, or pick a lower suggestion, the keyboard
  remembers how you swipe that word. Optionally it also learns from swipes
  retried until the word came out right and from endings fixed in place, and
  forgets swipes for which you keep choosing another word.
- **Retries are decoded together.** Delete a swiped word and swipe again:
  the new swipe is decoded together with the deleted one, and the deleted
  word is no longer offered first.
- **Swipe speed as a "literal ↔ dictionary" knob.** A slow, careful swipe is
  read letter by letter, so surnames and words missing from the dictionary
  come through; a fast one leans on the dictionary harder.
- **Handwriting calibration.** A 3–5 minute game in the app measures how you
  swipe (aim offset per row, spread, how much you cut turns, start and end,
  speed) and tunes the decoder to it after a replay check on your own swipes.
- **Phrase mode (experimental).** Several words in one swipe, without lifting
  the finger, scored with a word bigram model.
- **Experimental models** that you switch on in the app: a neural swipe
  encoder (CTC) and a context model that re-ranks candidates by the preceding
  words. Each one switches itself off if it is slow or memory gets tight.
- **Voice → Claude.** On-device speech recognition, then a rewrite or
  translation through the Claude API; the result is inserted at the cursor.
- **The UI follows the phone's language** (English or Russian).

## How it works

### Coordinates

Every layout is described in *layout units*: one Russian letter key is
1.0 wide and rows are 1.5 apart, which matches iPhone portrait proportions.
Layouts are 11 units wide. Touch points are converted to these units, so a
distance means the same thing on a 390 pt phone and in a Mac window. The
decoders, the models and the training data all use this space.

### Classic decoder (`BeamDecoder`)

1. The trajectory is resampled every 0.25 key widths. Spacing by distance,
   not time, makes the result independent of finger speed.
2. For each key, *passes* are found: local minima of the distance from the
   trajectory to the key centre within a radius.
3. A beam search builds words letter by letter. Each letter is matched to a
   pass further along the trajectory. The cost is how far the pass is from
   the key, plus how far the trajectory between two matched passes strays
   from a straight line (an unexplained corner usually means a missed letter).
4. Prefixes are also scored by a character 4-gram model and kept in a beam,
   split into dictionary prefixes (walking the DAWG) and free spellings.
5. A dictionary word ends with its corpus frequency as a prior. A free
   spelling ends with the character model plus an out-of-vocabulary penalty,
   which is how words outside the dictionary can be swiped.

`HybridDecoder` adds whole-word template matching (`GeometricDecoder`) as a
rescue for swipes where the letter-by-letter search goes wrong.
`BeamDecoder.geometry(points, word:)` gives the exact alignment cost of any
word on the beam's scale, so candidates from different sources can be
compared fairly.

### Neural decoder (`NeuralDecoder`, experimental, Russian)

A ~2.3M-parameter encoder (dilated 1-D convolutions plus a small
bidirectional transformer, Core ML, 4.6 MB) reads the resampled trajectory and
outputs per-frame letter probabilities, trained with CTC. On the phone:

- a CTC prefix beam search constrained to the dictionary DAWG proposes words;
- the classic decoder's candidates are added;
- every candidate is scored as `CTC log-probability + λ·word frequency − μ·geometry`.

It was trained on the Yandex Cup 2023 NeuroSwipe dataset (~6M swipes). See
[`scripts/swipe_nn`](scripts/swipe_nn/README.md).

### Context model (experimental)

A ~10M-parameter GPT over a byte-pair vocabulary of word pieces (8k tokens,
Russian and English, Core ML int8, 10 MB). It scores up to 16 candidates in
one call as `ln P(word | preceding text)`. Word pieces matter for Russian:
they let the model judge endings and rare forms. The decoder reports the
geometric and language parts of each score separately, and `ContextRerank`
combines them. See [`scripts/lm`](scripts/lm/README.md).

### Personal memory (`PersonalSwipes`)

When the user corrects a word, the keyboard stores that swipe (resampled to
32 points). A later swipe within 0.9 key widths (mean point distance) of a
remembered one boosts that word. In the author's own swipe log, two swipes of
the same word differ by 0.42 on average, and different words by more than 1.2
in 99% of pairs. Swipes the decoder got right add no entries, so its own
mistakes are never reinforced.

With "Learn from retries and fixes" (on by default) the memory also learns
from swipes deleted and retried until the word came out right (only those
shaped like the kept word: a different shape is a change of mind) and from a
kept word whose ending was fixed in place. Every entry has a weight: +0.5 when
its word is kept (up to 2), halved when another word is chosen for the same
swipe, forgotten below 0.2. A new swipe within 0.35 of a remembered one of the
same word merges into it.

### Retries (`RetryFusion`)

Other keyboards decode a retried swipe from scratch and often return the same
wrong word. Here `InputEngine` notices that backspace removed a swiped word
and keeps the deleted attempts (up to 3, for 30 s, until anything else is
typed). The next swipe, if shaped like them, is scored as
`own cost + Σ 0.5·min(geometry on attempt − best on attempt, 8)`, using
`BeamDecoder.geometry` on each earlier trajectory, which amounts to adding up
two noisy observations of one word. Words the earlier attempts proposed are
added to the pool, and the deleted words go to the end of the list.
On synthetic swipes the decoder gets wrong (`swipe-eval --retry`), the second
attempt decoded alone is right 40–57% of the time and repeats the same wrong
word 35–49% of the time. Decoded together with the first, it is right 89–92%
of the time; dropping the deleted word alone gives 79–86%. In 0.5% of cases
the joint decode loses a word the second attempt alone got right.

### Swipe speed (`SwipeTempo`)

Resampling by distance throws time away, so speed is measured separately:
key widths per second while the finger moves, compared with the user's own
typical speed (a running geometric mean). Below 0.8× typical the language side
weakens gradually, down to ×0.6 for the frequency and character models and
×0.25 for the out-of-dictionary penalty at 0.5×. Above 1.3× it strengthens, up
to ×1.2 and ×1.5 at 1.9×. On synthetic data (`swipe-eval --tempo`), surnames
go from 62% to 70% top-1 when swiped slowly, and sloppy swipes from 63% to 65%
when swiped fast.

### Handwriting calibration (`TraceAnalyzer`, `ProfileEstimator`, `HandwritingProfile`)

The decoder's finger model used to be the same for everyone. The calibration
game in the app (spec: [`cal.md`](cal.md), decisions:
[`ASSUMPTIONS.md`](ASSUMPTIONS.md)) measures it per person:

- **The game.** Two rounds of the same 28 Russian (24 English) words, chosen
  to cover turn angles, segment directions and lengths, and every key. Round 1
  shows only the score, so it measures the natural handwriting; round 2 draws
  a review over the keys: the ideal path, the real one coloured by deviation,
  the round-1 attempt as a ghost, and arrows to the three costliest problems.
  The keyboard at the bottom is the extension's own `KeyboardView` and
  `KeyboardModel` (same size and place), so the aim offset is measured on the
  geometry you actually type on.
- **Scoring.** `100·exp(−d²/0.5)` for the mean letter distance `d`, +20 if
  the keyboard got the word, up to ×1.5 for speed (only when accurate),
  −15 per missed letter, −5…−10 for a cut turn, −10 for a missed start or end,
  −5 for an extra turn or a loop. Swipes under 150 ms or far from the word
  are not counted; the game asks for the word again.
- **Measurement.** Letters are aligned to the resampled trajectory
  monotonically (dynamic programming), and each residual is split along the
  turn's bisector (cut / overshoot) and across it.
- **Estimation.** Huber means and 1.4826×MAD spreads, shrunk toward the
  defaults with the weight of 10 observations. The progress bar fills per
  group with `min(n / goalN, goalSE / SE)`; even and odd attempts must agree
  within two SE.
- **Application.** "Check and apply" re-decodes the last 30 attempts with and
  without the profile and saves `profile_{ru,en}.json` to the App Group only
  if recognition doesn't drop by more than 5 points. The keyboard then shifts
  swipe points by the per-row aim offset before decoding, scales the pass
  tolerances by the personal spread (0.7–1.5), re-scores candidates with turn
  centres moved inward by the expected cut (weight 0.3), and seeds the typical
  speed.

On the author's 225 attempts the keyboard in the game recognised 91.5% of the
words. `swipe-type` on the same words with the personal profile gives 97.3%
(careful 99.1%, normal 78.1%, sloppy 52.2%): closer than any stock profile,
but not yet within the 3-point target.

### Input handling

`KeyboardModel` tracks every finger separately. On iOS a UIKit view feeds it
real multi-touch events, which SwiftUI's `DragGesture` cannot provide. A new
touch commits the previous finger's pending tap. A touch becomes a swipe only
after moving 0.75 key widths from where it landed, so finger jitter during
fast typing stays a tap. `InputEngine` is the platform-independent text logic:
automatic spaces, capitalization, suggestions, backspace deleting a whole
swiped word, and outcome reporting for the swipe log.

### Voice input

iOS doesn't let keyboard extensions use the microphone, so the work is split:

1. The keyboard writes a request (target language, text before the cursor,
   screenshot yes/no) to the App Group container. If the app isn't already
   holding the microphone, the keyboard opens it with `swipekeyboard://voice`.
2. The app records in the background (audio background mode) and transcribes
   on the device with the Speech framework, while the user goes back to their
   chat.
3. When the user taps "Done", the app sends the transcript (plus context and
   the latest screenshot, if requested) to the Claude Messages API. The
   result goes back through the App Group, and the keyboard inserts it.
4. For a few minutes afterwards the microphone stays armed, so the next
   dictation starts straight from the keyboard. A button releases it early.

Commands and status are small JSON files, signalled with Darwin
notifications. The API key is stored in the app's keychain and never reaches
the keyboard.

## Results

Top-1 means the intended word is the first suggestion.

| Test set | Decoder | Top-1 | Top-3 |
|---|---|---|---|
| Synthetic swipes, frequent Russian words | classic | 96–97% | 99.6% |
| Synthetic swipes, rare Russian forms | classic | 92% | 98.6% |
| Synthetic swipes, English | classic | 96.4% | 99.6% |
| Real swipes, Yandex Cup 2023 (5,000 held out) | classic | 77.8% | 85.6% |
| Real swipes, Yandex Cup 2023 (5,000 held out) | classic + neural | **87.5%** | **93.6%** |
| Synthetic swipes in sentence context (held-out news) | classic → + context model | 92.5% → 95.0% | — |

Synthetic swipes are noisy splines through key centres and are far easier
than real ones. The real-swipe numbers are the honest benchmark. Real
swipes were mapped from Yandex's keyboard geometry to Zvayb's with a per-row
fit (error under 0.004 key widths at key centres).

## Repository layout

```
Sources/
  SwipeCore/         layouts, dictionary (DAWG), decoders, CTC search, input engine, personal memory
  SwipeKeyboardUI/   SwiftUI keyboard + multi-touch surface (shared by macOS and iOS)
  SwipeLM/           Core ML wrappers: context model, swipe encoder, BPE tokenizer
  VoiceBridge/       keyboard ↔ app channel (App Group files + Darwin notifications)
  SwipeDemoMac/      macOS demo app with a candidate/debug panel
  swipe-eval/        evaluation tool (synthetic, real logs, sentence context)
  swipe-type/        types a whole text with synthetic swipes; report for scripts/swipe_type/viewer.html
  swipe-calibrate/   builds a handwriting profile from game attempts (and the swipe journal) on the Mac
iOS/
  App/               container app: settings, calibration game, voice session, Claude client
  Keyboard/          keyboard extension entry point
  LM/, NN/           trained Core ML models bundled into the keyboard (context model, swipe encoder)
  project.yml        XcodeGen spec
scripts/
  build_model.py     dictionaries, frequencies, character models (ru, en)
  lm/                context model: corpus, training, Core ML export
  swipe_nn/          neural encoder: Yandex data prep, training, export, overnight run
  swipe_type/        viewer and run comparison for swipe-type, sample texts
  swipe_log_table.py swipe journal -> table, with what each word finally became
Tests/               unit tests (decoders, CTC, engine, multi-touch scenarios)
```

## Building

Requirements: macOS with Xcode 26 or later (the iPhone must run iOS 16+),
[XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
swift test                                   # unit tests
swift run -c release SwipeDemoMac            # macOS demo: swipe with the mouse or trackpad
swift run -c release swipe-eval              # synthetic accuracy
```

iOS:

```bash
cd iOS && xcodegen generate
open SwipeKeyboard.xcodeproj                 # set your team in project.yml or in Xcode, then Run
```

Build the Release configuration for the device: the decoders are numeric
Swift code and are much slower without optimization. On the iPhone, add the keyboard in Settings → General →
Keyboard → Keyboards, and turn on **Allow Full Access** for voice input and
shared settings. Then enter a Claude API key in the app (Voice input and
Claude).

## Models and data

| Resource | Built by | Source data |
|---|---|---|
| `{ru,en}_dawg.bin`, `_freq.bin`, `_charlm.bin`, `_words.txt`, `_variants.txt` | `scripts/build_model.py` | OpenCorpora (via `pymorphy3-dicts-ru`), FrequencyWords / OpenSubtitles 2018, Leipzig Wortschatz web corpus (hyphenated words) |
| `iOS/LM/ContextLM.mlmodelc` | `scripts/lm` | OpenSubtitles 2018 (OPUS), Leipzig Wortschatz news and Wikipedia |
| `iOS/NN/SwipeEncoder.mlmodelc` | `scripts/swipe_nn` | Yandex Cup 2023 NeuroSwipe |

The dictionaries and both trained Core ML models ship in the repository, so a
plain checkout builds with every feature. The context model was trained on an
RTX 5090 (10M parameters, 59k steps); the swipe encoder overnight on an M3 Max
(115k steps, ~6M swipes). To retrain, use the scripts; the swipe encoder also
trains overnight on an Apple Silicon Mac (`scripts/swipe_nn/overnight.sh`).

Evaluate with real data:

```bash
swipe-eval --log swipes.jsonl                    # labelled swipes (also the in-app swipe log export)
swipe-eval --log swipes.jsonl --nn iOS/NN        # with the neural decoder
swipe-eval --sentences text.txt --lm iOS/LM      # words in sentence context, with the context model
swipe-eval --log swipes.jsonl --debug            # per-candidate score breakdown
swipe-eval --replay swipes.jsonl --nn iOS/NN --lm iOS/LM > replay.tsv   # re-decode a journal
scripts/swipe_log_table.py swipes.jsonl -o swipes.csv --replay replay.tsv
```

Type a text with synthetic swipes, the way the keyboard would decode it
(neural decoder for Russian, context model, default tuning), each word with
the earlier ones as context:

```bash
swift run -c release swipe-type scripts/swipe_type/texts/*.txt --out swipe-runs/before
# ...change something...
swift run -c release swipe-type scripts/swipe_type/texts/*.txt --out swipe-runs/after
scripts/swipe_type/compare.py swipe-runs/before swipe-runs/after -o compare.md
open swipe-runs/after/report.html
```

Every word is swiped `--samples` times (default 5) with the noise of
`--profile careful|normal|sloppy`, or with a personal handwriting model from
the calibration game (`--profile profile_ru.json`: per-row aim, spread,
angle-dependent cut, skips, start/end, speed). Each swipe depends only on the seed, the
word and its occurrence, so runs on the same texts are identical apart from
the date and differ only where the decoder does. Results per swipe: *ok* (first
suggestion), *pick* (among the suggestions), *form* (first suggestion has the
right stem, ending fixed by hand), *miss*. A run writes `run.json`,
`report.html` (the viewer with the run embedded: colored text; click a word for
its candidates and the swipe on the keyboard; "Сравнить с…" marks words that
got better or worse against another run.json), `words.tsv` and `summary.md`.

Build a handwriting profile from the game's attempts pulled from the phone
(`calibration_attempts.jsonl` in the App Group), optionally adding the swipe
journal at half weight:

```bash
swift run -c release swipe-calibrate --attempts calibration_attempts.jsonl --check            # progress table
swift run -c release swipe-calibrate --attempts calibration_attempts.jsonl --journal swipes.jsonl --out profile_ru.json
```

## Privacy

Typing never leaves the phone. Without Full Access the keyboard has no
network access and no shared storage. Voice requests go from the app to the
Claude API, with the transcript, up to 600 characters before the cursor, and
the screenshot if you asked for one. The optional swipe log, the calibration
attempts and the handwriting profile stay on the device until you export them.

## Licenses

The code is released under the [MIT License](LICENSE). The dictionary data in
`Sources/SwipeCore/Resources` derive from OpenCorpora (CC BY-SA),
FrequencyWords (content CC BY-SA 4.0) and Leipzig Wortschatz word counts
(CC BY) and are distributed under those terms.
The model weights in `iOS/LM` and `iOS/NN` were trained on third-party data
(OpenSubtitles via OPUS, Leipzig Wortschatz corpora, Yandex Cup 2023
NeuroSwipe), which keep their own terms; see [NOTICE](NOTICE).
