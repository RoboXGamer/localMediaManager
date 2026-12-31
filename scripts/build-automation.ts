import { spawnSync } from "node:child_process";

const result = spawnSync("powershell", ["-NoProfile", "-File", "scripts/build-automation.ps1"], {
  stdio: "inherit",
  windowsHide: true,
});
if (result.error) throw result.error;
if (result.status !== 0) throw new Error(`Automation build failed (${result.status}).`);
