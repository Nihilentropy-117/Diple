import DipleCore
import SwiftUI
import UIKit

/// The play screen: cover, scrubber, transport and the snip button. Lives in the Playing tab.
struct PlayerView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: Player
    @Environment(\.theme) private var theme

    @State private var scrub: Double = 0
    @State private var scrubbing = false
    @State private var cover: UIImage?

    private let rates: [Double] = [0.8, 1.0, 1.2, 1.5, 1.75, 2.0, 2.5]

    var body: some View {
        ScrollView {
            if let info = player.nowPlaying {
                content(info)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .themedScreen()
    }

    private func content(_ info: NowPlaying) -> some View {
        VStack(spacing: 18) {
            ThemeStatusLine(playing: player.isPlaying)

            Group {
                if let cover {
                    Image(uiImage: cover).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Rectangle().fill(.quaternary)
                        .overlay(Image(systemName: "headphones").font(.largeTitle).foregroundStyle(.secondary))
                }
            }
            .frame(maxWidth: 240, maxHeight: 240)
            .task(id: info.itemID) { cover = await CoverStore.image(itemID: info.itemID, abs: model.abs) }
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
        // Chicago's transport is a row of small square buttons; elsewhere play is one big disc.
        let boxed = theme.id == .retro
        let state = player.isPlaying ? "pause" : "play"
        return HStack(spacing: boxed ? 6 : 22) {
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
                Image(systemName: "gobackward").font(boxed ? Font.title2 : Font.title)
            }
            .accessibilityLabel("Back \(Int(model.settings.skipBackward)) seconds")

            Button {
                player.toggle()
            } label: {
                Image(systemName: boxed ? "\(state).fill" : "\(state).circle.fill")
                    .font(boxed ? Font.title : Font.system(size: 68))
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Button {
                player.skipForward()
            } label: {
                Image(systemName: "goforward").font(boxed ? Font.title2 : Font.title)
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
        .themedTransport()
    }

    private func rateLabel(_ rate: Double) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : "\(rate.formatted())×"
    }
}
