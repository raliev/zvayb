# Передача доработки: калибровка почерка для свайп-клавиатуры

Спецификация — `cal.md` (в корне, эта же ветка). Все спорные решения и допущения
записаны в `ASSUMPTIONS.md`. Этот файл — оглавление и план входа для другого
программиста.

## Главное, что нужно знать сразу

**Код ни разу не скомпилирован.** Доработка сделана на Linux без Swift-тулчейна,
всё написано «вслепую»: каждая сигнатура сверена с исходниками, но это не
компилятор. Первая задача на Mac:

```
swift build
swift test
```

Ожидаются ошибки компиляции — чинить их, не меняя логику. iOS-часть собирается
только в Xcode (см. «Сборка iOS» ниже).

## Что сделано (одним абзацем)

Персонализация свайп-декодера по cal.md: измерение траектории (`TraceAnalyzer`),
устойчивая оценка девяти параметров почерка (`ProfileEstimator`), модель
`HandwritingProfile` (один JSON на язык), применение к декодеру (сдвиг
координат, масштаб допусков, поворотные допуски по углам, темп), игра
калибровки в iOS-приложении с прогресс-баром и replay-проверкой, офлайн-утилита
`swipe-calibrate` и `--profile personal.json` у `swipe-type`.

## Потоки данных

```
игра (iOS) ──> calibration_attempts.jsonl ──> ProfileEstimator ──> profile_ru.json / profile_en.json
                                                                        │
клавиатура (KeyboardModel) <─────────── App Group ──────────────────────┘
   └─> сдвиг точек → декодер → ProfileRescore → кандидаты

swipes.jsonl (times, секунды) ──> swipe-calibrate / swipe-type --profile
```

Файлы в App Group (`group.com.raufaliev.swipekeyboard`, `Library/Bridge`):
`profile_ru.json`, `profile_en.json`, `calibration_attempts.jsonl`,
`swipes.jsonl`. Языки — `"ru"` / `"en"`.

## Файлы доработки

### Новые — SwipeCore (измерение и оценка)

| Файл | Что делает |
|---|---|
| `Sources/SwipeCore/TraceAnalyzer.swift` | Монотонное сопоставление букв и точек (DP), невязки вдоль/поперёк биссектрисы поворота, проблемы (`Issue`), баллы попытки (`AttemptScore`: 100·exp(−d²/0.5), +20 за распознавание, speed-бонус, штрафы), валидность (≥150 мс, meanDistance ≤ 2.5) |
| `Sources/SwipeCore/ProfileEstimator.swift` | Оценка параметров из попыток: Хьюбер-среднее и 1.4826×MAD, сжатие к приору (n₀=10), гомогенность (чёт/нечет), `CalibrationProgress.goals` — цели прогресс-бара из таблицы cal.md |
| `Sources/SwipeCore/HandwritingProfile.swift` | Модель профиля: version, language, keyboardWidth, aim по рядам, cuts по корзинам углов, start/end, skip/loop/speed/path; интерполяция aim и cut; `shifted()`, `spreadScale` (0.7–1.5); save/load (даты ISO 8601) |
| `Sources/SwipeCore/ProfileApplication.swift` | Применение: `applyTolerances` (passRadius относительно, sigmaPass/sigmaStraight абсолютно от дефолтов × scale), `seed` в `SwipeTempo`, `ProfileRescore` (центры шаблонов сдвинуты внутрь на ожидаемый срез, вес 0.3) |
| `Sources/SwipeCore/CalibrationWords.swift` | Наборы слов RU (28) / EN (24), `CalibrationSession.make` (два раунда, перемешивание от сида), `WordCoverage` (покрытие букв, корзины поворотов, удвоенные) |
| `Sources/SwipeCore/CalibrationAttempt.swift` | Запись попытки в JSONL (JSON Lines): слова, точки, время (мс), кандидаты, session, keyboardWidth; `analyze(layout:)` |

### Новые — инструменты, тесты, приложение

