// swift-tools-version:5.9
// Package chỉ dùng để chạy unit test cho lõi proxy trên macOS:  swift test
// (App iOS được build bằng Xcode từ project.yml – không dùng file này.)
import PackageDescription

let package = Package(
    name: "ProxyCore",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "ProxyCore", targets: ["ProxyCore"])
    ],
    targets: [
        .target(name: "ProxyCore", path: "Shared/ProxyCore"),
        .testTarget(name: "ProxyCoreTests", dependencies: ["ProxyCore"], path: "Tests/ProxyCoreTests")
    ]
)
