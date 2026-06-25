import crypto from "node:crypto";
import fs from "node:fs/promises";
import fsSync from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import express from "express";
import helmet from "helmet";
import { z } from "zod";

const VERSION = "0.3.0";
const PORT = Number(process.env.PORT || 8765);
const HOST = process.env.HOST || "127.0.0.1";
const PUBLIC_BASE_URL = process.env.PUBLIC_BASE_URL || "";
const WORKSPACE_ROOT = path.resolve(process.env.WORKSPACE_ROOT || process.cwd());
const ACTION_TOKEN = process.env.ACTION_TOKEN || "";
const MAX_READ_BYTES = Number(process.env.MAX_READ_BYTES || 200_000);
const MAX_COMMAND_OUTPUT_BYTES = Number(process.env.MAX_COMMAND_OUTPUT_BYTES || 200_000);
const COMMAND_TIMEOUT_MS = Number(process.env.COMMAND_TIMEOUT_MS || 30_000);
const ALLOW_OUTSIDE_WORKSPACE_READ = parseBoolean(process.env.ALLOW_OUTSIDE_WORKSPACE_READ, false);
const ALLOW_OUTSIDE_WORKSPACE_WRITE = parseBoolean(process.env.ALLOW_OUTSIDE_WORKSPACE_WRITE, false);
const COMMAND_RESTRICT_TO_WORKSPACE = parseBoolean(process.env.COMMAND_RESTRICT_TO_WORKSPACE, true);
const DISABLE_COMMAND_BLOCKLIST = parseBoolean(process.env.DISABLE_COMMAND_BLOCKLIST, false);
const EXPORTS_DIR = path.resolve(process.env.EXPORTS_DIR || path.join(process.cwd(), "exports"));
const OPERATIONS_LOG = path.resolve(process.env.OPERATIONS_LOG || path.join(process.cwd(), "tmp", "operations.jsonl"));

const PROTECTED_PATHS = new Set(
  (process.env.PROTECTED_PATHS || ".env,.env.example,.git,.ssh,cloud_server_key")
    .split(",")
    .map((item) => item.trim().replaceAll("\\", "/").toLowerCase())
    .filter(Boolean)
);
const PROTECTED_BASENAMES = new Set(
  (process.env.PROTECTED_BASENAMES || ".env,.env.example,cloud_server_key,id_rsa,id_dsa,id_ecdsa,id_ed25519,known_hosts,cookies,Login Data,Local State")
    .split(",")
    .map((item) => item.trim().toLowerCase())
    .filter(Boolean)
);
const PROTECTED_EXTENSIONS = new Set([".pem", ".key", ".pfx", ".p12", ".kdbx"]);
const SKIP_DIR_NAMES = new Set([
  ".git",
  ".hg",
  ".svn",
  ".ssh",
  "node_modules",
  "target",
  "dist",
  "build",
  "coverage",
  ".next",
  ".nuxt",
  ".turbo",
  ".cache",
  "exports",
  "appdata",
  "windows",
  "program files",
  "program files (x86)",
  "$recycle.bin",
  "system volume information"
]);

if (!ACTION_TOKEN || ACTION_TOKEN === "replace-with-a-long-random-token") {
  console.error("ACTION_TOKEN must be set to a long random value.");
  process.exit(1);
}

process.on("uncaughtException", (error) => {
  console.error("[uncaughtException]", error);
});

process.on("unhandledRejection", (reason) => {
  console.error("[unhandledRejection]", reason);
});

const app = express();
app.set("trust proxy", true);
app.use(helmet({ contentSecurityPolicy: false }));
app.use(express.json({ limit: "2mb" }));
app.use("/exports", express.static(EXPORTS_DIR, {
  dotfiles: "deny",
  fallthrough: false,
  index: false,
  maxAge: "30m"
}));

const toolCallSchema = z.object({
  tool: z.string().min(1),
  arguments: z.record(z.any()).default({})
});

const listSchema = z.object({
  path: z.string().default("."),
  recursive: z.boolean().default(false),
  maxEntries: z.number().int().min(1).max(1000).default(100)
});

const readSchema = z.object({
  path: z.string(),
  maxBytes: z.number().int().min(1).max(2_000_000).optional()
});

const writeSchema = z.object({
  path: z.string(),
  content: z.string(),
  createDirs: z.boolean().default(true)
});

const replaceSchema = z.object({
  path: z.string(),
  oldText: z.string().min(1),
  newText: z.string(),
  replaceAll: z.boolean().default(false)
});

const mkdirSchema = z.object({ path: z.string() });
const deleteSchema = z.object({ path: z.string(), recursive: z.boolean().default(false) });
const applyPatchSchema = z.object({ patch: z.string().min(1).max(500_000) });
const commandSchema = z.object({
  command: z.string().min(1).max(8000),
  cwd: z.string().default("."),
  timeoutMs: z.number().int().min(1000).max(300000).optional()
});

const recentSchema = z.object({
  roots: z.array(z.string()).min(1).max(20).default(["."]),
  extensions: z.array(z.string()).max(50).default([]),
  query: z.string().default(""),
  maxResults: z.number().int().min(1).max(500).default(100),
  maxDepth: z.number().int().min(0).max(12).default(4),
  maxVisited: z.number().int().min(1).max(100000).default(5000),
  modifiedAfter: z.string().optional(),
  modifiedBefore: z.string().optional()
});

const searchSchema = z.object({
  roots: z.array(z.string()).min(1).max(20).default(["."]),
  query: z.string().default(""),
  extensions: z.array(z.string()).max(50).default([]),
  maxResults: z.number().int().min(1).max(500).default(100),
  maxDepth: z.number().int().min(0).max(12).default(4),
  maxVisited: z.number().int().min(1).max(100000).default(5000),
  modifiedAfter: z.string().optional(),
  modifiedBefore: z.string().optional()
});

const metadataSchema = z.object({
  path: z.string(),
  includeHash: z.boolean().default(false)
});

const exportSchema = z.object({
  path: z.string(),
  expiresMinutes: z.number().int().min(1).max(1440).default(30),
  allowLargeFile: z.boolean().default(false)
});

