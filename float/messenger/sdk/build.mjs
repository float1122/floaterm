// Builds the ESM module and a small IIFE bundle (global `FloatermMessenger`).
import { build } from "esbuild";

const common = {
  entryPoints: ["src/index.ts"],
  bundle: true,
  target: ["es2020"],
  legalComments: "none",
  logLevel: "info",
};

await build({ ...common, format: "esm", outfile: "dist/index.js" });
await build({ ...common, format: "esm", outfile: "dist/index.min.js", minify: true });
await build({
  ...common,
  format: "iife",
  globalName: "FloatermMessenger",
  outfile: "dist/messenger.iife.js",
  minify: true,
});
