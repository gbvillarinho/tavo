# 0001 — Toolchain, deployment target and project structure

Status: accepted for the package; the Xcode project is proposed (not yet opened by Xcode). Date: 2026-12-04. Requirements: all; NFR native/arm64.

## Context

The build machine is an Apple M2 Pro running macOS 26.5.2 (25F84). It has Command Line Tools 26.6 (Swift 6.3.3; SDKs 26.5 and 15.4) and no Xcode, so `xcodebuild`, XCTest/XCUITest, `actool` and Instruments are missing. `Testing.framework` ships with the CLT. The owner confirmed macOS 15 as the minimum and will install Xcode. The architecture proposed six modules: App, Core, Storage, Transport, Interchange and ScriptHost.

## Decision

- **Language and target:** Swift 6 language mode, `.macOS(.v15)`, arm64 only.
- **`TavoKit/` is one local SwiftPM package** (tools 6.2):
  - library `TavoKit`, Foundation-only: model, storage, HTTP execution;
  - executable target `TavoCLI`, product `tavo`;
  - library `TavoTestSupport`: capture server, temporary directories, a synthetic TLS identity;
  - test targets `TavoKitTests` and `TavoCLITests`.

  It has one dependency, swift-argument-parser, pinned `exact: "1.8.2"` (Apple, Apache-2.0, no transitive dependencies or network use). `Package.resolved` is kept in version control.
- **Core, Storage and Transport stay inside the one `TavoKit` library** until a real boundary appears: a dependency that would slow unrelated builds (gRPC/NIO), a security boundary (the script XPC helper), or a size problem.
- **The app is an Xcode target** in `Tavo.xcodeproj`. SwiftPM cannot build an app bundle with an embedded XPC helper; the script host needs one.
  - The project uses synchronized folders: `App/` and `AppTests/`.
  - The app depends on the local package.
  - Build settings: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` plus `SWIFT_APPROACHABLE_CONCURRENCY` for the app; plain Swift 6 isolation for `TavoKit`, so file and network work can't land on the main actor by default.
  - Signing: hardened runtime, "Sign to Run Locally".
  - Bundle id: `dev.tavo.Tavo`, a placeholder that the owner confirms before Keychain work (M2).
- **Naming:** the app is `Tavo` and the CLI target `TavoCLI` (product `tavo`), because `Tavo` and `tavo` collide in `.build/` on case-insensitive APFS.
- **No `@Entry`:** focused-value keys are written by hand because the `@Entry` macro plugin ships only with Xcode, and the app sources also compile under the CLT.

## Alternatives

- **One package per proposed module:** rejected for now. Every boundary would have to be public API with no current benefit.
- **A SwiftPM executable app:** rejected, because it can't embed the XPC helper and its bundle and Info.plist handling is limited.
- **xcodegen or tuist:** rejected as an extra tool to install. The hand-written project is small because synchronized folders list no files.

## Evidence and commands

With the CLT, SwiftPM passes `-I` instead of `-F` for `Testing.framework`, so tests need explicit flags:

```sh
D=/Library/Developer/CommandLineTools/Library/Developer
cd TavoKit && swift test -Xswiftc -F -Xswiftc $D/Frameworks \
  -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib
swift build -c release --product tavo && lipo -archs .build/release/tavo   # arm64
```

With Xcode installed, plain `swift test` is expected to work, and the app is built with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Tavo.xcodeproj -scheme Tavo -destination 'platform=macOS,arch=arm64' test`. That has not been run yet.

`Tavo.xcodeproj` passes `plutil -lint`, and every object id resolves. Whether Xcode accepts it is unverified. Until then, the app is checked by compiling `App/` with `swiftc` against the package's build products (same isolation flags) and by running `AppTests/` in a throwaway SwiftPM harness. Results are in progress.md.

## Consequences and rollback

Splitting a target out of `TavoKit` later is mechanical: move files and add `public` where needed. If Xcode rejects the hand-written project, recreate it with Xcode's template using the same settings; the sources don't depend on project details.