const deleteExportSchema = z.object({ exportId: z.string().min(1) });
const cleanupExportsSchema = z.object({ includeUnexpired: z.boolean().default(false) });
const gitStatusSchema = z.object({ cwd: z.string().default("."), porcelain: z.boolean().default(false) });
const gitDiffSchema = z.object({ cwd: z.string().default("."), maxBytes: z.number().int().min(1).max(500000).default(100000) });
const gitLogSchema = z.object({ cwd: z.string().default("."), maxCount: z.number().int().min(1).max(100).default(20) });
const diskUsageSchema = z.object({
  path: z.string().default("."),
  depth: z.number().int().min(0).max(6).default(1),
  maxEntries: z.number().int().min(1).max(500).default(50),
  maxVisited: z.number().int().min(1).max(100000).default(10000)
});
const projectListSchema = z.object({
  roots: z.array(z.string()).min(1).max(20).default(["."]),
  maxDepth: z.number().int().min(0).max(8).default(3),
  maxResults: z.number().int().min(1).max(300).default(100),
  includeGitStatus: z.boolean().default(false)
});
const projectInspectSchema = z.object({ path: z.string(), includeGitStatus: z.boolean().default(true) });
const taskStartSchema = z.object({
  command: z.string().min(1).max(8000),
  cwd: z.string().default("."),
  timeoutMs: z.number().int().min(1000).max(86_400_000).optional()
});
const taskIdSchema = z.object({ taskId: z.string().min(1) });
const taskLogsSchema = z.object({ taskId: z.string().min(1), maxBytes: z.number().int().min(1).max(500000).default(200000) });
const opsLogSchema = z.object({ maxEntries: z.number().int().min(1).max(500).default(100) });

const dangerousCommandPatterns = [
  /\bRemove-Item\b.*\s-Recurse\b/i,
  /\brm\b.*\s-rf\b/i,
  /\bformat\b/i,
  /\bshutdown\b/i,
  /\brestart-computer\b/i,
  /\breg\s+(delete|add)\b/i,
  /\bdiskpart\b/i,
  /\bdel\b.*\s\/[sq]\b/i,
  />\s*\\\\\.\\PhysicalDrive/i
];

const tasks = new Map();
let taskSequence = 0;

function parseBoolean(value, defaultValue) {
  if (value === undefined || value === "") return defaultValue;
  return ["1", "true", "yes", "on"].includes(String(value).toLowerCase());
}

function timingSafeTokenEqual(header) {
  const prefix = "Bearer ";
  if (!header || !header.startsWith(prefix)) return false;
  const provided = Buffer.from(header.slice(prefix.length));
  const expected = Buffer.from(ACTION_TOKEN);
  if (provided.length !== expected.length) return false;
  return crypto.timingSafeEqual(provided, expected);
}

function requireAuth(req, res, next) {
  if (timingSafeTokenEqual(req.get("authorization"))) {
    next();
    return;
  }
  res.status(401).json({ ok: false, error: "Missing or invalid bearer token.", code: "UNAUTHORIZED" });
}

function asyncHandler(handler) {
  return async (req, res, next) => {
    try {
      await handler(req, res);
    } catch (error) {
      next(error);
    }
  };
}

function ok(data = {}) {
  return { ok: true, ...data };
}

function fail(error, code = "TOOL_ERROR", details = {}) {
  return { ok: false, error: error?.message || String(error || "Request failed."), code, details };
}

function resolvePath(inputPath = ".", options = {}) {
  const { allowOutsideWorkspace = false, checkProtected = true } = options;
  const normalized = String(inputPath || ".").replaceAll("\\", path.sep);
  const absolute = path.isAbsolute(normalized)
    ? path.resolve(normalized)
    : path.resolve(WORKSPACE_ROOT, normalized);
  const relative = path.relative(WORKSPACE_ROOT, absolute);
  if (!allowOutsideWorkspace && (relative.startsWith("..") || path.isAbsolute(relative))) {
    throw new Error(`Path escapes workspace: ${inputPath}`);
  }
  if (checkProtected) assertNotProtected(absolute);
  return absolute;
}

function resolveReadPath(inputPath = ".") {
  return resolvePath(inputPath, { allowOutsideWorkspace: ALLOW_OUTSIDE_WORKSPACE_READ });
}

function resolveWritePath(inputPath = ".") {
  return resolvePath(inputPath, { allowOutsideWorkspace: ALLOW_OUTSIDE_WORKSPACE_WRITE });
}

function resolveCommandCwd(inputPath = ".") {
  return resolvePath(inputPath, { allowOutsideWorkspace: !COMMAND_RESTRICT_TO_WORKSPACE, checkProtected: false });
}

function toDisplayPath(absolutePath) {
  const relative = path.relative(WORKSPACE_ROOT, absolutePath);
  if (relative.startsWith("..") || path.isAbsolute(relative)) return absolutePath;
  return relative || ".";
}

function normalizeForProtection(absolutePath) {
  const display = toDisplayPath(absolutePath);
  return display.replaceAll("\\", "/").toLowerCase();
}

function isProtectedPath(absolutePath) {
  const basename = path.basename(absolutePath).toLowerCase();
  const ext = path.extname(absolutePath).toLowerCase();
  const normalized = normalizeForProtection(absolutePath);
  if (PROTECTED_BASENAMES.has(basename)) return true;
  if (PROTECTED_EXTENSIONS.has(ext)) return true;
  if (normalized.includes("/appdata/") && /(cookies|login data|local state|wechat|weixin|qq)/i.test(normalized)) return true;
  return PROTECTED_PATHS.has(normalized) || [...PROTECTED_PATHS].some((protectedPath) => {
    return normalized === protectedPath || normalized.startsWith(`${protectedPath}/`) || normalized.includes(`/${protectedPath}/`);
  });
}

function assertNotProtected(absolutePath) {
  if (isProtectedPath(absolutePath)) {
    throw new Error(`Path is protected from GPT Action access: ${toDisplayPath(absolutePath)}`);
  }
}

function shouldSkipDir(name) {
  return SKIP_DIR_NAMES.has(String(name).toLowerCase());
}

async function safeStat(absolutePath) {
  try {
    return await fs.stat(absolutePath);
  } catch {
    return null;
  }
}

async function statForEntry(absolutePath) {
  const stat = await fs.stat(absolutePath);
  return {
    path: toDisplayPath(absolutePath),
    name: path.basename(absolutePath),
    type: stat.isDirectory() ? "directory" : stat.isFile() ? "file" : "other",
    size: stat.size,
    modifiedAt: stat.mtime.toISOString()
  };
}

function truncateBuffer(buffer, maxBytes) {
  if (buffer.length <= maxBytes) {
    return { text: buffer.toString("utf8"), truncated: false };
  }
  return { text: buffer.subarray(0, maxBytes).toString("utf8"), truncated: true };
}

function pushLimitedText(current, chunk, maxBytes = 200_000) {
  const next = current + chunk;
  if (Buffer.byteLength(next, "utf8") <= maxBytes) return next;
  const buffer = Buffer.from(next, "utf8");
  return buffer.subarray(Math.max(0, buffer.length - maxBytes)).toString("utf8");
}

function validateCommand(command) {
  if (DISABLE_COMMAND_BLOCKLIST) return;
  for (const pattern of dangerousCommandPatterns) {
    if (pattern.test(command)) throw new Error(`Command blocked by safety policy: ${pattern}`);
  }
}

