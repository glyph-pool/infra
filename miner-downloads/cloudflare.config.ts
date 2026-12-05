import { defineConfig } from "cf/config";

export default defineConfig({
  worker: {
    name: "miner-downloads",
    compatibilityDate: "2026-12-01",
    entrypoint: "./src/index.ts",
    observability: { enabled: true },
    domains: ["miner.glyphq.org"],
  },
});
