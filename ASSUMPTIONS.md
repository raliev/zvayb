# Assumptions

Decisions made where cal.md is silent, contradictory, or where the codebase
constrains the choice. Each entry says what was assumed and why, so a reader
on a Mac can check it against the spec.

## Platform

- **Nothing was compiled or run.** The work happened on Linux without a Swift
  toolchain; SwipeCore, the tests, `swipe-calibrate` and the iOS app code are
  written blind, with every API signature checked against the sources. Run
  `swift test` and an Xcode build before trusting any of it.
- The iOS app cannot embed the keyboard extension's `KeyboardView`, so the
  game draws its own `SwipeSurface` from the same `KeyboardLayout` geometry
  (cal.md wants «тот же KeyboardView … того же размера»). Both layouts are
  11 units wide, attempts record `keyboardWidth`, and the estimator and the
  keyboard ignore profiles measured at another width — but a real-device check
  that the surface's touch scale matches the keyboard is still owed.
- Portrait only; `orientation` is recorded on attempts, landscape «позже»
  (cal.md, «Архитектура и данные»).

## Words and sessions

- **Session shape: each word once per round, two rounds.** cal.md line 61
  says «в раунде каждое слово набирается дважды», but the progress table
  counts one RU round as 28 swipes («Даёт один раунд RU: 28» speed samples,
  «около 70 на ряд» aim letters) and line 69 says round 2 «даёт вторую
  попытку каждого слова». Twice per round would be 56 swipes per round and
  contradict both; the table and line 69 win. `CalibrationSession.make`
  shuffles the full set once per round.
- Word rotation across sessions («часть слов заменяется на новые», line 61)
  is not implemented: both sets are fixed.
- The «Слабые места» mode (line 72) and the arcade streak bonus (5 attempts
  ≥ 80 → ×1.2, line 86) are not implemented in the game. Neither affects the
  measured data; the streak bonus only changes displayed scores.
- Session seeds come from the wall clock (`UInt64(Date().timeIntervalSince1970)`),
  so sessions differ but are reproducible within one (the seed is stored in
  the attempt log).

## Measurement and estimation

- **Attempt filter.** cal.md (line 139) drops attempts whose alignment cost
  is 3× the human median and whose word is absent from the decoder's 16
  candidates. The code approximates the first with a geometric bound
  (`meanDistance > 2.5` key widths, `TraceAnalyzer.maxMeanDistance`) and does
  not apply the candidate condition at all — the game's own validity already
  reflects what the decoder understood, and the journal has no reliable
  candidate set for old entries.
- **Typical speed is a Huber mean**, not the median of line 141 (robust to
  outliers, same spirit). `turnSpeedRatio` uses the median as specified.
- **Monotone cut smoothing** is enforced bucket-by-bucket (each bucket at
  least the previous one), not a full monotonic regression; with four buckets
  the difference is small.
- **MAD is unweighted** (weights only multiply the Huber weights). Journal
  swipes are half-weight anyway, and the bias this introduces is second-order.