function withTimeout(promiseFactory, timeoutMs, label = "tool") {
  let timer;
  return Promise.race([
    Promise.resolve().then(promiseFactory),
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`${label} timed out after ${timeoutMs} ms`)), timeoutMs);
    })
  ]).finally(() => clearTimeout(timer));
}

function runProcess(file, args, options = {}) {
  const {
    cwd = WORKSPACE_ROOT,
    timeoutMs = COMMAND_TIMEOUT_MS,
    stdin = null,
    shell = false,
    maxOutputBytes = MAX_COMMAND_OUTPUT_BYTES
  } = options;
  return new Promise((resolve) => {
    const stdout = [];
    const stderr = [];
    let timedOut = false;
    let settled = false;
    let child;

    const finish = (result) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      const out = truncateBuffer(Buffer.concat(stdout), maxOutputBytes);
      const err = truncateBuffer(Buffer.concat(stderr), maxOutputBytes);
      resolve({
        ...result,
        stdout: out.text,
        stderr: err.text,
        stdoutTruncated: out.truncated,
        stderrTruncated: err.truncated,
        timedOut
      });
    };

    const timer = setTimeout(() => {
      timedOut = true;
      if (child) child.kill();
    }, timeoutMs);

    try {
      child = spawn(file, args, { cwd, shell, windowsHide: true });
    } catch (error) {
      finish({ code: null, signal: null, spawnError: error.message });
      return;
    }

    child.stdout.on("data", (chunk) => stdout.push(Buffer.from(chunk)));
    child.stderr.on("data", (chunk) => stderr.push(Buffer.from(chunk)));
    child.on("error", (error) => finish({ code: null, signal: null, spawnError: error.message }));
    child.on("close", (code, signal) => finish({ code, signal }));
    if (stdin !== null) child.stdin.end(stdin);
  });
}

async function runPowerShell(command, options = {}) {
  return runProcess("powershell.exe", ["-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", command], options);
}

async function runPowerShellJson(command, timeoutMs = 15000) {
  const result = await runPowerShell(command, { timeoutMs, cwd: WORKSPACE_ROOT, maxOutputBytes: 1_000_000 });
  if (result.code !== 0) {
    return { ok: false, result, items: [] };
  }
  try {
    return { ok: true, items: JSON.parse(result.stdout || "[]"), result };
  } catch (error) {
    return { ok: false, error: error.message, result, items: [] };
  }
}

async function appendOperationLog(entry) {
  const safeEntry = {
    time: new Date().toISOString(),
    ...entry
  };
  delete safeEntry.token;
  delete safeEntry.content;
  await fs.mkdir(path.dirname(OPERATIONS_LOG), { recursive: true });
  await fs.appendFile(OPERATIONS_LOG, `${JSON.stringify(safeEntry)}\n`, "utf8");
}

async function recordOperation(action, data, fn) {
  const started = Date.now();
  try {
    const result = await fn();
    await appendOperationLog({ action, success: true, durationMs: Date.now() - started, ...data });
    return result;
  } catch (error) {
    await appendOperationLog({ action, success: false, durationMs: Date.now() - started, error: error.message, ...data });
    throw error;
  }
}

async function fsList(args) {
  const input = listSchema.parse(args);
  const root = resolveReadPath(input.path);
  const entries = [];
  let truncated = false;

  async function walk(dir) {
    let dirents;
    try {
      dirents = await fs.readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const dirent of dirents) {
      if (entries.length >= input.maxEntries) {
        truncated = true;
        return;
      }
      const absolute = path.join(dir, dirent.name);
      if (isProtectedPath(absolute)) continue;
      try {
        entries.push(await statForEntry(absolute));
      } catch {
        continue;
      }
      if (input.recursive && dirent.isDirectory() && !shouldSkipDir(dirent.name)) await walk(absolute);
    }
  }

  const stat = await fs.stat(root);
  if (!stat.isDirectory()) return ok({ root: await statForEntry(root), entries: [] });
  await walk(root);
  return ok({ root: toDisplayPath(root), entries, truncated });
}

async function fsRead(args) {
  const input = readSchema.parse(args);
  const absolute = resolveReadPath(input.path);
  const buffer = await fs.readFile(absolute);
  const { text, truncated } = truncateBuffer(buffer, input.maxBytes || MAX_READ_BYTES);
  return ok({ path: toDisplayPath(absolute), content: text, truncated, size: buffer.length });
}

async function fsWrite(args) {
  const input = writeSchema.parse(args);
  const absolute = resolveWritePath(input.path);
  return recordOperation("fs.write", { path: toDisplayPath(absolute) }, async () => {
    if (input.createDirs) await fs.mkdir(path.dirname(absolute), { recursive: true });
    await fs.writeFile(absolute, input.content, "utf8");
    return ok({ entry: await statForEntry(absolute) });
  });
}

async function fsReplace(args) {
  const input = replaceSchema.parse(args);
  const absolute = resolveWritePath(input.path);
  return recordOperation("fs.replace", { path: toDisplayPath(absolute) }, async () => {
    const before = await fs.readFile(absolute, "utf8");
    const count = input.replaceAll ? before.split(input.oldText).length - 1 : before.includes(input.oldText) ? 1 : 0;
    if (count === 0) throw new Error("oldText was not found.");
    const after = input.replaceAll
      ? before.split(input.oldText).join(input.newText)
      : before.replace(input.oldText, input.newText);
    await fs.writeFile(absolute, after, "utf8");
    return ok({ path: toDisplayPath(absolute), replacements: count });
  });
}

async function fsMkdir(args) {
  const input = mkdirSchema.parse(args);
  const absolute = resolveWritePath(input.path);
  return recordOperation("fs.mkdir", { path: toDisplayPath(absolute) }, async () => {
    await fs.mkdir(absolute, { recursive: true });
    return ok({ entry: await statForEntry(absolute) });
  });
}

async function fsDelete(args) {
  const input = deleteSchema.parse(args);
  const absolute = resolveWritePath(input.path);
  if (absolute === WORKSPACE_ROOT) throw new Error("Refusing to delete the workspace root.");
  return recordOperation("fs.delete", { path: toDisplayPath(absolute) }, async () => {
    await fs.rm(absolute, { recursive: input.recursive, force: false });
    return ok({ path: toDisplayPath(absolute) });
  });
}

function validatePatchPaths(patch) {
  const paths = new Set();
  for (const line of patch.split(/\r?\n/)) {
    const match = /^(?:---|\+\+\+) (?:a|b)\/(.+)$/.exec(line);
    if (!match) continue;
    const filePath = match[1].trim();
    if (filePath === "/dev/null") continue;
    paths.add(filePath);
  }
  for (const filePath of paths) resolveWritePath(filePath);
}

