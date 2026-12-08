// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "OpenInbox",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "OpenInbox")]
)
