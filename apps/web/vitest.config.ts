import { defineConfig } from "vitest/config";
import path from "node:path";

export default defineConfig({
  test: {
    environment: "node",
    include: ["__tests__/**/*.test.ts"],
    globals: false,
  },
  resolve: {
    alias: {
      "@": path.resolve(__dirname),
      "@netlodge/shared": path.resolve(__dirname, "../../packages/shared/src/index.ts"),
    },
  },
});