async function fsApplyPatch(args) {
  const input = applyPatchSchema.parse(args);
  validatePatchPaths(input.patch);
  return recordOperation("fs.applyPatch", {}, async () => {
    const result = await runProcess("git", ["apply", "--whitespace=nowarn", "-"], {
      cwd: WORKSPACE_ROOT,
      stdin: input.patch,
      timeoutMs: 30000
    });
    if (result.code !== 0) return fail("Patch did not apply cleanly.", "PATCH_FAILED", result);
    return ok(result);
  });
}

async function gitStatus(args) {
  const input = gitStatusSchema.parse(args);
  const cwd = resolveCommandCwd(input.cwd);
  const cmdArgs = input.porcelain ? ["status", "--porcelain=v1", "--branch"] : ["status", "--short", "--branch"];
  const result = await runProcess("git", cmdArgs, { cwd, timeoutMs: 15000 });
  return ok({ command: `git ${cmdArgs.join(" ")}`, cwd: toDisplayPath(cwd), ...result });
}

async function gitDiff(args) {
  const input = gitDiffSchema.parse(args);
  const cwd = resolveCommandCwd(input.cwd);
  const result = await runProcess("git", ["diff", "--", "."], { cwd, timeoutMs: 20000, maxOutputBytes: input.maxBytes });
  return ok({ command: "git diff -- .", cwd: toDisplayPath(cwd), ...result });
}

async function gitLog(args) {
  const input = gitLogSchema.parse(args);
  const cwd = resolveCommandCwd(input.cwd);
  const result = await runProcess("git", ["log", `--max-count=${input.maxCount}`, "--oneline", "--decorate"], { cwd, timeoutMs: 15000 });
  return ok({ command: `git log --max-count=${input.maxCount} --oneline --decorate`, cwd: toDisplayPath(cwd), ...result });
}

async function commandRun(args) {
  const input = commandSchema.parse(args);
  validateCommand(input.command);
  const cwd = resolveCommandCwd(input.cwd);
  return recordOperation("command.run", { cwd: toDisplayPath(cwd), command: input.command.slice(0, 500) }, async () => {
    const result = await runPowerShell(input.command, { cwd, timeoutMs: input.timeoutMs || COMMAND_TIMEOUT_MS });
    return ok({ cwd: toDisplayPath(cwd), command: input.command, ...result });
  });
}

async function fileMetadata(args) {
  const input = metadataSchema.parse(args);
  const absolute = resolveReadPath(input.path);
  const stat = await fs.stat(absolute);
  const data = {
    path: toDisplayPath(absolute),
    name: path.basename(absolute),
    extension: path.extname(absolute).replace(/^\./, ""),
    type: stat.isDirectory() ? "directory" : stat.isFile() ? "file" : "other",
    size: stat.size,
    createdAt: stat.birthtime.toISOString(),
    modifiedAt: stat.mtime.toISOString()
  };
  if (input.includeHash && stat.isFile()) {
    assertNotProtected(absolute);
    const hash = crypto.createHash("sha256");
    const stream = fsSync.createReadStream(absolute);
    await new Promise((resolve, reject) => {
      stream.on("data", (chunk) => hash.update(chunk));
      stream.on("error", reject);
      stream.on("end", resolve);
    });
    data.sha256 = hash.digest("hex");
  }
  return ok(data);
}

function normalizeExtensions(exts) {
  return new Set(exts.map((ext) => ext.toLowerCase().replace(/^\./, "")).filter(Boolean));
}

function passesFileFilters(absolute, stat, input) {
  const name = path.basename(absolute);
  const ext = path.extname(name).toLowerCase().replace(/^\./, "");
  const extensions = normalizeExtensions(input.extensions || []);
  if (extensions.size && !extensions.has(ext)) return false;
  if (input.query && !name.toLowerCase().includes(input.query.toLowerCase()) && !absolute.toLowerCase().includes(input.query.toLowerCase())) return false;
  if (input.modifiedAfter && stat.mtime < new Date(input.modifiedAfter)) return false;
  if (input.modifiedBefore && stat.mtime > new Date(input.modifiedBefore)) return false;
  return true;
}

async function walkFiles(input, mapper) {
  const results = [];
  let visited = 0;
  let truncated = false;

  async function walk(dir, depth) {
    if (truncated || depth > input.maxDepth) return;
    let dirents;
    try {
      dirents = await fs.readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const dirent of dirents) {
      if (visited >= input.maxVisited) {
        truncated = true;
        break;
      }
      visited++;
      const absolute = path.join(dir, dirent.name);
      if (isProtectedPath(absolute)) continue;
      if (dirent.isDirectory()) {
        if (!shouldSkipDir(dirent.name)) await walk(absolute, depth + 1);
        continue;
      }
      if (!dirent.isFile()) continue;
      const stat = await safeStat(absolute);
      if (!stat || !passesFileFilters(absolute, stat, input)) continue;
      results.push(mapper(absolute, stat));
    }
  }

  for (const root of input.roots) {
    const absoluteRoot = resolveReadPath(root);
    const stat = await safeStat(absoluteRoot);
    if (!stat) continue;
    if (stat.isFile()) {
      if (!isProtectedPath(absoluteRoot) && passesFileFilters(absoluteRoot, stat, input)) {
        results.push(mapper(absoluteRoot, stat));
      }
      continue;
    }
    await walk(absoluteRoot, 0);
  }
  return { results, visited, truncated };
}

async function fileRecent(args) {
  const input = recentSchema.parse(args);
  const scan = await withTimeout(() => walkFiles(input, (absolute, stat) => ({
    path: toDisplayPath(absolute),
    name: path.basename(absolute),
    extension: path.extname(absolute).replace(/^\./, ""),
    size: stat.size,
    modifiedAt: stat.mtime.toISOString(),
    type: "file"
  })), 30000, "recent");
  scan.results.sort((a, b) => Date.parse(b.modifiedAt) - Date.parse(a.modifiedAt));
  return ok({
    results: scan.results.slice(0, input.maxResults),
    visited: scan.visited,
    truncated: scan.truncated || scan.results.length > input.maxResults
  });
}

async function fileSearch(args) {
  const input = searchSchema.parse(args);
  const scan = await withTimeout(() => walkFiles(input, (absolute, stat) => ({
    path: toDisplayPath(absolute),
    name: path.basename(absolute),
    extension: path.extname(absolute).replace(/^\./, ""),
    size: stat.size,
    modifiedAt: stat.mtime.toISOString(),
    type: "file"
  })), 30000, "search");
  scan.results.sort((a, b) => a.path.localeCompare(b.path));
  return ok({
    results: scan.results.slice(0, input.maxResults),
    visited: scan.visited,
    truncated: scan.truncated || scan.results.length > input.maxResults
  });
}

