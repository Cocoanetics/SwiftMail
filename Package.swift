// swift-tools-version:5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

// The CLI demos are only built where their dependencies actually compile —
// Apple platforms and Linux — and are dropped from the Windows and Android
// cross-builds:
//   • Windows: swift-dotenv does an unguarded `import Darwin` (no Windows
//     support). The manifest runs on the Windows host here, so `os(Windows)`
//     detects it.
//   • Android: ArgumentParser hits a spurious explicit-module dependency cycle.
//     The skiptools/swift-android-action toolchain sets TARGET_OS_ANDROID=1
//     (the manifest itself runs on the Linux host, so os() can't see Android).
// The SwiftMail library and its tests depend on neither, so they are unaffected.
#if os(Windows)
let buildCLIDemos = false
#else
let buildCLIDemos = Context.environment["TARGET_OS_ANDROID"] == nil
#endif

let package = Package(
    name: "SwiftMail",
    platforms: [
		// The swift-nio-imap revision below declares macOS 15 / iOS 18 / tvOS 18 /
		// watchOS 11 / visionOS 2, which sets these floors (SwiftCross alone needs
		// only iOS 15 / tvOS 15 / watchOS 8).
		.macOS("15.0"),
		.iOS("18.0"),
		.tvOS("18.0"),
		.watchOS("11.0"),
		.visionOS("2.0"),
		.macCatalyst("18.0")
    ],
    products: [
        .library(
            name: "SwiftMail",
            targets: ["SwiftMail"])
    ] + (buildCLIDemos ? [
        .executable(
            name: "SwiftIMAPCLI",
            targets: ["SwiftIMAPCLI"]),
        .executable(
            name: "SwiftSMTPCLI",
            targets: ["SwiftSMTPCLI"])
    ] : []),
    dependencies: [
        .package(url: "https://github.com/thebarndog/swift-dotenv", from: "2.1.0"),
		// 1.11.0 introduced LogEvent, which the demo log handlers implement.
		.package(url: "https://github.com/apple/swift-log.git", from: "1.11.0"),
        // Cross-platform Foundation compatibility shims (UTType, charset/IANA
        // encoding, ProcessInfo.localIPAddress).
        .package(url: "https://github.com/Cocoanetics/SwiftCross", from: "1.2.0"),
        // 2.101.3 includes apple/swift-nio#3433, which fixes NIO/NIOPosix
        // compilation with Swift 6.3 and the current Windows SDK.
        .package(url: "https://github.com/apple/swift-nio", from: "2.101.3"),
        // Pinned to main past 0.4.0 for apple/swift-nio-imap#849, which lets
        // IMAPClientHandler take a maximumBufferSize. 0.4.0 hardcodes it at 8 KiB,
        // so any single response line longer than that, such as the BODYSTRUCTURE
        // of a message with dozens of attachments, fails with PayloadTooLargeError.
        // Return to a version requirement once a release includes #849.
        .package(url: "https://github.com/apple/swift-nio-imap", revision: "14ad3887dab9ca5aba38ee0ace18fddf40e9491f"),
        // 2.37.1 includes the Windows-SDK BoringSSL header workarounds from
        // apple/swift-nio-ssl#585, scoped to the CNIOBoringSSL target. Full
        // NIOSSL Windows support remains blocked on apple/swift-nio-ssl#567.
        .package(url: "https://github.com/apple/swift-nio-ssl", from: "2.37.1"),
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.0.0"),
        // swift-testing releases track toolchain versions: 6.3.2's manifest is
        // swift-tools-version 6.2, so every platform that compiles the test
        // targets needs Swift 6.2+. CI builds every platform with Swift 6.4 (Xcode 27.1 on
        // macOS/iOS).
        .package(url: "https://github.com/apple/swift-testing", exact: "6.3.2"),
        // No DocC plugin dependency: Swift Package Index injects it when building
        // the hosted docs (.spi.yml), and Xcode's Build Documentation has DocC
        // built in — declaring it would only tax consumers with extra clones.
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0")
    ],
    targets: [
        .target(
            name: "SwiftMail",
            dependencies: [
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOIMAP", package: "swift-nio-imap"),
                .product(name: "OrderedCollections", package: "swift-collections"),
                .product(name: "SwiftCross", package: "SwiftCross")
            ]
        )
    ] + (buildCLIDemos ? [
        .executableTarget(
            name: "SwiftIMAPCLI",
            dependencies: [
                "SwiftMail",
                .product(name: "SwiftDotenv", package: "swift-dotenv"),
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ],
			path: "Demos/SwiftIMAPCLI"
        ),
        .executableTarget(
            name: "SwiftSMTPCLI",
            dependencies: [
                "SwiftMail",
                .product(name: "SwiftDotenv", package: "swift-dotenv")
            ],
			path: "Demos/SwiftSMTPCLI"
        )
    ] : []) + [
        .testTarget(
            name: "SwiftIMAPTests",
            dependencies: [
                "SwiftMail",
                .product(name: "Testing", package: "swift-testing"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOIMAP", package: "swift-nio-imap"),
                .product(name: "Logging", package: "swift-log")
            ],
            // Not "Resources": iOS bundles are shallow, and a top-level
            // Resources/ folder makes codesign treat the test bundle as a
            // malformed macOS-style bundle ("bundle format unrecognized").
            resources: [
                .copy("Fixtures")
            ]
        ),
        .testTarget(
            name: "SwiftSMTPTests",
            dependencies: [
                "SwiftMail",
                .product(name: "Testing", package: "swift-testing"),
                .product(name: "NIOEmbedded", package: "swift-nio")
            ]
        ),
        .testTarget(
            name: "SwiftMailCoreTests",
            dependencies: [
                "SwiftMail",
                .product(name: "Testing", package: "swift-testing")
            ]
        )
    ]
)
