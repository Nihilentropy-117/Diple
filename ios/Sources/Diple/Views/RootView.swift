import DipleCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $model.tab) {
            PlayingView()
                .tabItem { Label("Playing", systemImage: "play.circle") }
                .tag(AppTab.playing)

            NavigationStack { MediaListView(podcasts: false) }
                .withMiniPlayer()
                .tabItem { Label("Audiobooks", systemImage: "book") }
                .tag(AppTab.audiobooks)

            NavigationStack { MediaListView(podcasts: true) }
                .withMiniPlayer()
                .tabItem { Label("Podcasts", systemImage: "mic") }
                .tag(AppTab.podcasts)

            NavigationStack { SnipsView() }
                .withMiniPlayer()
                .tabItem { Label("Snips", systemImage: "bookmark") }
                .badge(model.unfinishedSnipCount)
                .tag(AppTab.snips)

            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await model.becameActive() }
            }
        }
    }
}

/// Compact transport bar that sits above the tab bar whenever something is loaded.
struct MiniPlayer: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: Player
    @Environment(\.theme) private var theme

    var body: some View {
        if player.nowPlaying != nil || model.banner != nil {
            VStack(spacing: 6) {
                if let banner = model.banner {
                    Text(banner)
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let info = player.nowPlaying {
                    controls(info)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(theme.barStyle)
            .overlay(alignment: .top) {
                if let edge = theme.barEdge {
                    Rectangle().fill(edge).frame(height: 1)
                }
            }
        }
    }

    private func controls(_ info: NowPlaying) -> some View {
        HStack(spacing: 14) {
            Button {
                model.openPlayer()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text("\(formatTime(player.position)) of \(formatTime(info.duration))")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                player.snip()
            } label: {
                Image(systemName: "bookmark.fill").font(.title3)
            }
            .accessibilityLabel("Snip")

            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title2)
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
        }
    }
}

extension View {
    func withMiniPlayer() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayer() }
    }
}
