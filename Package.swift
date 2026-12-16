// swift-tools-version:6.0
import Foundation
import PackageDescription

/// Contacts and Calendars refuse a process without a usage description, and a command
/// line tool has no bundle to carry one: the Info.plist is linked into the binary.
func embeddedInfoPlist(_ name: String) -> [LinkerSetting] {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Support/\(name)").path
    return [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", path])]
}

let package = Package(
    name: "BackupTool",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "backuptool", targets: ["backuptool"]),
        .executable(name: "BackupToolApp", targets: ["BackupToolApp"]),
    ],
    targets: [
        .target(name: "BackupCore"),
        .executableTarget(name: "backuptool", dependencies: ["BackupCore"],
                          linkerSettings: embeddedInfoPlist("Info-cli.plist")),
        .executableTarget(name: "BackupToolApp", dependencies: ["BackupCore"],
                          linkerSettings: embeddedInfoPlist("Info-app.plist")),
        .testTarget(name: "BackupCoreTests", dependencies: ["BackupCore", "BackupToolApp", "backuptool"]),
    ],
    swiftLanguageModes: [.v5]
)
