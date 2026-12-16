import DipleCore
import SwiftUI
import UIKit

/// Cover art, fetched once and then read from the caches folder, so it keeps working offline.
enum CoverStore {
    private static var folder: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The cover of one item: the saved copy, or a fresh one from Audiobookshelf when it is in reach.
    static func image(itemID: String, abs: ABSClient?) async -> UIImage? {
        let file = folder.appendingPathComponent("\(safePathName(itemID)).img")
        if let data = try? Data(contentsOf: file), let cached = UIImage(data: data) {
            return cached
        }
        guard let request = abs?.coverRequest(itemID: itemID),
            let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let fetched = UIImage(data: data)
        else { return nil }
        try? data.write(to: file, options: .atomic)
        return fetched
    }
}

/// A square cover for lists and cards.
struct CoverView: View {
    let itemID: String
    var size: CGFloat = 48

    @EnvironmentObject private var model: AppModel
    @Environment(\.theme) private var theme
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
                    .overlay(Image(systemName: "headphones").foregroundStyle(.secondary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(theme.shape(radius: size / 8))
        .task(id: itemID) { image = await CoverStore.image(itemID: itemID, abs: model.abs) }
    }
}
