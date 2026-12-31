import { copyFileSync, existsSync, readdirSync } from "node:fs";
import { join, resolve } from "node:path";

// build.copy stages files under Resources/app. The native clients belong next
// to main.exe, so stage them after the native build, before archive creation.
const buildDir = process.env.ELECTROBUN_BUILD_DIR;
if (!buildDir) throw new Error("Missing ELECTROBUN_BUILD_DIR in packaging hook.");
const candidates = readdirSync(buildDir, { withFileTypes: true })
  .filter(entry => entry.isDirectory() && !entry.name.startsWith("."))
  .map(entry => join(buildDir, entry.name))
  .filter(root => existsSync(join(root, "bin", "main.exe")) && existsSync(join(root, "Resources", "version.json")));
if (candidates.length !== 1) throw new Error(`Expected one native app in ${buildDir}; found ${candidates.length}.`);
for (const file of ["lmm.exe", "lmm-engine.exe"]) {
  copyFileSync(resolve("build", "automation", "bin", file), join(candidates[0], "bin", file));
}
