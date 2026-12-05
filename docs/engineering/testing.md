# Test strategy

Use Swift Testing/XCTest as appropriate, local deterministic fixture servers, fake clock/RNG, temporary directories and dedicated test Keychain identities. Never use production endpoints or real credentials. Unit: variable precedence/escaping, auth, codecs, parser, schema, order, errors. Golden: every import/export format/version and code generation with documented lossy projections. Integration: HTTP/2, redirects, cookies, TLS/mTLS, OAuth mock, uploads/downloads, streaming and protocol servers; actual received request capture to compare observable fields. gRPC all four RPC shapes and reflection. Fault injection: crash at each storage journal step, disk full, permission loss, external edit, malformed file, Keychain unavailable, cancellation and timeout. Adversarial: giant single lines, deep JSON, zip traversal, HTML remote load, untrusted scripts, infinite loop, memory abuse, secret fixtures. GUI tests: scratch send, import, variables inline, environment switch, tabs restore, conflicts, accessibility, shortcuts; manual native review on Mac. CLI: parity, exit codes, signals, CI redaction. No mock-only proof of networking or persistence.

Day to day, without Xcode, from the repository root:

```sh
make run     # build build/Tavo.app (ad-hoc signed, bundle id dev.tavo.local) and open it
make watch   # open it, then rebuild and reopen on every saved change in App/, AppTests/ or TavoKit/Sources/
make test    # TavoKit tests, then AppTests
make clean   # remove build/
```

`DATA=<folder>` (for example `make watch DATA=build/data`) runs the app on that folder instead of `~/Library/Application Support/Tavo`. `scripts/dev.sh` builds through a SwiftPM package generated in `build/dev` (gitignored) with the app target's isolation settings, so rebuilds are incremental (about 2 s after an edit, about 50 s the first time). It reopens the app rather than hot-reloading it: SwiftUI Previews and code injection need Xcode.

Commands as of Milestone 1. With Command Line Tools only, Swift Testing needs explicit framework flags ([ADR 0001](adr/0001-toolchain-and-project-structure.md)):

```sh
D=/Library/Developer/CommandLineTools/Library/Developer
cd TavoKit && swift test -Xswiftc -F -Xswiftc $D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib
```

`AppTests/` is the hosted Swift Testing target of `Tavo.xcodeproj`. Its ATS tests run only inside Tavo.app. UI tests (XCUITest) and performance measurements need Xcode.

Since M2:
- **App tests:** use `TestSandbox.model()`, which gives a private support directory and an in-memory Keychain (`InMemorySecrets`, which can be made to fail), so tests never touch the user's Keychain or settings.
- **CLI tests:** set `TAVO_SUPPORT_DIRECTORY` per run.
- **Real login-keychain tests** (`KeychainIntegrationTests`, unique service per test) run only with `TAVO_KEYCHAIN_TESTS=1`, since they need a GUI login session; run them separately:

  ```sh
  TAVO_KEYCHAIN_TESTS=1 swift test --filter KeychainIntegrationTests <flags>
  ```

Maintain requirement traceability with PRD IDs, test IDs, commands and status in progress file or generated report. Use a named arm64 test machine, OS and Xcode version; run core tests and app build on each relevant change. Run full suite and manual privacy/accessibility/performance checks before distribution. Regression tests for every confirmed data loss/security issue. CI can run on local Mac or approved macOS runner; no new hosted dependency by default. Report unrun tests as unverified, never pass by omission.
