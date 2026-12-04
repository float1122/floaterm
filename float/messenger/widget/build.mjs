// Builds dist/: widget.js (loader), panel.js + panel.html + panel.css (iframe app).
import { build } from "esbuild";
import { copyFile, mkdir } from "node:fs/promises";

const common = { bundle: true, format: "iife", target: ["es2020"], minify: true, legalComments: "none", logLevel: "info" };

await mkdir("dist", { recursive: true });
await build({ ...common, entryPoints: ["src/widget.ts"], outfile: "dist/widget.js" });
await build({ ...common, entryPoints: ["src/panel/entry.ts"], outfile: "dist/panel.js" });
await copyFile("static/panel.html", "dist/panel.html");
await copyFile("static/panel.css", "dist/panel.css");
