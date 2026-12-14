import DipleCore
import SwiftUI

struct PlayerView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: Player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    @State private var scrub: Double = 0
    @State private var scrubbing = false

    private let rates: [Double] = [0.8, 1.0, 1.2, 1.5, 1.75, 2.0, 2.5]

    var body: some View {
        NavigationStack {
            Group {
                if let info = player.nowPlaying {
                    content(info)
                } else {
                    ContentUnavailableView("Nothing playing", systemImage: "headphones")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .themedScreen()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func content(_ info: NowPlaying) -> some View {
        VStack(spacing: 18) {
            ThemeStatusLine(playing: player.isPlaying)

            AsyncImage(url: info.coverURL) { image in
                image.resizable().aspectRatio(contentMode: .fit)
            } placeholder: {
                Rectangle().fill(.quaternary)
                    .overlay(Image(systemName: "headphones").font(.largeTitle).foregroundStyle(.secondary))
            }
            .frame(maxWidth: 240, maxHeight: 240)
            .modifier(CoverChrome(playing: player.isPlaying))

            VStack(spacing: 4) {
                title(info)
                Text(info.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let chapter = player.currentChapter {
                    Text(chapter.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }

            VStack(spacing: 2) {
                Slider(
                    value: $scrub, in: 0...max(info.duration, 1),
                    onEditingChanged: { editing in
                        scrubbing = editing
                        if !editing { player.seek(to: scrub) }
                    })
                HStack {
                    Text(formatTime(scrubbing ? scrub : player.position))
                    Spacer()
                    Text("-" + formatTime(max(0, info.duration - (scrubbing ? scrub : player.position))))
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }

            transport

            // The on-screen equivalent of the steering-wheel double press.
            Button {
                player.snip()
            } label: {
                Label("Snip", systemImage: "bookmark.fill")
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .themedProminentButton()

            HStack {
                Menu {
                    Picker("Speed", selection: $model.settings.playbackRate) {
                        ForEach(rates, id: \.self) { rate in
                            Text(rateLabel(rate)).tag(rate)
                        }
                    }
                } label: {
                    Label(rateLabel(model.settings.playbackRate), systemImage: "speedometer")
                }
                Spacer()
                if player.isBuffering {
                    ProgressView()
                }
            }
            .font(.subheadline)

            if let message = player.errorMessage ?? model.banner {
                Text(message).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .onAppear { scrub = player.position }
        .onChange(of: player.position) { _, new in
            if !scrubbing { scrub = new }
        }
    }

    @ViewBuilder
    private func title(_ info: NowPlaying) -> some View {
        let text = Text(info.title).font(.headline).multilineTextAlignment(.center).lineLimit(3)
        if theme.id == .cyber {
            text.glitch(active: player.isPlaying)
        } else {
            text
        }
    }

    /// Previous and next move by chapter in a book and by episode in a podcast.
    private var transport: some View {
        let unit = model.playingEpisode ? "episode" : "chapter"
        return HStack(spacing: 22) {
            Button {
                model.goPrevious()
            } label: {
                Image(systemName: "backward.end.fill").font(.title2)
            }
            .disabled(!model.canGoPrevious)
            .accessibilityLabel("Previous \(unit)")

            Button {
                player.skipBackward()
            } label: {
                Image(systemName: "gobackward").font(.title)
            }
            .accessibilityLabel("Back \(Int(model.settings.skipBackward)) seconds")

            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 68))
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Button {
                player.skipForward()
            } label: {
                Image(systemName: "goforward").font(.title)
            }
            .accessibilityLabel("Forward \(Int(model.settings.skipForward)) seconds")

            Button {
                model.goNext()
            } label: {
                Image(systemName: "forward.end.fill").font(.title2)
            }
            .disabled(!model.canGoNext)
            .accessibilityLabel("Next \(unit)")
        }
    }

    private func rateLabel(_ rate: Double) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : "\(rate.formatted())×"
    }
}
