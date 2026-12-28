// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "wt-gc",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "wt-gc", targets: ["WtGc"])
  ],
  targets: [
    .executableTarget(name: "WtGc"),
    .testTarget(name: "WtGcTests", dependencies: ["WtGc"]),
  ]
)
