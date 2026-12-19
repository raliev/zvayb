import SwiftUI
import SwipeCore
import VoiceBridge

/// Swipe recognition knobs and the swipe journal. Everything lives in the App
/// Group defaults; the keyboard re-reads it on a Darwin notification, so the
/// test field below reacts to the sliders immediately.
struct TuningView: View {
    @State private var tuning = DecoderTuning.load(from: VoiceBridge.sharedDefaults)
    @State private var journalOn = VoiceBridge.sharedDefaults?.object(forKey: VoiceBridge.swipeLogKey) as? Bool ?? true
    @State private var journalLimit = VoiceBridge.sharedDefaults?.object(forKey: VoiceBridge.swipeLogLimitKey) as? Int
        ?? VoiceBridge.defaultSwipeLogLimit
    @State private var journalCount = 0
    @State private var export: ExportFile?
    @State private var confirmClear = false
    @State private var text = ""

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text).frame(minHeight: 90)
            } header: {
                Text("Попробовать")
            } footer: {
                Text("Настройки применяются сразу, можно подбирать прямо здесь.")
            }

            Section {
                knob("Допуск промаха", value: $tuning.passRadius, in: 0.8...1.8, step: 0.1, format: "%.1f клав.",
                     hint: "Насколько далеко от буквы может пройти палец. Больше — прощает неаккуратность, но медленнее и больше случайных слов.")
                knob("Замена на словарное слово", value: $tuning.leadMargin, in: 0...3, step: 0.25, format: "%.2f",
                     hint: "Меньше — чаще ставит первым словарное слово, похожее на свайп целиком, вместо найденного по буквам.")
                knob("Штраф за слова не из словаря", value: $tuning.oovPenalty, in: 2...16, step: 1, format: "%.0f",
                     hint: "Больше — реже предлагает выдуманные написания (имена, редкие слова).")
                knob("Вес частоты слова", value: $tuning.wordWeight, in: 0.3...2, step: 0.1, format: "%.1f",
                     hint: "Больше — предпочитает частые слова, даже если они хуже совпадают с траекторией.")
            } header: {
                Text("Распознавание свайпа")
            }

            Section {
                knob("Вес контекста", value: $tuning.contextWeight, in: 0...3, step: 0.1, format: "%.1f",
                     hint: "Насколько предыдущие слова влияют на выбор.")
                knob("Вес частоты при контексте", value: $tuning.contextPrior, in: 0...1.5, step: 0.05, format: "%.2f",
                     hint: "Общая частотность слова поверх контекста.")
            } header: {
                Text("Контекстная модель")
            } footer: {
                Text("Действует, когда контекстная модель включена в «Голосовой ввод и Claude» → «Экспериментально».")
            }

            Section {
                Button("Сбросить по умолчанию", role: .destructive) { tuning = .defaults }
                    .disabled(tuning == .defaults)
            }

            Section {
                Toggle("Записывать свайпы", isOn: $journalOn)
                Picker("Хранить последние", selection: $journalLimit) {
                    ForEach([500, 2000, 5000, 10000], id: \.self) { Text("\($0)").tag($0) }
                }
                LabeledContent("Записано", value: "\(journalCount)")
                Button("Выгрузить…") { export = SwipeJournal.exportCopy().map(ExportFile.init) }
                    .disabled(journalCount == 0)
                Button("Очистить", role: .destructive) { confirmClear = true }
                    .disabled(journalCount == 0)
            } header: {
                Text("Журнал свайпов")
            } footer: {
                Text("Траектория, варианты, выбранное слово, стёрто ли оно, и до 80 символов текста перед ним. Хранится только на iPhone, наружу уходит лишь при выгрузке. Формат — JSONL, читается `swipe-eval --log`.")
            }
        }
        .navigationTitle("Свайп-набор")
        .onAppear { journalCount = SwipeJournal.count() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            journalCount = SwipeJournal.count()
        }
        .onChange(of: text) { _ in
            // Swipes typed in the test field land in the journal a moment later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { journalCount = SwipeJournal.count() }
        }
        .onChange(of: tuning) { t in
            t.save(to: VoiceBridge.sharedDefaults)
            VoiceBridge.settingsChanged()
        }
        .onChange(of: journalOn) { on in
            VoiceBridge.sharedDefaults?.set(on, forKey: VoiceBridge.swipeLogKey)
            VoiceBridge.settingsChanged()
        }
        .onChange(of: journalLimit) { n in
            VoiceBridge.sharedDefaults?.set(n, forKey: VoiceBridge.swipeLogLimitKey)
            VoiceBridge.settingsChanged()
        }
        .confirmationDialog("Удалить все записанные свайпы?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Удалить \(journalCount)", role: .destructive) {
                SwipeJournal.clear()
                journalCount = 0
            }
        }
        .sheet(item: $export) { ActivityView(items: [$0.url]) }
    }

    private func knob(_ title: String, value: Binding<Float>, in range: ClosedRange<Float>, step: Float,
                      format: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue)).foregroundColor(.secondary).monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
            Text(hint).font(.caption).foregroundColor(.secondary)
        }
    }
}

private struct ExportFile: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
