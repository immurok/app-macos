// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "immurokApp",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "ApprovalKit", path: "ApprovalKit"),
        .target(
            name: "FirmwareUpdateKit",
            path: "FirmwareUpdateKit"
        ),
        .target(
            name: "AuthInjectionKit",
            path: "AuthInjectionKit"
        ),
        .executableTarget(
            name: "immurokApp",
            dependencies: ["FirmwareUpdateKit", "AuthInjectionKit", "ApprovalKit"],
            path: "Sources"
        ),
        .executableTarget(
            name: "imk",
            dependencies: ["ApprovalKit"],
            path: "CLISources"
        ),
        .testTarget(
            name: "ImkTests",
            dependencies: ["imk"],
            path: "Tests/ImkTests"
        ),
        .testTarget(
            name: "ApprovalTests",
            dependencies: ["immurokApp"],
            path: "Tests/ApprovalTests"
        ),
        .testTarget(
            name: "FirmwareUpdateKitTests",
            dependencies: ["FirmwareUpdateKit"],
            path: "Tests/FirmwareUpdateKitTests"
        ),
        .testTarget(
            name: "AuthInjectionKitTests",
            dependencies: ["AuthInjectionKit"],
            path: "Tests/AuthInjectionKitTests"
        ),
        .testTarget(
            name: "LocalizationTests",
            dependencies: ["immurokApp"],
            path: "Tests/LocalizationTests"
        ),
        .testTarget(
            name: "PamMacTests",
            dependencies: ["immurokApp"],
            path: "Tests/PamMacTests"
        ),
        .testTarget(
            name: "EnrollBroadcastTests",
            dependencies: ["immurokApp"],
            path: "Tests/EnrollBroadcastTests"
        ),
        .testTarget(
            name: "AppDefaultsTests",
            dependencies: ["immurokApp"],
            path: "Tests/AppDefaultsTests"
        ),
        .testTarget(
            name: "SSHConfigTests",
            dependencies: ["immurokApp"],
            path: "Tests/SSHConfigTests"
        )
    ]
)
