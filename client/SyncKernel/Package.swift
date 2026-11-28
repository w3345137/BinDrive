// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BinDriveSyncKernel",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BinDriveSyncKernel", targets: ["BinDriveSyncKernel"]),
        .executable(name: "bindrive-sync-plan", targets: ["SyncPlanCLI"])
    ],
    targets: [
        .target(name: "BinDriveSyncKernel", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "SyncPlanCLI", dependencies: ["BinDriveSyncKernel"]),
        .testTarget(name: "BinDriveSyncKernelTests", dependencies: ["BinDriveSyncKernel"])
    ]
)
