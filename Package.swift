// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "exact-view",
    platforms: [.macOS(.v15)],
    targets: [
        // Packet layouts only. No I/O, so every byte offset can be tested.
        .target(name: "SM768Protocol"),
        .target(
            name: "SM768USB",
            dependencies: ["SM768Protocol"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("IOUSBHost"), .linkedFramework("IOKit")]
        ),
        .target(name: "CVirtualDisplay", linkerSettings: [.linkedFramework("CoreGraphics")]),
        .target(name: "CDisplayStream", linkerSettings: [.linkedFramework("CoreVideo"), .linkedFramework("IOSurface")]),
        // Virtual display, capture, change detection and sending.
        .target(
            name: "DisplayCore",
            dependencies: ["CDisplayStream", "CVirtualDisplay", "SM768Protocol", "SM768USB"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("CoreVideo")]
        ),
        .executableTarget(
            name: "ExactView",
            dependencies: ["DisplayCore", "SM768Protocol", "SM768USB"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
        .executableTarget(
            name: "sm768-probe",
            dependencies: ["SM768Protocol", "SM768USB"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "SM768ProtocolTests", dependencies: ["SM768Protocol"]),
        .testTarget(name: "DisplayCoreTests", dependencies: ["DisplayCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
