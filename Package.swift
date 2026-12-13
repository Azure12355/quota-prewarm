// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "QuotaPrewarm",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "QuotaPrewarm",
            path: "Sources/QuotaPrewarm"
        )
    ]
)
