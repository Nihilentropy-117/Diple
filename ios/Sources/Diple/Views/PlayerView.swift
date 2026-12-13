import DipleCore
import SwiftUI

struct PlayerView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: Player
    @Environment(\.dismiss) private var dismiss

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
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func content(_ info: NowPlaying) -> some View {
        VStack(spacing: 20) {
            AsyncImage(url: info.coverURL) { image in
                image.resizable().aspectRatio(contentMode: .fit)
            } placeholder: {
                RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                    .overlay(Image(systemName: "headphones").font(.largeTitle).foregroundStyle(.secondary))
            }
            .frame(maxWidth: 240, maxHeight: 240)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(spacing: 4) {
                Text(info.title).font(.headline).multilineTextAlignment(.center).lineLimit(3)
                Text(info.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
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

            HStack(spacing: 36) {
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
            }

            // The on-screen equivalent of the steering-wheel double press.
            Button {
                player.snip()
            } label: {
                Label("Snip", systemImage: "bookmark.fill")
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)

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

    private func rateLabel(_ rate: Double) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : "\(rate.formatted())×"
    }
}
