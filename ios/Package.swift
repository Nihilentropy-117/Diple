// swift-tools-version: 6.0

import Foundation
import PackageDescription

// DipleCore is plain Foundation, so its tests run on any machine with Swift:
//   DIPLE_CORE_ONLY=1 swift test
// Without that variable the package is the full iOS app, built with xtool.
let coreOnly = ProcessInfo.processInfo.environment["DIPLE_CORE_ONLY"] != nil

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

var products: [Product] = []
var targets: [Target] = [
    .target(name: "DipleCore", swiftSettings: swift5),
    .testTarget(name: "DipleCoreTests", dependencies: ["DipleCore"], swiftSettings: swift5),
]

if coreOnly {
    products.append(.library(name: "DipleCore", targets: ["DipleCore"]))
} else {
    // xtool expects exactly one library product: the app.
    products.append(.library(name: "Diple", targets: ["Diple"]))
    targets.append(.target(name: "Diple", dependencies: ["DipleCore"], swiftSettings: swift5))
}

let package = Package(
    name: "Diple",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: products,
    targets: targets
)
