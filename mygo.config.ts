import { defineConfig } from "mygo-cli";

export default defineConfig({
  name: "Tavo",
  identifier: "dev.tavo.Tavo",
  version: "0.1.0",
  license: "Apache-2.0",
  // `mygo dev` runs devCommand and loads devUrl; `mygo build` runs buildCommand and embeds frontendDist.
  devUrl: "http://localhost:5173",
  devCommand: "bun run dev:web",
  buildCommand: "bun run build:web",
  frontendDist: "dist",
  bindings: "src/mygo.ts",
  out: "build",
  // The Go 1.27 runtime needs macOS 13 (measured in Phase 0).
  macos: { minimumSystemVersion: "13.0" },
  linux: { comment: "A local-first API client", categories: ["Development"] },
});