- **Shrinkage priors** (n₀ = 10, line 142): 0 for aim, cuts, start and end
  (a fresh person has no systematic offset), 5% for the skip rate and 10%
  for the loop rate (the table's «p ≈ 5%»).
- **Journal weight 0.5** as specified (line 145). The age-based rule
  («данные старше 30 дней — с половинным весом», line 133) and the slowly
  decaying bar are **not implemented**; only game/journal weighting is.
- **«Двойные буквы» group is measured, but not estimated.** It has no
  progress goal (an empty goal kept the «Края» segment from ever filling),
  and loop detection
  covers the loop half (`loopRate`, self-intersections outside doubled
  letters), but the estimator records no `"double"` stat yet: cal.md's
  «длина и время траектории около такой буквы» needs per-letter local path
  geometry that `TraceAnalyzer` does not expose. `repeatExtra` stays
  reserved (default 0, never applied); the decoder's `repeatCost` keeps its
  default. Add the goal back together with the estimate.
- **Progress and «done».** A group's bar is min(n / goalN, goalSE / SE):
  both the count and the precision must be reached. «Done» does not require
  σ under the assumed σ: a wider spread is the person's handwriting and only
  means more observations for the same SE. The speed SE goal is 5% of the
  person's own typical speed, not of the 9 kw/s default.
- **Cut bucket 0–45°** takes turns from 15°: below that the inside of the
  turn is not defined well enough.
- **Homogeneity** is the even/odd split within each group (≥ 8 samples, ≥ 4
  per side, means within two combined SEs), as line 133 asks.
- **The model check of line 143** (synthetic swipes, Kolmogorov–Смирнов) is
  not implemented. The game's replay check is the practical stand-in (below).
- Resampling step is 0.25 key widths (`TraceAnalyzer.spacing`), as line 140
  says.

## Application to the decoder

- **Coordinate shift** happens before any decode (`profile.shifted`); the
  journal keeps raw points.
- **Tolerances:** `passRadius` is scaled relatively (safe: `DecoderTuning`
  resets it every swipe), while `sigmaPass`/`sigmaStraight` are set
  *absolutely* from `BeamDecoder.Params()` defaults × scale — tuning does not
  reset them, so relative scaling would compound swipe after swipe. The scale
  is `spreadScale`, clamped to 0.7–1.5 (line 154).
- **Angle-dependent turn tolerance** is a post-decode re-score
  (`ProfileRescore`, weight 0.3) with template centres shifted inward by the
  expected cut, not a change inside the beam as line 155 sketches. Same
  ranking effect for the «домашнему» case without touching the beam's
  internals; the bonus is small next to the beam's geometry cost so it only
  breaks ties.
- **Tempo:** the game's speed seeds `SwipeTempo.setTypical` once (line 156).
  The slow/fast boundaries stay relative to typical; `speedSpread` is stored
  but not wired into them yet.
- **Applied flags:** the keyboard applies each profile part when
  `applied[key] != false` (opt-out; a profile saved by an older build has no
  flags and still works). The game's replay check writes all three flags
  after it passes. Offline tools (`swipe-type`, `swipe-calibrate`) always
  apply the full model regardless of flags — they are analysis tools, not
  the keyboard.
- **Replay check (line 158), simplified:** re-estimates from the last 30
  attempts of this language/width, re-decodes them with shift + rescore
  applied, and applies only when recognition stays within 5 percentage
  points of the plain decoder (cal.md gives no number for «не ухудшают»;
  −5 п.п. is the generous reading, and the check also deletes an installed
  profile when it fails). Not implemented: replaying the last 500 journal
  swipes, and including the tolerance part in the replay (the check tests
  shift + rescore only).
- **Phrase mode** (`decodePhrase`) does not apply the profile: the profile is
  measured on single words, and phrase decoding has its own geometry path.

## Data and files

- **Journal `times` are in seconds**, not the milliseconds of line 201: the
  whole codebase (`TimeInterval`, `SwipeTempo.speed`, `TraceAnalyzer`) works
  in seconds, and old tools read the journal. Calibration *attempts* store
  milliseconds as the attempt format specifies, and `analyze(layout:)`
  converts. Both are documented at the field.
- `times` is an optional field on `SwipeSample`, so logs without it still
  decode (backward compatibility); attempts without valid times are simply
  filtered by the duration check.
- Profiles live at `profile_ru.json` / `profile_en.json` and attempts at
  `calibration_attempts.jsonl` in the App Group (`Library/Bridge`), language
  ids `"ru"`/`"en"` — the same convention as the rest of VoiceBridge.
- A profile is tied to its keyboard width (`keyboardWidth`, ±0.01): the game
  filters attempts, `swipe-calibrate` filters attempts, and the keyboard
  ignores profiles of another width. The game sets `keyboardWidth` on the
  saved profile explicitly (both layouts are 11 units, so the default already
  matches — but an explicit field survives a future layout change).
- `swipe-calibrate` takes explicit file paths (no App Group on a Mac) and is
  the offline twin of the game: same estimator, same attempt format.

## Game UI

- Issue details are written by `TraceAnalyzer` in Russian (they mirror what
  the analyzer shows the person while typing); the game prefixes them with
  English kind labels («Cut the turn: недолёт на повороте …»). Localizing the
  details properly needs a strings table — owed, not assumed away.
- Scoring uses the installed profile's `typicalSpeed` when there is one, so
  the speed bonus is relative to the person's own pace (line 86).

## Tests

- **The aim-recovery test offsets vertically.** A horizontal offset along
  horizontal segments is invisible to the nearest-point alignment: the shifted
  path still passes through the key centres, so residuals stay ≈ 0. A vertical
  offset lifts every point off its centre. Letters on steep row-to-row
  diagonals (pitch 1.5 vs 1.0) only partially show it, hence the generous
  band (dy recovered above 0.1, dx ≈ 0 ± 0.2) rather than an exact match.
- The estimator test uses six long words (58 letters) so every row has ≥ 17
  letters — above the shrinkage noise floor (n₀ = 10) the test can assert on.
- `TraceAnalyzer.normalize` folds both layout aliases (ё→е, ъ→ь) so «подъезд»
  and «щётка» compare equal to their swiped forms.