function getPublicBaseUrl(req) {
  if (PUBLIC_BASE_URL) return PUBLIC_BASE_URL.replace(/\/$/, "");
  const proto = req?.get?.("x-forwarded-proto") || req?.protocol || "http";
  const host = req?.get?.("x-forwarded-host") || req?.get?.("host") || `${HOST}:${PORT}`;
  return `${proto}://${host}`;
}

async function fileExport(args, ctx) {
  const input = exportSchema.parse(args);
  const absolute = resolveReadPath(input.path);
  assertNotProtected(absolute);
  const stat = await fs.stat(absolute);
  if (!stat.isFile()) throw new Error("Only regular files can be exported.");
  const maxSize = input.allowLargeFile ? 2_000_000_000 : 200_000_000;
  if (stat.size > maxSize) throw new Error(`File too large to export (${stat.size} bytes).`);
  return recordOperation("files.export", { path: toDisplayPath(absolute) }, async () => {
    const exportId = crypto.randomBytes(16).toString("hex");
    const exportDir = path.join(EXPORTS_DIR, exportId);
    const fileName = path.basename(absolute);
    await fs.mkdir(exportDir, { recursive: true });
    await fs.copyFile(absolute, path.join(exportDir, fileName));
    const createdAt = new Date();
    const expiresAt = new Date(createdAt.getTime() + input.expiresMinutes * 60_000);
    const manifest = {
      exportId,
      fileName,
      sourcePath: toDisplayPath(absolute),
      size: stat.size,
      createdAt: createdAt.toISOString(),
      expiresAt: expiresAt.toISOString()
    };
    await fs.writeFile(path.join(exportDir, "manifest.json"), JSON.stringify(manifest, null, 2), "utf8");
    return ok({ ...manifest, downloadUrl: `${getPublicBaseUrl(ctx.req)}/exports/${exportId}/${encodeURIComponent(fileName)}` });
  });
}

async function readExportManifests(ctx) {
  await fs.mkdir(EXPORTS_DIR, { recursive: true });
  const entries = await fs.readdir(EXPORTS_DIR, { withFileTypes: true });
  const manifests = [];
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    try {
      const manifestPath = path.join(EXPORTS_DIR, entry.name, "manifest.json");
      const manifest = JSON.parse(await fs.readFile(manifestPath, "utf8"));
      manifests.push({
        ...manifest,
        expired: Date.now() > Date.parse(manifest.expiresAt),
        downloadUrl: `${getPublicBaseUrl(ctx.req)}/exports/${manifest.exportId}/${encodeURIComponent(manifest.fileName)}`
      });
    } catch {
      continue;
    }
  }
  manifests.sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt));
  return manifests;
}

async function listExports(_args, ctx) {
  return ok({ exports: await readExportManifests(ctx) });
}

async function deleteExport(args) {
  const input = deleteExportSchema.parse(args);
  const exportDir = path.resolve(EXPORTS_DIR, input.exportId);
  if (!exportDir.startsWith(EXPORTS_DIR)) throw new Error("Invalid exportId.");
  return recordOperation("files.deleteExport", { exportId: input.exportId }, async () => {
    await fs.rm(exportDir, { recursive: true, force: true });
    return ok({ exportId: input.exportId });
  });
}

async function cleanupExpiredExports(args, ctx) {
  const input = cleanupExportsSchema.parse(args);
  const manifests = await readExportManifests(ctx);
  const deleted = [];
  for (const manifest of manifests) {
    if (!input.includeUnexpired && !manifest.expired) continue;
    const exportDir = path.resolve(EXPORTS_DIR, manifest.exportId);
    if (!exportDir.startsWith(EXPORTS_DIR)) continue;
    await fs.rm(exportDir, { recursive: true, force: true });
    deleted.push(manifest.exportId);
  }
  await appendOperationLog({ action: "files.cleanupExpiredExports", success: true, deleted: deleted.length, includeUnexpired: input.includeUnexpired });
  return ok({ deleted });
}

async function systemHealth() {
  const disks = await getDiskInfo();
  const processes = await getProcesses(15);
  const topCpu = await getTopCpu(15);
  return ok({
    host: os.hostname(),
    platform: `${os.type()} ${os.release()} ${os.arch()}`,
    uptimeSeconds: os.uptime(),
    cpu: os.cpus()[0]?.model || null,
    memory: {
      total: os.totalmem(),
      free: os.freemem(),
      used: os.totalmem() - os.freemem()
    },
    disks,
    topCpu,
    topMemory: processes.slice(0, 15)
  });
}

async function getProcesses(limit = 30) {
  const script = `Get-Process | Sort-Object WS -Descending | Select-Object -First ${limit} Id,ProcessName,CPU,WS,StartTime | ConvertTo-Json -Depth 4 -Compress`;
  const result = await runPowerShellJson(script, 15000);
  return Array.isArray(result.items) ? result.items : result.items ? [result.items] : [];
}

async function getTopCpu(limit = 15) {
  const script = `Get-Process | Where-Object { $_.CPU -ne $null } | Sort-Object CPU -Descending | Select-Object -First ${limit} Id,ProcessName,CPU,WS,StartTime | ConvertTo-Json -Depth 4 -Compress`;
  const result = await runPowerShellJson(script, 15000);
  return Array.isArray(result.items) ? result.items : result.items ? [result.items] : [];
}

async function getDiskInfo() {
  const script = "Get-CimInstance Win32_LogicalDisk | Select-Object DeviceID,DriveType,Size,FreeSpace,VolumeName | ConvertTo-Json -Depth 4 -Compress";
  const result = await runPowerShellJson(script, 15000);
  return Array.isArray(result.items) ? result.items : result.items ? [result.items] : [];
}

async function systemProcesses(args) {
  const limit = Math.min(Number(args.limit || 30), 100);
  return ok({ processes: await getProcesses(limit) });
}

async function systemStartup() {
  const script = "Get-CimInstance Win32_StartupCommand | Select-Object Name,Command,Location,User | ConvertTo-Json -Depth 4 -Compress";
  const result = await runPowerShellJson(script, 15000);
  return ok({ startup: Array.isArray(result.items) ? result.items : result.items ? [result.items] : [], rawOk: result.ok });
}

async function systemServices() {
  const script = "Get-Service | Select-Object -First 200 Name,DisplayName,Status,StartType | ConvertTo-Json -Depth 4 -Compress";
  const result = await runPowerShellJson(script, 15000);
  return ok({ services: Array.isArray(result.items) ? result.items : result.items ? [result.items] : [], rawOk: result.ok });
}

async function systemPorts() {
  const script = "Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Select-Object LocalAddress,LocalPort,OwningProcess | Sort-Object LocalPort | ConvertTo-Json -Depth 4 -Compress";
  const result = await runPowerShellJson(script, 15000);
  return ok({ ports: Array.isArray(result.items) ? result.items : result.items ? [result.items] : [], rawOk: result.ok });
}

