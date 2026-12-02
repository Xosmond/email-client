// swift-tools-version: 6.2
// GatoKit: the shared engine of the Gato mail client.
//
//  - GatoCore: no network-protocol dependencies. Models, Store (GRDB + FTS5), MIME,
//    Sanitizer, Threading, Keychain, Relay protocol (HMAC + sealing) and client.
//    Linked by the app AND by the Notification Service Extension.
//  - GatoKit: GatoCore + IMAP. Transport (protocol, SwiftMail implementation),
//    Auth (app passwords, Outlook OAuth2 PKCE + XOAUTH2), SyncEngine, ActionQueue,
//    sample data. Linked by the app only. Re-exports GatoCore.
import PackageDescription

let package = Package(
    name: "GatoKit",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "GatoCore", targets: ["GatoCore"]),
        .library(name: "GatoKit", targets: ["GatoKit"]),
    ],
    dependencies: [
        // SwiftMail pins swift-nio-imap to a revision, so SwiftPM refuses it behind a
        // version requirement ("depends on an unstable-version package"). Pin the
        // commit of the 1.18.0 tag instead; bump deliberately.
        .package(url: "https://github.com/Cocoanetics/SwiftMail.git", revision: "3b09f6e7de8273c19fb5c8f296cd2bdecc55c99e"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/scinfu/SwiftSoup.git", from: "2.7.0"),
    ],
    targets: [
        .target(
            name: "GatoCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
            ]
        ),
        .target(
            name: "GatoKit",
            dependencies: [
                "GatoCore",
                .product(name: "SwiftMail", package: "SwiftMail"),
            ]
        ),
        .testTarget(
            name: "GatoCoreTests",
            dependencies: ["GatoCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "GatoKitTests",
            dependencies: ["GatoKit", .product(name: "SwiftMail", package: "SwiftMail")]
        ),
    ]
)
