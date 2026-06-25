import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const restartDelayMs = Number(process.env.LOCAL_SERVER_RESTART_DELAY_MS || 5000);

function loadEnvFile() {
  const envPath = path.join(repoRoot, ".env");
  if (!fs.existsSync(envPath)) return {};

  const env = {};
  for (const line of fs.readFileSync(envPath, "utf8").split(/\r?\n/)) {
    if (!line || /^\s*#/.test(line) || !line.includes("=")) continue;
    const [name, ...rest] = line.split("=");
    env[name.trim()] = rest.join("=").trim();
  }
  return env;
}

function startServer() {
  const child = spawn(process.execPath, ["src/server.js"], {
    cwd: repoRoot,
    env: { ...process.env, ...loadEnvFile() },
    stdio: "inherit",
    windowsHide: true
  });

  child.on("exit", (code, signal) => {
    const reason = signal ? `signal ${signal}` : `code ${code}`;
    console.log(`Local server exited with ${reason}. Restarting in ${restartDelayMs} ms...`);
    setTimeout(startServer, restartDelayMs);
  });
}

console.log(`Local supervisor started for ${repoRoot}`);
startServer();