async function systemNetwork() {
  const script = "Get-NetIPConfiguration | Select-Object InterfaceAlias,IPv4Address,IPv6Address,DNSServer | ConvertTo-Json -Depth 5 -Compress";
  const result = await runPowerShellJson(script, 15000);
  return ok({ network: Array.isArray(result.items) ? result.items : result.items ? [result.items] : [], rawOk: result.ok });
}

async function systemToolchain() {
  const script = `
$tools = @("node","npm","git","rustc","cargo","python","py","powershell")
$result = foreach ($t in $tools) {
  $cmd = Get-Command $t -ErrorAction SilentlyContinue
  if ($cmd) {
    $version = try {
      if ($t -eq "powershell") { $PSVersionTable.PSVersion.ToString() } else { & $t --version 2>&1 | Select-Object -First 1 }
    } catch { $_.Exception.Message }
    [pscustomobject]@{ name=$t; ok=$true; path=$cmd.Source; version="$version" }
  } else {
    [pscustomobject]@{ name=$t; ok=$false; path=$null; version=$null }
  }
}
$result | ConvertTo-Json -Depth 4 -Compress
`;
  const result = await runPowerShellJson(script, 15000);
  return ok({ tools: Array.isArray(result.items) ? result.items : result.items ? [result.items] : [], rawOk: result.ok });
}

async function systemDiskUsage(args) {
  const input = diskUsageSchema.parse(args);
  const root = resolveReadPath(input.path);
  let visited = 0;
  let truncated = false;
  const entries = [];

  async function sizeOf(target, depth) {
    if (visited >= input.maxVisited) {
      truncated = true;
      return 0;
    }
    visited++;
    const stat = await safeStat(target);
    if (!stat || isProtectedPath(target)) return 0;
    if (stat.isFile()) return stat.size;
    if (!stat.isDirectory() || depth > input.depth) return 0;
    let total = 0;
    let dirents;
    try {
      dirents = await fs.readdir(target, { withFileTypes: true });
    } catch {
      return 0;
    }
    for (const dirent of dirents) {
      if (visited >= input.maxVisited) {
        truncated = true;
        break;
      }
      if (dirent.isDirectory() && shouldSkipDir(dirent.name)) continue;
      total += await sizeOf(path.join(target, dirent.name), depth + 1);
    }
    return total;
  }

  let dirents = [];
  try {
    dirents = await fs.readdir(root, { withFileTypes: true });
  } catch {
    return ok({ root: toDisplayPath(root), entries: [], visited, truncated: true });
  }
  for (const dirent of dirents) {
    if (entries.length >= input.maxEntries || visited >= input.maxVisited) {
      truncated = true;
      break;
    }
    if (dirent.isDirectory() && shouldSkipDir(dirent.name)) continue;
    const absolute = path.join(root, dirent.name);
    if (isProtectedPath(absolute)) continue;
    const bytes = await sizeOf(absolute, 0);
    entries.push({ path: toDisplayPath(absolute), name: dirent.name, bytes });
  }
  entries.sort((a, b) => b.bytes - a.bytes);
  return ok({ root: toDisplayPath(root), entries: entries.slice(0, input.maxEntries), visited, truncated });
}

function projectKindFromFiles(files) {
  const kinds = new Set();
  const packageManagers = new Set();
  const entrypoints = [];
  const names = new Set(files.map((file) => file.toLowerCase()));
  if (names.has("package.json")) {
    kinds.add("node");
    packageManagers.add("npm");
    entrypoints.push("package.json");
  }
  if (names.has("cargo.toml")) {
    kinds.add("rust");
    packageManagers.add("cargo");
    entrypoints.push("Cargo.toml");
  }
  if (names.has("pyproject.toml") || names.has("requirements.txt")) {
    kinds.add("python");
    entrypoints.push(names.has("pyproject.toml") ? "pyproject.toml" : "requirements.txt");
  }
  if (names.has("pnpm-lock.yaml")) packageManagers.add("pnpm");
  if (names.has("yarn.lock")) packageManagers.add("yarn");
  if (names.has("package-lock.json")) packageManagers.add("npm");
  if ([...names].some((name) => name.startsWith("vite.config."))) kinds.add("vite");
  if (names.has("tauri.conf.json")) kinds.add("tauri");
  return { kinds: [...kinds], packageManagers: [...packageManagers], entrypoints };
}

async function inspectProjectAt(absolute, includeGitStatus = true) {
  let dirents = [];
  try {
    dirents = await fs.readdir(absolute, { withFileTypes: true });
  } catch {
    return null;
  }
  const files = dirents.map((dirent) => dirent.name);
  const marker = projectKindFromFiles(files);
  const hasGit = dirents.some((dirent) => dirent.isDirectory() && dirent.name === ".git");
  const hasSrcTauri = dirents.some((dirent) => dirent.isDirectory() && dirent.name === "src-tauri");
  if (hasSrcTauri && !marker.kinds.includes("tauri")) marker.kinds.push("tauri");
  if (!marker.kinds.length && !hasGit) return null;
  const project = {
    path: toDisplayPath(absolute),
    name: path.basename(absolute),
    kind: marker.kinds,
    packageManagers: marker.packageManagers,
    entrypoints: marker.entrypoints,
    testCommands: suggestTestCommands(marker.kinds),
    git: { isRepo: hasGit }
  };
  if (includeGitStatus && hasGit) {
    const result = await runProcess("git", ["status", "--short", "--branch"], { cwd: absolute, timeoutMs: 10000 });
    project.git.ok = result.code === 0;
    project.git.status = result.stdout;
  }
  return project;
}

function suggestTestCommands(kinds) {
  const commands = [];
  if (kinds.includes("rust")) commands.push("cargo check", "cargo test");
  if (kinds.includes("node") || kinds.includes("vite")) commands.push("npm run build", "npm test");
  if (kinds.includes("python")) commands.push("python -m pytest");
  return commands;
}

async function projectsList(args) {
  const input = projectListSchema.parse(args);
  const results = [];
  let visited = 0;
  let truncated = false;

  async function walk(dir, depth) {
    if (depth > input.maxDepth || results.length >= input.maxResults || visited >= 10000) {
      truncated = true;
      return;
    }
    visited++;
    const inspected = await inspectProjectAt(dir, input.includeGitStatus);
    if (inspected) {
      results.push(inspected);
      if (results.length >= input.maxResults) return;
    }
    let dirents = [];
    try {
      dirents = await fs.readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const dirent of dirents) {
      if (!dirent.isDirectory() || shouldSkipDir(dirent.name)) continue;
      await walk(path.join(dir, dirent.name), depth + 1);
    }
  }

  for (const root of input.roots) await walk(resolveReadPath(root), 0);
  return ok({ projects: results, visited, truncated });
}

