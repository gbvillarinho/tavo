# Tavo

A native, local-first API client for macOS. Your requests, your machine, your data.

Tavo targets Apple Silicon and supports HTTP/REST, GraphQL, WebSocket, SSE and gRPC. No account, telemetry or proprietary backend. Collections are human-readable and Git-friendly. The UI is English and follows native macOS conventions.

Status: Milestone 1 in progress. The core package (`TavoKit`), the `tavo` CLI and the temporary native app are implemented; the package and CLI tests pass with the Command Line Tools. The app has not yet been built with Xcode. See [progress](docs/engineering/progress.md) for evidence and what is unverified.

- [Product requirements](docs/product/prd.md)
- [Competitive analysis](docs/product/competitive-analysis.md)
- [Product principles](docs/product/product-principles.md)
- [Documentation index](docs/README.md)
- [Implementation plan](docs/implementation-plan.md)
- [Agent instructions](AGENTS.md)
- [Initial Claude Code prompt](START-HERE.md)

The entire PRD is the delivery scope, not an MVP. Technical defaults in the downstream documents are proposals to validate on the target Mac; owner decisions and unresolved distribution choices are distinguished from these defaults.
