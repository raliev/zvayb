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
    @State private var spaceAfterSwipe = VoiceBridge.sharedDefaults?.object(forKey: VoiceBridge.spaceAfterSwipeKey) as? Bool ?? true
    @State private var retryFusion = VoiceBridge.sharedDefaults?.object(forKey: VoiceBridge.retryFusionKey) as? Bool ?? true
    @State private var tempo = VoiceBridge.sharedDefaults?.object(forKey: VoiceBridge.tempoAdaptationKey) as? Bool ?? true
    @State private var export: ExportFile?
    @State private var confirmClear = false
    @State private var text = ""

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text).frame(minHeight: 90)
            } header: {
                Text("Try it")
            } footer: {
                Text("Changes apply immediately, so you can tune right here.")
            }

            Section {
                Toggle("Space after swiped word", isOn: $spaceAfterSwipe)
            } header: {
                Text("Spaces")
            } footer: {
                Text("If you tap letters right after a swiped word, a space is inserted before them, as before the next swipe.")
            }

            Section {
                Toggle("Retry remembers the deleted swipe", isOn: $retryFusion)
                Toggle("Slow swipe spells literally", isOn: $tempo)
            } header: {
                Text("Swipe behavior")
            } footer: {
                Text("Retry: if you delete a swiped word and swipe it again, both swipes are recognized together and the deleted word is not offered first. Slow swipe: a slow, careful swipe is taken letter by letter, so names and words missing from the dictionary come through; a fast one leans on the dictionary. Speed is compared with your usual one.")
            }

            Section {
                knob("Miss tolerance", value: $tuning.passRadius, in: 0.8...1.8, step: 0.1, format: String(localized: "%.1f keys"),
                     hint: "How far from a letter the finger may pass. Higher forgives sloppiness but is slower and suggests more random words.")
                knob("Whole-word replacement", value: $tuning.leadMargin, in: 0...3, step: 0.25, format: "%.2f",
                     hint: "Lower puts a dictionary word that matches the whole swipe first more often, instead of the letter-by-letter result.")
                knob("Out-of-dictionary penalty", value: $tuning.oovPenalty, in: 2...16, step: 1, format: "%.0f",
                     hint: "Higher suggests made-up spellings (names, rare words) less often.")
                knob("Word frequency weight", value: $tuning.wordWeight, in: 0.3...2, step: 0.1, format: "%.1f",
                     hint: "Higher prefers common words even if they fit the trajectory worse.")
            } header: {
                Text("Swipe recognition")
            }

            Section {
                knob("Context weight", value: $tuning.contextWeight, in: 0...3, step: 0.1, format: "%.1f",
                     hint: "How much the previous words influence the choice.")
                knob("Frequency weight with context", value: $tuning.contextPrior, in: 0...1.5, step: 0.05, format: "%.2f",
                     hint: "General word frequency on top of the context.")
            } header: {
                Text("Context model")
            } footer: {
                Text("Applies when the context model is on in “Voice input and Claude” → “Experimental”.")
            }

            Section {
                Button("Reset to defaults", role: .destructive) { tuning = .defaults }
                    .disabled(tuning == .defaults)
            }

            Section {
                Toggle("Record swipes", isOn: $journalOn)
                Picker("Keep last", selection: $journalLimit) {
                    ForEach([500, 2000, 5000, 10000], id: \.self) { Text("\($0)").tag($0) }
                }
                LabeledContent("Recorded", value: "\(journalCount)")
                Button("Export…") { export = SwipeJournal.exportCopy().map(ExportFile.init) }
                    .disabled(journalCount == 0)
                Button("Clear", role: .destructive) { confirmClear = true }
                    .disabled(journalCount == 0)
            } header: {
                Text("Swipe log")
            } footer: {
                Text("Trajectory, candidates, chosen word, whether it was deleted, and up to 80 characters of text before it. Stored only on the iPhone; it leaves only when you export it. Format: JSONL, readable by `swipe-eval --log`.")
            }
        }
        .navigationTitle("Swipe typing")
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
        .onChange(of: spaceAfterSwipe) { on in
            VoiceBridge.sharedDefaults?.set(on, forKey: VoiceBridge.spaceAfterSwipeKey)
            VoiceBridge.settingsChanged()
        }
        .onChange(of: retryFusion) { on in
            VoiceBridge.sharedDefaults?.set(on, forKey: VoiceBridge.retryFusionKey)
            VoiceBridge.settingsChanged()
        }
        .onChange(of: tempo) { on in
            VoiceBridge.sharedDefaults?.set(on, forKey: VoiceBridge.tempoAdaptationKey)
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
        .confirmationDialog("Delete all recorded swipes?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Delete \(journalCount)", role: .destructive) {
                SwipeJournal.clear()
                journalCount = 0
            }
        }
        .sheet(item: $export) { ActivityView(items: [$0.url]) }
    }

    private func knob(_ title: LocalizedStringKey, value: Binding<Float>, in range: ClosedRange<Float>, step: Float,
                      format: String, hint: LocalizedStringKey) -> some View {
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
