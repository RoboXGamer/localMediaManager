import solid from "@solidjs/vite-plugin";
import { defineConfig } from "vite";

export default defineConfig({
  base: "./",
  plugins: [solid()],
  optimizeDeps: { exclude: ["@ui-sdk/core"] },
  // Keep the renderer and the compiler output on the same pnpm-linked signal runtime.
  resolve: { preserveSymlinks: true, dedupe: ["solid-js", "@solidjs/web", "@solidjs/signals"] },
  build: { target: "es2022" },
});
