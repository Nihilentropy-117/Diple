import DipleCore
import SwiftUI

/// Look a snip over before keeping it: listen, move its edges, pull in more transcript, fix the text.
struct ReviewView: View {
    let snipID: String

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var mainPlayer: Player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @StateObject private var audio = ClipPlayer()

    @State private var detail: SnipDetail?
    @State private var sentences: [TranscriptSentence] = []
    @State private var selection: ClosedRange<Int>?
    /// Edges set from the playhead; they override the sentence edges.
    @State private var customStart: Double?
    @State private var customEnd: Double?
    @State private var boundsChanged = false
    @State private var text = ""
    @State private var textTouched = false
    @State private var note = ""
    @State private var noteTouched = false
    @State private var working: String?
    @State private var errorText: String?
    /// True when the screen shows the phone's copy: the server is out of reach or has edits to catch up on.
    @State private var offline = false
    @State private var confirmExtend: ExtendSide?
    @State private var confirmDiscard = false
    @FocusState private var editing: Bool
    @FocusState private var editingNote: Bool

    enum ExtendSide: String, Identifiable {
        case before, after
        var id: String { rawValue }
    }

    private var window: SnipDetail.Window? { detail?.window }

    /// Clip edges on the file's timeline, as they would be saved right now.
    private var start: Double {
        if let customStart { return customStart }
        if boundsChanged, let sel = selection, sentences.indices.contains(sel.lowerBound) {
            return max(window?.startS ?? 0, sentences[sel.lowerBound].start - 0.2)
        }
        return detail?.startS ?? window?.startS ?? 0
    }

    private var end: Double {
        if let customEnd { return customEnd }
        if boundsChanged, let sel = selection, sentences.indices.contains(sel.upperBound) {
            return min(window?.endS ?? .greatestFiniteMagnitude, sentences[sel.upperBound].end + 0.35)
        }
        return detail?.endS ?? window?.endS ?? 0
    }

    private var playhead: Double { (window?.startS ?? 0) + audio.time }

