// swift-tools-version:5.9
import PackageDescription

// SwipeCore and SwipeKeyboardUI are shared by the macOS demo and the future
// iOS keyboard extension. Only SwipeDemoMac is macOS-specific.
let package = Package(
    name: "SwipeKeyboard",
    defaultLocalization: "en",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "SwipeCore", targets: ["SwipeCore"]),
        .library(name: "SwipeKeyboardUI", targets: ["SwipeKeyboardUI"]),
        .library(name: "VoiceBridge", targets: ["VoiceBridge"]),
        .library(name: "SwipeLM", targets: ["SwipeLM"]),
        .executable(name: "SwipeDemoMac", targets: ["SwipeDemoMac"]),
        .executable(name: "swipe-eval", targets: ["swipe-eval"]),
    ],
    targets: [
        .target(name: "SwipeCore", resources: [
            .copy("Resources/ru_words.txt"), .copy("Resources/ru_dawg.bin"),
            .copy("Resources/ru_freq.bin"), .copy("Resources/ru_charlm.bin"),
            .copy("Resources/en_words.txt"), .copy("Resources/en_dawg.bin"),
            .copy("Resources/en_freq.bin"), .copy("Resources/en_charlm.bin"),
            .copy("Resources/en_variants.txt"), .copy("Resources/ru_variants.txt"),
        ]),
        // Optional on-device context model (Core ML); model files are installed separately.
        .target(name: "SwipeLM", dependencies: ["SwipeCore"]),
        // Keyboard <-> container app channel for voice input (iOS).
        .target(name: "VoiceBridge"),
        .target(name: "SwipeKeyboardUI", dependencies: ["SwipeCore"], resources: [.process("Resources")]),
        .executableTarget(name: "SwipeDemoMac", dependencies: ["SwipeCore", "SwipeKeyboardUI", "SwipeLM"]),
        .executableTarget(name: "swipe-eval", dependencies: ["SwipeCore", "SwipeLM"]),
        .testTarget(name: "SwipeCoreTests", dependencies: ["SwipeCore", "SwipeKeyboardUI"]),
    ]
)
