// swift-tools-version:5.9
// VeloDive: a small native voice agent for macOS (10.15+, Intel and Apple silicon).
// Builds with the Command Line Tools only (no Xcode). See scripts/build.sh for the
// universal app bundle. Swift 5 language mode, no Swift concurrency (async/await):
// the Intel slice is linked with -runtime-compatibility-version none for macOS 10.15.
import PackageDescription

// ScreenCaptureKit only exists on macOS 12.3+, so it must be weak-linked.
let weakSCK: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "ScreenCaptureKit"]),
]

let package = Package(
    name: "VeloDive",
    platforms: [.macOS(.v10_15)],
    products: [
        .executable(name: "VeloDive", targets: ["VeloDive"]),
        .executable(name: "velodive-cli", targets: ["velodive-cli"]),
    ],
    targets: [
        // C header of transcribe.cpp v0.6.0 plus a dlopen/dlsym shim. Nothing links
        // libtranscribe at build time: the engine is loaded at run time from
        // VeloDive.app/Contents/Frameworks so the app still starts when it can't load.
        .target(name: "CTranscribe", path: "Sources/CTranscribe"),

        // Shared contract: types, protocols, settings, logging, paths. Owned by the lead.
        .target(
            name: "VeloDiveShared",
            linkerSettings: [.linkedFramework("ApplicationServices"), .linkedFramework("AppKit")]
        ),

        // Voice: mic capture, model detection, downloads, transcribe.cpp + Apple Speech engines.
        .target(
            name: "VeloDiveSpeech",
            dependencies: ["VeloDiveShared", "CTranscribe"],
            linkerSettings: [
                .linkedFramework("AVFoundation"), .linkedFramework("Speech"),
                .linkedFramework("Accelerate"), .linkedFramework("CoreAudio"),
            ]
        ),

        // Files: every file name on the Mac in one list kept up to date, and the text inside files.
        .target(
            name: "VeloDiveFiles",
            dependencies: ["VeloDiveShared"],
            linkerSettings: [.linkedFramework("CoreServices"), .linkedFramework("Quartz"), .linkedFramework("Vision")]
        ),

        // Brain: local LLM detection + clients, instant commands, planner loop, safety rules.
        .target(name: "VeloDiveBrain", dependencies: ["VeloDiveShared", "VeloDiveFiles"]),

        // Eyes and hands: accessibility reader, screenshots, executor, input guard, permissions.
        .target(
            name: "VeloDiveControl",
            dependencies: ["VeloDiveShared"],
            linkerSettings: [
                .linkedFramework("ApplicationServices"), .linkedFramework("AppKit"),
                .linkedFramework("Carbon"), .linkedFramework("CoreAudio"),
                .linkedFramework("AVFoundation"), .linkedFramework("IOKit"), .linkedFramework("Speech"),
            ] + weakSCK
        ),

        // App UI and controller. Depends only on the shared contract (protocols), so it
        // compiles on its own; the executable below wires in the real modules.
        .target(
            name: "VeloDiveApp",
            dependencies: ["VeloDiveShared"],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("Carbon")]
        ),

        .executableTarget(
            name: "VeloDive",
            dependencies: ["VeloDiveShared", "VeloDiveSpeech", "VeloDiveFiles", "VeloDiveBrain", "VeloDiveControl", "VeloDiveApp"]
        ),
        .executableTarget(
            name: "velodive-cli",
            dependencies: ["VeloDiveShared", "VeloDiveSpeech", "VeloDiveFiles", "VeloDiveBrain", "VeloDiveControl"]
        ),
    ]
)
