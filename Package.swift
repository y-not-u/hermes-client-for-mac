// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "HermesMac", defaultLocalization: "en", platforms: [.macOS(.v14)], products: [.executable(name: "HermesMac", targets: ["HermesMac"])], targets: [.executableTarget(name: "HermesMac", path: "HermesMac", exclude: ["Info.plist", "SelfSigned.entitlements", "Assets.xcassets", "Resources/en.lproj", "Resources/zh-Hans.lproj"], resources: [.copy("Resources/BotScreen")]), .testTarget(name: "HermesMacTests", dependencies: ["HermesMac"], path: "Tests/HermesMacTests")])
