// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "ReaderCore",
  defaultLocalization: "en",
  platforms: [.iOS(.v17), .macOS(.v14)],
  products: [
    .library(name: "ReaderCore", targets: ["ReaderCore"])
  ],
  targets: [
    .target(name: "ReaderCore", resources: [.process("Resources")]),
    .testTarget(name: "ReaderCoreTests", dependencies: ["ReaderCore"]),
  ]
)
