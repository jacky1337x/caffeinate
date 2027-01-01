import { defineConfig } from "vite-plus";
export default defineConfig({
  test: { environment: "node", exclude: ["**/node_modules/**", "**/*.worker.test.ts"] },
});