| Файл | Что делает |
|---|---|
| `Sources/swipe-calibrate/main.swift` | Офлайн-двойник игры: `--attempts`, `--journal` (вес 0.5), `--layout`, `--out`, `--check` (таблица прогресс-бара), `--coverage` |
| `Tests/SwipeCoreTests/CalibrationTests.swift` | Форма сессии, восстановление смещения цели и скорости (вертикальный сдвиг — см. ASSUMPTIONS), флаг удвоенной буквы, speed-бонус только при точности, кривая срезов, rescore сдвигает центры внутрь, round-trip профиля |
| `iOS/App/CalibrationGameView.swift` | Игра: экраны настройки и игры, `CalibrationGame` (ObservableObject), `SwipeSurface` (свой touch-surface в единицах раскладки), оценка живьём, разбор проблем, прогресс-бар, replay-проверка (последние 30 попыток, порог −5 п.п.), apply/delete профиля |
| `ASSUMPTIONS.md` | Все допущения: форма сессии, секунды в журнале, абсолютные sigma, rescore вместо правки beam, replay-порог, фраза-режим вне профиля, что не реализовано |
| `cal.md` | Спецификация (источник истины) |

### Изменённые

| Файл | Что изменилось |
|---|---|
| `Package.swift` | Продукт и таргет `swipe-calibrate` |
| `Sources/SwipeCore/InputEngine.swift` | Поле `times` в `SwipeSample` (секунды от начала свайпа, optional — старые логи читаются) |
| `Sources/SwipeCore/SwipeEvidence.swift` | `SwipeTempo.setTypical(_:)` — seeding темпа из профиля один раз |
| `Sources/SwipeKeyboardUI/KeyboardModel.swift` | `profiles` + `decodeSwipe`: seed темпа, сдвиг точек до декода, `applyTolerances`, `ProfileRescore` после; всё под флагами `applied[key] != false`; журнал пишет сырые точки |
| `Sources/VoiceBridge/VoiceBridge.swift` | `handwritingProfileURL(language:)`, `calibrationAttemptsURL` |
| `Sources/swipe-type/main.swift` | `--profile personal.json` (синтез «личных» свайпов + применение shift/tolerances/rescore), `times` в сэмплах |
| `iOS/App/SwipeKeyboardApp.swift` | NavigationLink «Handwriting calibration» |
| `iOS/Keyboard/KeyboardViewController.swift` | `updateProfiles` при появлении и по уведомлению `settingsChanged` (игра постит его после сохранения) |

## Сборка iOS

```
cd iOS
xcodegen generate        # project.yml уже включает App/ целиком — новые файлы подхватятся
open SwipeKeyboard.xcodeproj
```

Собрать приложение и расширение клавиатуры, поставить на устройство.

## Что проверить на устройстве (не сделано здесь)

1. `SwipeSurface` в игре: масштаб касаний должен совпадать с реальной
   клавиатурой (единицы раскладки → пункты экрана). Это главное допущение о
   платформе — без устройства не проверить.
2. После «Check and apply»: профиль появляется в `profile_ru.json`, клавиатура
   подхватывает его на следующем свайпе (уведомление Darwin уже настроено).
3. Replay-проверка при плохом профиле удаляет установленный файл и сообщает об
   этом.

## Что сознательно не реализовано (по ASSUMPTIONS.md)

- Бонус за серию в игре (×1.2), режим «Слабые места», ротация слов между
  сессиями.
- Оценка группы «двойные буквы» (цель в прогресс-баре есть, статистики нет).
- Затухание данных старше 30 дней; проверка модели (Kolmogorov–Смирнов).
- Фразовый режим (`decodePhrase`) профиль не применяет.
- Локализация русскоязычных detail-строк `Issue` в английском UI (сейчас
  префикс на английском, детализация на русском).

## Ветка

Всё лежит в ветке `handwriting-calibration` (от `main`, коммит
154f772). Мержить в `main` после `swift test` и сборки в Xcode.
