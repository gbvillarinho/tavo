# Tavo

A native, local-first API client for macOS. Your requests, your machine, your data.

Tavo targets Apple Silicon and supports HTTP/REST, GraphQL, WebSocket, SSE and gRPC. No account, telemetry or proprietary backend. Collections are human-readable and Git-friendly. The UI is English and follows native macOS conventions.

Status: Milestone 1 in progress. The core package (`TavoKit`), the `tavo` CLI and the temporary native app are implemented; the package and CLI tests pass with the Command Line Tools. The app has not yet been built with Xcode. See [progress](docs/engineering/progress.md) for evidence and what is unverified.

## Install

There is no signed download yet. You build an optimized copy of Tavo from source on your Mac: about two minutes the first time, no Xcode needed.

**Requirements**

- A Mac with Apple Silicon (M1 or later) and macOS 15 Sequoia or later.
- The Command Line Tools: `xcode-select --install` (skip it if `swift --version` already works).
- Git.

### Option 1: let your coding agent do it

Paste this prompt into the coding agent you use (Claude Code, Codex, OpenCode, Cursor or any agent that can run terminal commands):

```text
Install the Tavo API client on this Mac from source: clone https://github.com/gbvillarinho/tavo.git into ~/Developer/tavo (or pull the latest main if it's already there), then run `make release` in that folder, which compiles the optimized app with the Command Line Tools only (no Xcode) into build/release/Tavo.app (not `make build`, which is the slower development copy), and copy that app to /Applications/Tavo.app, replacing an older copy only after quitting it. Before starting, check that this is an Apple Silicon Mac on macOS 15 or later and that `swift --version` works; if the Command Line Tools are missing, run `xcode-select --install`, tell me to finish the installer window and wait for me. Don't install Homebrew or anything else, don't use sudo unless copying to /Applications needs it (ask me first), don't change any system security setting and don't touch ~/Library/Application Support/Tavo, which holds my data. Take the time you need: if the build fails, read the error, fix only what is about my environment (never edit Tavo's code) and try again, and stop and explain if you can't. At the end, confirm it worked: `lipo -archs /Applications/Tavo.app/Contents/MacOS/Tavo` prints arm64, `plutil -extract CFBundleName raw /Applications/Tavo.app/Contents/Info.plist` prints Tavo (not "Tavo (dev)"), `codesign --verify /Applications/Tavo.app` passes, then open it with `open /Applications/Tavo.app` and check the process is running. Tell me what you ran, where the app is, and anything you couldn't verify.
```

The agent shows you each command before running it, depending on how you set it up.

### Option 2: by hand

```sh
git clone https://github.com/gbvillarinho/tavo.git ~/Developer/tavo
cd ~/Developer/tavo
make release                    # optimized build → build/release/Tavo.app
cp -R build/release/Tavo.app /Applications/
open /Applications/Tavo.app
```

The app is built and signed on your own Mac (ad-hoc signature), so macOS opens it without a download warning. `make build` makes the unoptimized development copy instead ("Tavo (dev)" in `build/Tavo.app`); use `make release` to install.

### Command-line tool (optional)

```sh
cd ~/Developer/tavo/TavoKit
swift build -c release --product tavo
mkdir -p ~/.local/bin && cp .build/release/tavo ~/.local/bin/   # make sure ~/.local/bin is on your PATH
tavo --help
```

### Update

```sh
cd ~/Developer/tavo && git pull && make release
```

Quit Tavo, then copy `build/release/Tavo.app` to `/Applications` again (or paste the prompt above to your agent again). Your collections and settings are kept.

### Uninstall

Delete `/Applications/Tavo.app` (and `~/.local/bin/tavo` if you installed it). Tavo's local settings are in `~/Library/Application Support/Tavo`; secret values are in your login Keychain under the service "Tavo". Your collection folders are yours and are never removed.

## Development

`make run` builds and opens the development copy, `make watch` rebuilds on every change, `make test` runs the TavoKit and app tests. `DATA=<folder>` runs the app on a separate data folder. See `make help`.

## Documentation

- [Product requirements](docs/product/prd.md)
- [Competitive analysis](docs/product/competitive-analysis.md)
- [Product principles](docs/product/product-principles.md)
- [Documentation index](docs/README.md)
- [Implementation plan](docs/implementation-plan.md)
- [Agent instructions](AGENTS.md)
- [Initial Claude Code prompt](START-HERE.md)

The entire PRD is the delivery scope, not an MVP. Technical defaults in the downstream documents are proposals to validate on the target Mac; owner decisions and unresolved distribution choices are distinguished from these defaults.

## License

Tavo is licensed under the [Apache License 2.0](LICENSE). Copyright 2026 Gabriel Villarinho.
