// swift-tools-version: 5.10
// Clicky's engine, ClickyEngine: develops photos with any recipe (RECIPES.md), and knows no look of its own. The iOS
// app (Clicky.xcodeproj) links it as a library; the Mac tool (Tools/clicky) develops photos with it exactly as the
// app does. Its GPU code (Engine/Shaders) ships with it, compiled together with each recipe at run time.
import PackageDescription

let package = Package(
    name: "Clicky",
    platforms: [.macOS("15.0"), .iOS("18.0")],
    products: [
        .library(name: "ClickyEngine", targets: ["ClickyEngine"]),
        .executable(name: "clicky", targets: ["clicky"]),
    ],
    targets: [
        // Optimized in Debug builds too, like the app's own code: Xcode builds a package's Debug configuration
        // unoptimized whatever the app's settings say, and a 48 MP develop then takes 90 s on the iPhone instead of 4.
        .target(name: "ClickyEngine", path: "Engine", resources: [.copy("Shaders")],
                swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .executableTarget(name: "clicky", dependencies: ["ClickyEngine"], path: "Tools/clicky"),
    ]
)