    var body: some View {
        Group {
            if let detail, let window = detail.window {
                content(detail, window)
            } else if let detail {
                unavailable(detail)
            } else if let errorText {
                ContentUnavailableView {
                    Label("Can't load this snip", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(errorText)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .themedScreen()
        .navigationTitle(detail?.media?.episodeTitle ?? detail?.media?.title ?? "Snip")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onDisappear { audio.pause() }
        .confirmationDialog(
            "Transcribing more rebuilds the whole transcript from scratch. Your corrections to this snip's text will be lost.",
            isPresented: Binding(get: { confirmExtend != nil }, set: { if !$0 { confirmExtend = nil } }),
            titleVisibility: .visible
        ) {
            Button("Transcribe 60 more seconds", role: .destructive) {
                if let side = confirmExtend { Task { await extend(side) } }
            }
        }
        .confirmationDialog("Discard this snip and its clip?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { Task { await discard() } }
        }
    }

    private func unavailable(_ detail: SnipDetail) -> some View {
        ContentUnavailableView {
            Label(detail.isBusy ? "Still processing" : "Nothing to review", systemImage: detail.isBusy ? "hourglass" : "exclamationmark.triangle")
        } description: {
            Text(detail.error ?? "The server has no transcript for this snip yet.")
        } actions: {
            Button("Refresh") { Task { await load() } }
            Button("Discard", role: .destructive) { confirmDiscard = true }
        }
    }

    private func content(_ detail: SnipDetail, _ window: SnipDetail.Window) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let working {
                    Label(working, systemImage: "hourglass").font(.footnote).foregroundStyle(.secondary)
                }
                if let errorText {
                    Text(errorText).font(.footnote).foregroundStyle(.orange)
                }
                if offline {
                    Label(
                        "Offline. Changes are kept on this phone and sent when the server is back. Transcribing more needs the server.",
                        systemImage: "wifi.slash"
                    )
                    .font(.footnote).foregroundStyle(.secondary)
                }

                extendButton(.before, enabled: window.startS > 0.5)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(sentences) { sentence in
                        sentenceRow(sentence)
                    }
                    if sentences.isEmpty {
                        Text("No speech was found in this stretch.").foregroundStyle(.secondary)
                    }
                }

                extendButton(.after, enabled: window.endS < (detail.file?.durationS ?? .greatestFiniteMagnitude) - 0.5)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Quote text").font(.headline)
                        Spacer()
                        if textTouched {
                            Button("Reset to transcript") {
                                text = Transcript.text(window.words, from: start, to: end)
                                textTouched = false
                            }
                            .font(.footnote)
                        }
                    }
                    TextEditor(text: Binding(
                        get: { text },
                        set: {
                            if $0 != text { textTouched = true }
                            text = $0
                        })
                    )
                    .focused($editing)
                    .frame(minHeight: 140)
                    .padding(6)
                    .scrollContentBackground(theme.isStyled ? .hidden : .automatic)
                    .background(theme.surface ?? .clear)
                    .overlay(theme.shape(radius: 8).stroke(.quaternary))
                    Text("Editing corrects the transcript for this snip. The audio clip stays as it is.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Note").font(.headline)
                    TextField(
                        "Add a note",
                        text: Binding(
                            get: { note },
                            set: {
                                if $0 != note { noteTouched = true }
                                note = $0
                            }),
                        axis: .vertical
                    )
                    .lineLimit(2...6)
                    .focused($editingNote)
                    .padding(10)
                    .background(theme.surface ?? .clear)
                    .overlay(theme.shape(radius: 8).stroke(.quaternary))
                    Text("Your own words about this snip. Saved when you tap Approve or Save.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Button("Discard snip", role: .destructive) { confirmDiscard = true }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) { controls(window) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(detail.reviewedAt == nil ? "Approve" : "Save") { Task { await save() } }
                    .bold()
                    .disabled(working != nil)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    editing = false
                    editingNote = false
                }
            }
        }
    }

    private func sentenceRow(_ sentence: TranscriptSentence) -> some View {
        let mid = (sentence.start + sentence.end) / 2
        let selected = mid >= start && mid <= end
        let playing = audio.isPlaying && playhead >= sentence.start && playhead < sentence.end
        return Button {
            tap(sentence)
        } label: {
            Text(sentence.text)
                .foregroundStyle(selected ? .primary : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .background(selected ? Color.accentColor.opacity(playing ? 0.32 : 0.16) : (playing ? Color.secondary.opacity(0.18) : .clear))
                .clipShape(theme.shape(radius: 8))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Play from here") {
                audio.play(from: sentence.start - (window?.startS ?? 0))
            }
            Button("Start the snip here") { setStart(sentence.start - 0.2) }
            Button("End the snip here") { setEnd(sentence.end + 0.35) }
        }
        .accessibilityHint(selected ? "In the snip. Tap the first or last sentence to trim it." : "Tap to extend the snip to here.")
    }

    private func extendButton(_ side: ExtendSide, enabled: Bool) -> some View {
        Button {
            if textTouched || detail?.textEdited == true {
                confirmExtend = side
            } else {
                Task { await extend(side) }
            }
        } label: {
            Label(
                side == .before ? "Transcribe 60 seconds earlier" : "Transcribe 60 seconds later",
                systemImage: side == .before ? "arrow.up.to.line" : "arrow.down.to.line"
            )
            .font(.footnote)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(!enabled || working != nil || offline)
    }

    private func controls(_ window: SnipDetail.Window) -> some View {
        let length = max(window.endS - window.startS, 1)
        return VStack(spacing: 8) {
            Slider(
                value: Binding(get: { min(audio.time, length) }, set: { audio.seek(to: $0) }),
                in: 0...length)
            HStack {
                Text(formatTime(playhead)).monospacedDigit()
                Spacer()
                Text("Snip: \(formatTime(start)) to \(formatTime(end)) · \(Int((end - start).rounded())) s").monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("Start here") { setStart(playhead) }
                    .disabled(playhead >= end - 0.5)
                Spacer()
                Button {
                    audio.toggle()
                } label: {
                    Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill").font(.title3)
                }
                .accessibilityLabel(audio.isPlaying ? "Pause" : "Play")
                Button {
                    audio.play(from: start - window.startS, to: end - window.startS)
                } label: {
                    Label("Play snip", systemImage: "bookmark.fill")
                }
                Spacer()
                Button("End here") { setEnd(playhead) }
                    .disabled(playhead <= start + 0.5)
            }
            .buttonStyle(.bordered)
            .font(.footnote)
            if audio.failed {
                Text(offline
                    ? "The audio for this snip isn't saved on this phone."
                    : "The audio for this stretch couldn't be loaded. The server may be out of reach.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(theme.barStyle)
    }

    // MARK: Editing the range

    private func boundsDidChange() {
        boundsChanged = true
        if !textTouched, let window {
            text = Transcript.text(window.words, from: start, to: end)
        }
    }

    /// Typed corrections belong to the range they were typed for. Before the range moves they are
    /// written to the server's transcript, so the move starts from corrected words.
    private func commitTextIfNeeded() async -> Bool {
        guard textTouched else { return true }
        working = "Saving your corrections…"
        defer { working = nil }
        do {
            let result = try await model.updateSnip(id: snipID, pendingUpdate(reviewed: nil))
            apply(result.snip)
            offline = result.offline
            errorText = nil
            return true
        } catch {
            errorText = error.localizedDescription
            return false
        }
    }

    private func tap(_ sentence: TranscriptSentence) {
        let time = (sentence.start + sentence.end) / 2
        Task {
            guard await commitTextIfNeeded() else { return }
            // Sentences may have been rebuilt by the save; find the tapped one again by time.
            guard let target = sentences.first(where: { time >= $0.start && time <= $0.end }) ?? sentences.first(where: { $0.index == sentence.index })
            else { return }
            let current = Transcript.selection(sentences, start: start, end: end)
            selection = Transcript.toggle(target.index, in: current)
            customStart = nil
            customEnd = nil
            boundsDidChange()
        }
    }

    private func setStart(_ value: Double) {
        Task {
            guard await commitTextIfNeeded(), let window else { return }
            let pinnedEnd = end
            customStart = min(max(window.startS, value), pinnedEnd - 0.5)
            customEnd = pinnedEnd
            boundsDidChange()
        }
    }

    private func setEnd(_ value: Double) {
        Task {
            guard await commitTextIfNeeded(), let window else { return }
            let pinnedStart = start
            customEnd = max(min(window.endS, value), pinnedStart + 0.5)
            customStart = pinnedStart
            boundsDidChange()
        }
    }

    // MARK: Server calls

    private func apply(_ fresh: SnipDetail) {
        detail = fresh
        sentences = Transcript.sentences(fresh.window?.words ?? [])
        selection = nil
        customStart = nil
        customEnd = nil
        boundsChanged = false
        text = fresh.text ?? ""
        textTouched = false
        // A reload in the middle of reviewing must not throw away a note that is still being typed.
        if !noteTouched {
            note = fresh.note ?? ""
        }
        Task {
            // The phone's copy of the audio when there is one, the server's otherwise.
            if let url = await model.snipAudioURL(fresh), detail?.window == fresh.window {
                audio.load(url)
            }
        }
    }

    private func load() async {
        guard model.diple != nil else {
            errorText = "Add your Diple server in Settings."
            return
        }
        mainPlayer.pause()
        do {
            let result = try await model.snipDetail(id: snipID)
            apply(result.snip)
            offline = result.offline
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// The changes on screen as one update. Text is sent only when it was typed; the server then
    /// corrects its transcript with it. A moved range otherwise takes its text from the transcript.
    private func pendingUpdate(reviewed: Bool?) -> SnipUpdate {
        SnipUpdate(
            startS: boundsChanged ? start : nil,
            endS: boundsChanged ? end : nil,
            text: textTouched ? text : nil,
            reviewed: reviewed,
            note: noteTouched ? note : nil)
    }

    private func save() async {
        working = boundsChanged && !offline ? "Cutting the new clip…" : "Saving…"
        defer { working = nil }
        do {
            let result = try await model.updateSnip(id: snipID, pendingUpdate(reviewed: true))
            if result.offline { model.show("Saved on this phone. It syncs when the server is back.") }
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func extend(_ side: ExtendSide) async {
        guard let diple = model.diple else { return }
        confirmExtend = nil
        working = "Transcribing 60 more seconds. This can take a minute…"
        defer { working = nil }
        do {
            // Keep any moved edges: they are saved first, then the wider transcript is built around them.
            if boundsChanged {
                guard try await !model.updateSnip(id: snipID, SnipUpdate(startS: start, endS: end)).offline else {
                    offline = true
                    errorText = "Transcribing more needs the server, and it is out of reach."
                    return
                }
            }
            try await diple.extend(id: snipID, before: side == .before ? 60 : 0, after: side == .after ? 60 : 0)
            audio.reset()
            for _ in 0..<300 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let fresh = try await diple.snip(id: snipID)
                if !fresh.isBusy {
                    await model.keepSnip(fresh)
                    apply(fresh)
                    errorText = fresh.isReady ? nil : (fresh.error ?? "The wider transcript failed.")
                    return
                }
            }
            errorText = "Still transcribing. Pull to refresh the Snips list in a moment."
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func discard() async {
        do {
            try await model.deleteSnip(id: snipID)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
