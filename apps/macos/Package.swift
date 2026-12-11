// swift-tools-version: 6.0
import Foundation
import PackageDescription

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let package = Package(
    name: "Paste",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "PasteApp", targets: ["PasteApp"]),
        .library(name: "PasteMacCore", targets: ["PasteMacCore"]),
        .library(name: "PasteCoreBridge", targets: ["PasteCoreBridge"])
    ],
    targets: [
        .systemLibrary(name: "paste_ffiFFI", path: "Generated/paste_ffiFFI"),
        .target(name: "PasteCoreBridge", dependencies: ["paste_ffiFFI"], path: "Generated/PasteCoreBridge",
                linkerSettings: [.unsafeFlags([root.appendingPathComponent("Libraries/libpaste_ffi.a").path])]),
        .target(name: "PasteMacCore", dependencies: ["PasteCoreBridge"], resources: [.process("Sounds")]),
        .executableTarget(name: "PasteApp", dependencies: ["PasteMacCore"]),
        .testTarget(name: "PasteMacCoreTests", dependencies: ["PasteMacCore", "PasteCoreBridge"])
    ]
)
