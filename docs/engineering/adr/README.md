# Architectural decision records

Use sequential `0001-short-name.md` etc. Each: status (proposed/accepted/superseded), date, context, constraints, alternatives, evidence/commands, decision, consequences, rollback, requirements affected. Owner product choices are confirmed; technical defaults are proposals. First decisions: deployment target/toolchain, canonical schema and recovery, HTTP backend, editor, local persistence, script isolation, dynamic gRPC, distribution. Do not mark accepted without actual feasibility evidence or explicit owner decision.

- [0006 Default collection location](0006-default-collection-location.md)
- [0007 Environments and Variables in a sheet](0007-environments-and-variables-sheet.md)
- [0008 Collection and environment export](0008-collection-and-environment-export.md) (proposed)
- [0009 Import](0009-import.md) (proposed)