async function projectsInspect(args) {
  const input = projectInspectSchema.parse(args);
  const project = await inspectProjectAt(resolveReadPath(input.path), input.includeGitStatus);
  return ok({ project });
}

async function projectsGitStatusAll(args) {
  const listed = await projectsList({ ...args, includeGitStatus: true });
  return ok({ projects: listed.projects?.filter((project) => project.git?.isRepo) || [] });
}

async function taskStart(args) {
  const input = taskStartSchema.parse(args);
  validateCommand(input.command);
  const cwd = resolveCommandCwd(input.cwd);
  const taskId = `task_${Date.now()}_${++taskSequence}`;
  const child = spawn("powershell.exe", ["-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", input.command], {
    cwd,
    windowsHide: true
  });
  const task = {
    taskId,
    command: input.command,
    cwd: toDisplayPath(cwd),
    pid: child.pid,
    status: "running",
    startedAt: new Date().toISOString(),
    endedAt: null,
    stdout: "",
    stderr: "",
    code: null,
    signal: null
  };
  tasks.set(taskId, task);
  trimTasks();

  let timer = null;
  if (input.timeoutMs) {
    timer = setTimeout(() => {
      task.status = "timed_out";
      child.kill();
    }, input.timeoutMs);
  }
  child.stdout.on("data", (chunk) => { task.stdout = pushLimitedText(task.stdout, chunk.toString("utf8")); });
  child.stderr.on("data", (chunk) => { task.stderr = pushLimitedText(task.stderr, chunk.toString("utf8")); });
  child.on("error", (error) => {
    task.status = "error";
    task.stderr = pushLimitedText(task.stderr, error.message);
  });
  child.on("close", (code, signal) => {
    if (timer) clearTimeout(timer);
    if (task.status === "running") task.status = "exited";
    task.endedAt = new Date().toISOString();
    task.code = code;
    task.signal = signal;
  });
  await appendOperationLog({ action: "task.start", success: true, taskId, cwd: task.cwd, command: input.command.slice(0, 500) });
  return ok({ task: summarizeTask(task) });
}

function summarizeTask(task) {
  return {
    taskId: task.taskId,
    command: task.command,
    cwd: task.cwd,
    pid: task.pid,
    status: task.status,
    startedAt: task.startedAt,
    endedAt: task.endedAt,
    code: task.code,
    signal: task.signal
  };
}

function trimTasks() {
  while (tasks.size > 100) {
    const first = tasks.keys().next().value;
    tasks.delete(first);
  }
}

async function taskList() {
  return ok({ tasks: [...tasks.values()].map(summarizeTask) });
}

async function taskLogs(args) {
  const input = taskLogsSchema.parse(args);
  const task = tasks.get(input.taskId);
  if (!task) throw new Error("Unknown taskId.");
  return ok({
    task: summarizeTask(task),
    stdout: Buffer.from(task.stdout, "utf8").subarray(-input.maxBytes).toString("utf8"),
    stderr: Buffer.from(task.stderr, "utf8").subarray(-input.maxBytes).toString("utf8")
  });
}

async function taskStop(args) {
  const input = taskIdSchema.parse(args);
  const task = tasks.get(input.taskId);
  if (!task) throw new Error("Unknown taskId.");
  return recordOperation("task.stop", { taskId: input.taskId }, async () => {
    try {
      process.kill(task.pid);
      task.status = "stopping";
    } catch (error) {
      task.status = "stop_failed";
      task.stderr = pushLimitedText(task.stderr, error.message);
    }
    return ok({ task: summarizeTask(task) });
  });
}

async function opsCatalog() {
  const catalog = {};
  for (const [category, categoryHandlers] of Object.entries(handlers)) {
    catalog[category] = Object.keys(categoryHandlers);
  }
  return ok({ version: VERSION, catalog });
}

async function opsLog(args) {
  const input = opsLogSchema.parse(args);
  let text = "";
  try {
    text = await fs.readFile(OPERATIONS_LOG, "utf8");
  } catch {
    return ok({ entries: [] });
  }
  const entries = text.trim().split(/\r?\n/).filter(Boolean).slice(-input.maxEntries).map((line) => {
    try { return JSON.parse(line); } catch { return { raw: line }; }
  });
  return ok({ entries });
}

const handlers = {
  fs: {
    list: fsList,
    read: fsRead,
    write: fsWrite,
    replace: fsReplace,
    mkdir: fsMkdir,
    delete: fsDelete,
    applyPatch: fsApplyPatch
  },
  git: {
    status: gitStatus,
    diff: gitDiff,
    log: gitLog
  },
  command: {
    run: commandRun
  },
  system: {
    health: systemHealth,
    processes: systemProcesses,
    startup: systemStartup,
    services: systemServices,
    ports: systemPorts,
    network: systemNetwork,
    diskUsage: systemDiskUsage,
    toolchain: systemToolchain
  },
  files: {
    search: fileSearch,
    metadata: fileMetadata,
    recent: fileRecent,
    export: fileExport,
    listExports,
    deleteExport,
    cleanupExpiredExports
  },
  projects: {
    list: projectsList,
    inspect: projectsInspect,
    gitStatusAll: projectsGitStatusAll
  },
  tasks: {
    start: taskStart,
    list: taskList,
    logs: taskLogs,
    stop: taskStop
  },
  ops: {
    catalog: opsCatalog,
    log: opsLog
  }
};

const toolTimeouts = {
  "files.recent": 35000,
  "files.search": 35000,
  "system.diskUsage": 35000,
  "system.toolchain": 20000,
  "system.health": 25000,
  "projects.list": 35000,
  "command.run": 305000,
  "tasks.start": 10000
};

function getToolTimeoutMs(category, tool) {
  return toolTimeouts[`${category}.${tool}`] || 30000;
}

async function dispatchTool(category, body, ctx = {}) {
  const input = toolCallSchema.parse(body || {});
  const handler = handlers[category]?.[input.tool];
  if (!handler) {
    return fail("Unknown tool", "UNKNOWN_TOOL", {
      category,
      tool: input.tool,
      availableTools: Object.keys(handlers[category] || {})
    });
  }
  try {
    const result = await withTimeout(
      () => handler(input.arguments || {}, ctx),
      getToolTimeoutMs(category, input.tool),
      `${category}.${input.tool}`
    );
    return result?.ok === false ? result : ok(result);
  } catch (error) {
    return fail(error, "TOOL_FAILED", { category, tool: input.tool });
  }
}

app.get("/health", asyncHandler(async (_req, res) => {
  res.json(ok({
    version: VERSION,
    workspaceRoot: WORKSPACE_ROOT,
    process: "local-codex-gpt-action",
    access: {
      allowOutsideWorkspaceRead: ALLOW_OUTSIDE_WORKSPACE_READ,
      allowOutsideWorkspaceWrite: ALLOW_OUTSIDE_WORKSPACE_WRITE,
      commandRestrictToWorkspace: COMMAND_RESTRICT_TO_WORKSPACE,
      commandBlocklistDisabled: DISABLE_COMMAND_BLOCKLIST
    }
  }));
}));

