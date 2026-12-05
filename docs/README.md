# Specification map

The PRD and competitive research are preserved from the earlier planning. The remaining files are a proposed engineering baseline, not owner-approved implementation decisions. Review technical assumptions against the installed macOS SDK and tests. IDs map to the PRD; new detailed rules refine rather than replace requirements.

| Area | File |
|---|---|
| Product | [PRD](product/prd.md), [principles](product/product-principles.md), [research](product/competitive-analysis.md), [glossary](product/glossary.md) |
| Local data | [Collections](specifications/collections.md), [environments](specifications/environments.md), [variables](specifications/variables.md), [import/export](specifications/import-export.md) |
| Execution | [HTTP](specifications/http.md), [authentication](specifications/authentication.md), [responses](specifications/responses.md) |
| Protocols | [GraphQL](specifications/graphql.md), [WebSocket](specifications/websocket.md), [SSE](specifications/sse.md), [gRPC](specifications/grpc.md) |
| Automation | [Scripting](specifications/scripting.md), [runner and CLI](specifications/collection-runner.md), [history](specifications/history.md) |
| UX | [Interaction specification](design/ux-specification.md), [design system](design/design-system.md), [shortcuts](design/keyboard-shortcuts.md), [accessibility](design/accessibility.md) |
| Engineering | [Architecture](engineering/architecture.md), [data model](engineering/data-model.md), [security](engineering/security.md), [testing](engineering/testing.md), [performance](engineering/performance.md), [distribution](engineering/distribution.md), [ADRs](engineering/adr/README.md) ([0001 toolchain](engineering/adr/0001-toolchain-and-project-structure.md), [0002 storage](engineering/adr/0002-collection-storage-format.md), [0003 HTTP](engineering/adr/0003-http-transport.md), [0004 variables and secrets](engineering/adr/0004-variables-secrets-and-local-state.md), [0005 watching, recovery and sessions](engineering/adr/0005-watching-recovery-and-sessions.md)) |
| Execution tracking | [Implementation plan](implementation-plan.md), [progress](engineering/progress.md) |
