# Zvayb

Прототип русской swipe-клавиатуры: сначала macOS-демо, затем iOS-расширение на том же коде.

## Структура
- `Sources/SwipeCore` — платформенно-независимое ядро (только Foundation): раскладка ЙЦУКЕН, словарь, декодер свайпа, движок ввода. Без изменений переходит в iOS.
- `Sources/SwipeKeyboardUI` — клавиатура на SwiftUI (общая для macOS и iOS): RU/EN, цифры, символы, панель голосового ввода.
- `Sources/VoiceBridge` — канал клавиатура ↔ приложение через App Group (команды, статус, Darwin-уведомления).
- `Sources/SwipeDemoMac` — macOS-демо: поле текста, клавиатура, панель кандидатов, лог свайпов.
- `Sources/swipe-eval` — замер точности на синтетике или на записанных свайпах.
- `iOS/KeyboardViewController.swift` — точка входа клавиатурного расширения (около 60 строк).

## Запуск
    swift run -c release SwipeDemoMac
    swift run -c release swipe-eval                      # синтетика
    swift run -c release swipe-eval --log ~/Library/Application\ Support/SwipeKeyboard/swipes.jsonl
    swift test

## Декодер и модель
`BeamDecoder` идёт по траектории буква за буквой: каждая буква сопоставляется точке, где палец ближе всего к её клавише, а участки между буквами должны быть почти прямыми (неучтённый поворот означает пропущенную букву). Префиксы ранжирует буквенная 4-граммная модель. Ветки внутри словаря дают словарные слова, ранжированные по частоте; остальные дают «похожие на русские» написания со штрафом (в подсказках курсивом).

Ресурсы (`Sources/SwipeCore/Resources`, отображаются в память, ~7,5 МБ):
- `ru_dawg.bin`: 3,2 млн словоформ (OpenCorpora через pymorphy3-dicts-ru, CC-BY-SA, и частые слова из субтитров), минимизированный DAWG, 1,9 МБ
- `ru_freq.bin`: частоты (FrequencyWords / OpenSubtitles 2018, CC-BY-SA-4.0)
- `ru_charlm.bin`: буквенная 4-граммная модель
- `ru_words.txt`: топ слов для подсказок при наборе нажатиями

Пересборка: `pip install -r scripts/requirements.txt && scripts/build_model.py --lang ru && scripts/build_model.py --lang en`.
Английский: слова из субтитров + таблица сокращений (`dont` → `don't`, `im` → `I'm`).

Синтетика (σ прицела 0.22 ширины клавиши): частые слова 96% top-1, редкие словоформы 92%, без словаря 56%.
`swipe-eval --words list.txt`, `--nodict`, `--decoder geo` для сравнения со старым декодером.

## iOS
Проект: `iOS/SwipeKeyboard.xcodeproj` (генерируется из `iOS/project.yml`: `cd iOS && xcodegen generate`).
Приложение-контейнер «Zvayb» + расширение «Zvayb»; общий код берётся из этого пакета.

1. Нужен Xcode 26+ (iPhone на iOS 26). Сборка и установка из терминала:
   `xcodebuild -project iOS/SwipeKeyboard.xcodeproj -scheme SwipeKeyboard -configuration Release -destination id=<UDID> -allowProvisioningUpdates build`
   и `xcrun devicectl device install app --device <UDID> <путь к .app>`. Подпись — Personal Team, Automatic.
2. Открыть проект, схема SwipeKeyboard, выбрать iPhone, Run. Ставить Release-сборку: в Debug декодер в разы медленнее.
3. На iPhone: Настройки → Основные → VPN и управление устройством → доверять разработчику;
   включить Режим разработчика (Настройки → Конфиденциальность и безопасность).
4. Настройки → Основные → Клавиатура → Клавиатуры → Новые → «Zvayb».
5. Бесплатный профиль живёт 7 дней — потом снова Run из Xcode.

## Голосовой ввод через Claude
Клавиатурам iOS запрещён микрофон, поэтому:
1. 🎤 (или 📷 — с последним скриншотом) на клавиатуре пишет команду в App Group и, если приложение не «держит» микрофон, открывает его по `swipekeyboard://voice`.
2. Приложение включает микрофон (фоновый режим audio), распознаёт речь на устройстве (Speech), вы возвращаетесь в чат (◀ вверху слева).
3. «Готово» на клавиатуре → приложение отправляет расшифровку, текст до курсора и скриншот в Claude (`iOS/App/ClaudeClient.swift`), результат на языке клавиатуры возвращается и вставляется.
4. Следующие N минут (настройка) микрофон остаётся активным, и диктовка стартует без перехода в приложение.

Нужно: «Разрешить полный доступ» для клавиатуры, API-ключ в приложении (Голосовой ввод и Claude), разрешения на микрофон, распознавание и фото.

## Данные и лицензии
Словари в `Sources/SwipeCore/Resources` собраны из открытых данных и распространяются на их условиях:
- морфологический словарь [OpenCorpora](https://opencorpora.org) (через `pymorphy3-dicts-ru`), CC BY-SA;
- частоты слов [FrequencyWords](https://github.com/hermitdave/FrequencyWords) (OpenSubtitles 2018), содержимое CC BY-SA 4.0, код MIT.
