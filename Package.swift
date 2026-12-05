// swift-tools-version:6.2

// The native libraries cannot be a nested package: SwiftPM does not resolve a
// path dependency inside a package fetched from a URL.
//
// Every native library is built here or vendored, so nothing is fetched at
// resolve time. FFmpeg is built without its network stack, which keeps it
// LGPL-2.1-or-later with no GnuTLS. See Artifacts/FFmpeg.README.md.

import PackageDescription

let package = Package(
    name: "LagoonEngine",
    platforms: [.iOS(.v26), .tvOS(.v26)],
    products: [
        .library(
            name: "LagoonEngine",
            targets: ["LagoonEngine"]
        ),
    ],
    targets: [
        .target(
            name: "LagoonEngine",
            dependencies: [
                "_LagoonFFmpeg",
                "LagoonPixelOps",
                "Libavcodec", "Libavformat", "Libavutil", "Libswresample",
                "Libdav1d", "Libuavs3d", "lcms2", "Libdovi", "Libass",
            ],
            path: "Sources/LagoonEngine",
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v5),
            ]
        ),
        .testTarget(
            name: "LagoonEngineTests",
            dependencies: ["LagoonEngine"],
            path: "Tests/LagoonEngineTests",
            resources: [
                .copy("Fixtures/Attachments"),
                .copy("Fixtures/ClosedCaptions"),
                .copy("Fixtures/EAC3"),
                .copy("Fixtures/ExtendedChroma"),
                .copy("Fixtures/FilmGrain"),
                .copy("Fixtures/HDRSubtitles"),
                .copy("Fixtures/HLSResume"),
                .copy("Fixtures/HLSVideoFirst"),
                .copy("Fixtures/Interlaced"),
                .copy("Fixtures/LatePGS"),
                .copy("Fixtures/OutOfSpecDolbyVision"),
                .copy("Fixtures/PresentationOrder"),
                .copy("Fixtures/SeekLanding"),
                .copy("Fixtures/ShortPicture"),
                .copy("Fixtures/AAC"),
                .copy("Fixtures/AC3"),
                .copy("Fixtures/StaticHDRMetadata"),
                .copy("Fixtures/TextSubtitles"),
                .copy("Fixtures/UnindexedSeek"),
                .copy("Fixtures/UntaggedDolbyVision"),
            ],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v5),
            ]
        ),
        .target(
            name: "_LagoonFFmpeg",
            dependencies: [
                "LagoonPixelOps",
                "Libavcodec", "Libavformat", "Libavutil", "Libswresample",
                "Libdav1d", "Libuavs3d", "lcms2", "Libdovi",
            ],
            path: "Sources/_LagoonFFmpeg",
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("CoreMedia"),
                // libass finds system fonts through CoreText.
                .linkedFramework("CoreText"),
                .linkedFramework("Metal"),
                .linkedFramework("VideoToolbox"),
                .linkedLibrary("bz2"),
                .linkedLibrary("iconv"),
                .linkedLibrary("expat"),
                .linkedLibrary("resolv"),
                .linkedLibrary("xml2"),
                .linkedLibrary("z"),
                .linkedLibrary("c++"),
            ]
        ),
        .target(
            name: "LagoonPixelOps",
            path: "Sources/LagoonPixelOps",
            publicHeadersPath: "include",
            cSettings: [
                // Xcode 26 enables coverage for package targets even when the
                // app's Release config disables it, and these are per-pixel
                // hot loops.
                .unsafeFlags(
                    ["-fno-profile-instr-generate", "-fno-coverage-mapping"],
                    .when(configuration: .release)
                ),
            ]
        ),
        .binaryTarget(
            name: "Libavcodec",
            // Rebuild/provenance: scripts/build-ffmpeg.py.
            path: "Artifacts/Libavcodec.xcframework"
        ),
        .binaryTarget(
            name: "Libavformat",
            // Rebuild/provenance: scripts/build-ffmpeg.py.
            path: "Artifacts/Libavformat.xcframework"
        ),
        .binaryTarget(
            name: "Libavutil",
            // Rebuild/provenance: scripts/build-ffmpeg.py.
            path: "Artifacts/Libavutil.xcframework"
        ),
        .binaryTarget(
            name: "Libswresample",
            // Rebuild/provenance: scripts/build-ffmpeg.py.
            path: "Artifacts/Libswresample.xcframework"
        ),
        // dav1d 1.5.4, built by scripts/build-dav1d.sh with its assembly kept:
        // without it, 4K AV1 decodes below real time on Apple TV.
        .binaryTarget(
            name: "Libdav1d",
            path: "Artifacts/Libdav1d.xcframework"
        ),
        // libdovi (dovi_tool, MIT) rewrites a Dolby Vision profile 7 RPU as
        // profile 8.1. Its tvOS simulator slice is arm64 only. Provenance:
        // Artifacts/Libdovi.README.md.
        .binaryTarget(
            name: "Libdovi",
            path: "Artifacts/Libdovi.xcframework"
        ),
        .binaryTarget(
            name: "lcms2",
            // Little CMS 2.19.1, MIT. Rebuild/provenance: scripts/build-lcms2.sh.
            path: "Artifacts/lcms2.xcframework"
        ),
        // libass 0.17.5 with FreeType, FriBidi and HarfBuzz, for styled ASS/SSA
        // subtitles. One static archive per slice. Rebuild/provenance:
        // scripts/build-libass.sh and Artifacts/Libass.README.md.
        .binaryTarget(
            name: "Libass",
            path: "Artifacts/Libass.xcframework"
        ),
        .binaryTarget(
            name: "Libuavs3d",
            // uavs3d, BSD-3-Clause, at a pinned upstream commit.
            // Rebuild/provenance: scripts/build-uavs3d.sh.
            path: "Artifacts/Libuavs3d.xcframework"
        ),
    ]
)
