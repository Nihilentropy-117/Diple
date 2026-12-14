import DipleCore
import SwiftUI
import UIKit

/// Cover art that keeps working offline: fetched once, then read from the caches folder.
struct CoverView: View {
    let itemID: String
    var size: CGFloat = 48

    @EnvironmentObject private var model: AppModel
    @Environment(\.theme) private var theme
    @State private var image: UIImage?

    private static var folder: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var file: URL {
        let safe = String(itemID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return Self.folder.appendingPathComponent("\(safe).img")
    }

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
        .task(id: itemID) { await load() }
    }

    private func load() async {
        let path = file
        if let data = try? Data(contentsOf: path), let cached = UIImage(data: data) {
            image = cached
            return
        }
        guard let url = model.abs?.coverURL(itemID: itemID, width: 400),
            let (data, response) = try? await URLSession.shared.data(from: url),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let fetched = UIImage(data: data)
        else { return }
        try? data.write(to: path, options: .atomic)
        image = fetched
    }
}