app.get("/openapi.json", (req, res) => {
  res.json(buildOpenApi(getPublicBaseUrl(req)));
});

app.post("/api/tools/:category", requireAuth, asyncHandler(async (req, res) => {
  const result = await dispatchTool(req.params.category, req.body, { req });
  res.status(result.ok ? 200 : 400).json(result);
}));

// Backwards-compatible endpoints. They are intentionally omitted from OpenAPI.
app.use("/api", requireAuth);
app.post("/api/fs/list", asyncHandler(async (req, res) => res.json(await fsList(req.body))));
app.post("/api/fs/read", asyncHandler(async (req, res) => res.json(await fsRead(req.body))));
app.post("/api/fs/write", asyncHandler(async (req, res) => res.json(await fsWrite(req.body))));
app.post("/api/fs/replace", asyncHandler(async (req, res) => res.json(await fsReplace(req.body))));
app.post("/api/fs/mkdir", asyncHandler(async (req, res) => res.json(await fsMkdir(req.body))));
app.post("/api/fs/delete", asyncHandler(async (req, res) => res.json(await fsDelete(req.body))));
app.post("/api/fs/apply-patch", asyncHandler(async (req, res) => res.json(await fsApplyPatch(req.body))));
app.post("/api/git/status", asyncHandler(async (req, res) => res.json(await gitStatus(req.body))));
app.post("/api/command/run", asyncHandler(async (req, res) => res.json(await commandRun(req.body))));

app.use((error, _req, res, _next) => {
  if (error instanceof z.ZodError) {
    res.status(400).json(fail("Invalid request body.", "BAD_REQUEST", { issues: error.errors }));
    return;
  }
  res.status(400).json(fail(error, "REQUEST_FAILED"));
});

app.listen(PORT, HOST, () => {
  console.log(`Local GPT Action Runtime v${VERSION} listening at http://${HOST}:${PORT}`);
  console.log(`Workspace root: ${WORKSPACE_ROOT}`);
});

function toolRequestBody(description) {
  return {
    required: true,
    content: {
      "application/json": {
        schema: {
          type: "object",
          required: ["tool"],
          properties: {
            tool: { type: "string", description },
            arguments: { type: "object", additionalProperties: true, default: {} }
          }
        }
      }
    }
  };
}

function buildOpenApi(serverUrl) {
  const bearer = [{ bearerAuth: [] }];
  const json = { "200": { description: "Tool result." } };
  return {
    openapi: "3.1.0",
    info: {
      title: "Local Computer Manager Action Runtime",
      version: VERSION,
      description: "A compact GPT Action runtime for local computer file, project, system, task, and command tools."
    },
    servers: [{ url: serverUrl }],
    components: {
      securitySchemes: {
        bearerAuth: { type: "http", scheme: "bearer" }
      }
    },
    paths: {
      "/health": {
        get: {
          operationId: "getHealth",
          summary: "Check runtime health and access scope.",
          "x-openai-isConsequential": false,
          responses: { "200": { description: "Runtime health." } }
        }
      },
      "/api/tools/fs": {
        post: {
          operationId: "fsTools",
          summary: "Use file system tools.",
          description: "Available tools: list {path, recursive, maxEntries}; read {path, maxBytes}; write {path, content, createDirs}; replace {path, oldText, newText, replaceAll}; mkdir {path}; delete {path, recursive}; applyPatch {patch}.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: toolRequestBody("One of: list, read, write, replace, mkdir, delete, applyPatch"),
          responses: json
        }
      },
      "/api/tools/git": {
        post: {
          operationId: "gitTools",
          summary: "Use git tools.",
          description: "Available tools: status {cwd, porcelain}; diff {cwd, maxBytes}; log {cwd, maxCount}.",
          "x-openai-isConsequential": false,
          security: bearer,
          requestBody: toolRequestBody("One of: status, diff, log"),
          responses: json
        }
      },
      "/api/tools/command": {
        post: {
          operationId: "commandTools",
          summary: "Run PowerShell commands.",
          description: "Available tools: run {command, cwd, timeoutMs}. This is high risk and can modify the computer.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: toolRequestBody("One of: run"),
          responses: json
        }
      },
      "/api/tools/system": {
        post: {
          operationId: "systemTools",
          summary: "Use system diagnostic tools.",
          description: "Available tools: health {}; processes {limit}; startup {}; services {}; ports {}; network {}; diskUsage {path, depth, maxEntries, maxVisited}; toolchain {}.",
          "x-openai-isConsequential": false,
          security: bearer,
          requestBody: toolRequestBody("One of: health, processes, startup, services, ports, network, diskUsage, toolchain"),
          responses: json
        }
      },
      "/api/tools/files": {
        post: {
          operationId: "fileManagerTools",
          summary: "Use file manager tools.",
          description: "Available tools: search {roots, query, extensions, modifiedAfter, modifiedBefore, maxResults, maxDepth, maxVisited}; metadata {path, includeHash}; recent {roots, extensions, query, maxResults, maxDepth, maxVisited, modifiedAfter, modifiedBefore}; export {path, expiresMinutes, allowLargeFile}; listExports {}; deleteExport {exportId}; cleanupExpiredExports {includeUnexpired}.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: toolRequestBody("One of: search, metadata, recent, export, listExports, deleteExport, cleanupExpiredExports"),
          responses: json
        }
      },
      "/api/tools/projects": {
        post: {
          operationId: "projectTools",
          summary: "Use project discovery tools.",
          description: "Available tools: list {roots, maxDepth, maxResults, includeGitStatus}; inspect {path, includeGitStatus}; gitStatusAll {roots, maxDepth, maxResults}.",
          "x-openai-isConsequential": false,
          security: bearer,
          requestBody: toolRequestBody("One of: list, inspect, gitStatusAll"),
          responses: json
        }
      },
      "/api/tools/tasks": {
        post: {
          operationId: "taskTools",
          summary: "Use background task tools.",
          description: "Available tools: start {command, cwd, timeoutMs}; list {}; logs {taskId, maxBytes}; stop {taskId}.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: toolRequestBody("One of: start, list, logs, stop"),
          responses: json
        }
      },
      "/api/tools/ops": {
        post: {
          operationId: "operationLogTools",
          summary: "Use operation catalog and audit log tools.",
          description: "Available tools: catalog {}; log {maxEntries}.",
          "x-openai-isConsequential": false,
          security: bearer,
          requestBody: toolRequestBody("One of: catalog, log"),
          responses: json
        }
      }
    }
  };
}
