import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";
import { spawn } from "node:child_process";
import express from "express";
import helmet from "helmet";
import { z } from "zod";

const PORT = Number(process.env.PORT || 8765);
const HOST = process.env.HOST || "127.0.0.1";
const WORKSPACE_ROOT = path.resolve(process.env.WORKSPACE_ROOT || process.cwd());
const ACTION_TOKEN = process.env.ACTION_TOKEN || "";
const MAX_READ_BYTES = Number(process.env.MAX_READ_BYTES || 200_000);
const MAX_COMMAND_OUTPUT_BYTES = Number(process.env.MAX_COMMAND_OUTPUT_BYTES || 200_000);
const COMMAND_TIMEOUT_MS = Number(process.env.COMMAND_TIMEOUT_MS || 30_000);
const ALLOW_OUTSIDE_WORKSPACE_READ = parseBoolean(process.env.ALLOW_OUTSIDE_WORKSPACE_READ, false);
const ALLOW_OUTSIDE_WORKSPACE_WRITE = parseBoolean(process.env.ALLOW_OUTSIDE_WORKSPACE_WRITE, false);
const COMMAND_RESTRICT_TO_WORKSPACE = parseBoolean(process.env.COMMAND_RESTRICT_TO_WORKSPACE, true);
const DISABLE_COMMAND_BLOCKLIST = parseBoolean(process.env.DISABLE_COMMAND_BLOCKLIST, false);
const PROTECTED_PATHS = new Set(
  (process.env.PROTECTED_PATHS || ".env,.env.example,.git,cloud_server_key")
    .split(",")
    .map((item) => item.trim().replaceAll("\\", "/").toLowerCase())
    .filter(Boolean)
);
const PROTECTED_BASENAMES = new Set(
  (process.env.PROTECTED_BASENAMES || ".env,.env.example,cloud_server_key")
    .split(",")
    .map((item) => item.trim().toLowerCase())
    .filter(Boolean)
);

if (!ACTION_TOKEN || ACTION_TOKEN === "replace-with-a-long-random-token") {
  console.error("ACTION_TOKEN must be set to a long random value.");
  process.exit(1);
}

function parseBoolean(value, defaultValue) {
  if (value === undefined || value === "") return defaultValue;
  return ["1", "true", "yes", "on"].includes(String(value).toLowerCase());
}

const app = express();
app.set("trust proxy", true);
app.use(helmet({ contentSecurityPolicy: false }));
app.use(express.json({ limit: "1mb" }));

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
  res.status(401).json({ error: "Missing or invalid bearer token." });
}

function resolvePath(inputPath = ".", options = {}) {
  const { allowOutsideWorkspace = false } = options;
  const normalized = String(inputPath || ".").replaceAll("\\", path.sep);
  const absolute = path.isAbsolute(normalized)
    ? path.resolve(normalized)
    : path.resolve(WORKSPACE_ROOT, normalized);
  const relative = path.relative(WORKSPACE_ROOT, absolute);
  if (!allowOutsideWorkspace && (relative.startsWith("..") || path.isAbsolute(relative))) {
    throw new Error(`Path escapes workspace: ${inputPath}`);
  }
  assertNotProtected(absolute);
  return absolute;
}

function resolveReadPath(inputPath = ".") {
  return resolvePath(inputPath, { allowOutsideWorkspace: ALLOW_OUTSIDE_WORKSPACE_READ });
}

function resolveWritePath(inputPath = ".") {
  return resolvePath(inputPath, { allowOutsideWorkspace: ALLOW_OUTSIDE_WORKSPACE_WRITE });
}

function resolveCommandCwd(inputPath = ".") {
  return resolvePath(inputPath, { allowOutsideWorkspace: !COMMAND_RESTRICT_TO_WORKSPACE });
}

function toWorkspacePath(absolutePath) {
  const relative = path.relative(WORKSPACE_ROOT, absolutePath);
  if (relative.startsWith("..") || path.isAbsolute(relative)) {
    return absolutePath;
  }
  return relative || ".";
}

function normalizeWorkspacePath(absolutePath) {
  return toWorkspacePath(absolutePath).replaceAll("\\", "/").toLowerCase();
}

function isProtectedPath(absolutePath) {
  if (PROTECTED_BASENAMES.has(path.basename(absolutePath).toLowerCase())) {
    return true;
  }
  const workspacePath = normalizeWorkspacePath(absolutePath);
  return PROTECTED_PATHS.has(workspacePath) || [...PROTECTED_PATHS].some((protectedPath) => {
    return workspacePath.startsWith(`${protectedPath}/`);
  });
}

function assertNotProtected(absolutePath) {
  if (isProtectedPath(absolutePath)) {
    throw new Error(`Path is protected from GPT Action access: ${toWorkspacePath(absolutePath)}`);
  }
}

async function statForEntry(absolutePath) {
  const stat = await fs.stat(absolutePath);
  return {
    path: toWorkspacePath(absolutePath),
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

function validateCommand(command) {
  if (DISABLE_COMMAND_BLOCKLIST) return;
  for (const pattern of dangerousCommandPatterns) {
    if (pattern.test(command)) {
      throw new Error(`Command blocked by safety policy: ${pattern}`);
    }
  }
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

const listSchema = z.object({
  path: z.string().default("."),
  recursive: z.boolean().default(false),
  maxEntries: z.number().int().min(1).max(500).default(100)
});

const readSchema = z.object({
  path: z.string(),
  maxBytes: z.number().int().min(1).max(1_000_000).optional()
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

const mkdirSchema = z.object({
  path: z.string()
});

const deleteSchema = z.object({
  path: z.string(),
  recursive: z.boolean().default(false)
});

const commandSchema = z.object({
  command: z.string().min(1).max(4000),
  cwd: z.string().default("."),
  timeoutMs: z.number().int().min(1000).max(120000).optional()
});

const applyPatchSchema = z.object({
  patch: z.string().min(1).max(500_000)
});

const gitStatusSchema = z.object({
  porcelain: z.boolean().default(false)
});

app.get("/health", (_req, res) => {
  res.json({
    ok: true,
    workspaceRoot: WORKSPACE_ROOT,
    process: "local-codex-gpt-action",
    access: {
      allowOutsideWorkspaceRead: ALLOW_OUTSIDE_WORKSPACE_READ,
      allowOutsideWorkspaceWrite: ALLOW_OUTSIDE_WORKSPACE_WRITE,
      commandRestrictToWorkspace: COMMAND_RESTRICT_TO_WORKSPACE,
      commandBlocklistDisabled: DISABLE_COMMAND_BLOCKLIST
    }
  });
});

app.get("/openapi.json", (req, res) => {
  const proto = req.get("x-forwarded-proto") || req.protocol;
  const host = req.get("x-forwarded-host") || req.get("host");
  res.json(buildOpenApi(`${proto}://${host}`));
});

app.use("/api", requireAuth);

app.post("/api/fs/list", asyncHandler(async (req, res) => {
  const input = listSchema.parse(req.body);
  const root = resolveReadPath(input.path);
  const entries = [];

  async function walk(dir) {
    const dirents = await fs.readdir(dir, { withFileTypes: true });
    for (const dirent of dirents) {
      if (entries.length >= input.maxEntries) return;
      const absolute = path.join(dir, dirent.name);
      if (isProtectedPath(absolute)) continue;
      entries.push(await statForEntry(absolute));
      if (input.recursive && dirent.isDirectory()) {
        await walk(absolute);
      }
    }
  }

  const stat = await fs.stat(root);
  if (!stat.isDirectory()) {
    res.json({ root: await statForEntry(root), entries: [] });
    return;
  }

  await walk(root);
  res.json({ root: toWorkspacePath(root), entries, truncated: entries.length >= input.maxEntries });
}));

app.post("/api/fs/read", asyncHandler(async (req, res) => {
  const input = readSchema.parse(req.body);
  const absolute = resolveReadPath(input.path);
  const buffer = await fs.readFile(absolute);
  const { text, truncated } = truncateBuffer(buffer, input.maxBytes || MAX_READ_BYTES);
  res.json({ path: toWorkspacePath(absolute), content: text, truncated, size: buffer.length });
}));

app.post("/api/fs/write", asyncHandler(async (req, res) => {
  const input = writeSchema.parse(req.body);
  const absolute = resolveWritePath(input.path);
  if (input.createDirs) {
    await fs.mkdir(path.dirname(absolute), { recursive: true });
  }
  await fs.writeFile(absolute, input.content, "utf8");
  res.json({ ok: true, entry: await statForEntry(absolute) });
}));

app.post("/api/fs/replace", asyncHandler(async (req, res) => {
  const input = replaceSchema.parse(req.body);
  const absolute = resolveWritePath(input.path);
  const before = await fs.readFile(absolute, "utf8");
  const count = input.replaceAll ? before.split(input.oldText).length - 1 : before.includes(input.oldText) ? 1 : 0;
  if (count === 0) {
    res.status(409).json({ error: "oldText was not found.", path: toWorkspacePath(absolute) });
    return;
  }
  const after = input.replaceAll
    ? before.split(input.oldText).join(input.newText)
    : before.replace(input.oldText, input.newText);
  await fs.writeFile(absolute, after, "utf8");
  res.json({ ok: true, path: toWorkspacePath(absolute), replacements: count });
}));

app.post("/api/fs/mkdir", asyncHandler(async (req, res) => {
  const input = mkdirSchema.parse(req.body);
  const absolute = resolveWritePath(input.path);
  await fs.mkdir(absolute, { recursive: true });
  res.json({ ok: true, entry: await statForEntry(absolute) });
}));

app.post("/api/fs/delete", asyncHandler(async (req, res) => {
  const input = deleteSchema.parse(req.body);
  const absolute = resolveWritePath(input.path);
  if (absolute === WORKSPACE_ROOT) {
    res.status(400).json({ error: "Refusing to delete the workspace root." });
    return;
  }
  await fs.rm(absolute, { recursive: input.recursive, force: false });
  res.json({ ok: true, path: toWorkspacePath(absolute) });
}));

app.post("/api/fs/apply-patch", asyncHandler(async (req, res) => {
  const input = applyPatchSchema.parse(req.body);
  validatePatchPaths(input.patch);

  const result = await new Promise((resolve) => {
    const child = spawn("git", ["apply", "--whitespace=nowarn", "-"], {
      cwd: WORKSPACE_ROOT,
      windowsHide: true
    });
    const stdout = [];
    const stderr = [];

    child.stdout.on("data", (chunk) => stdout.push(Buffer.from(chunk)));
    child.stderr.on("data", (chunk) => stderr.push(Buffer.from(chunk)));
    child.on("close", (code, signal) => {
      resolve({
        code,
        signal,
        stdout: Buffer.concat(stdout).toString("utf8"),
        stderr: Buffer.concat(stderr).toString("utf8")
      });
    });
    child.stdin.end(input.patch);
  });

  if (result.code !== 0) {
    res.status(409).json({ error: "Patch did not apply cleanly.", ...result });
    return;
  }

  res.json({ ok: true, ...result });
}));

app.post("/api/git/status", asyncHandler(async (req, res) => {
  const input = gitStatusSchema.parse(req.body || {});
  const args = input.porcelain ? ["status", "--porcelain=v1", "--branch"] : ["status", "--short", "--branch"];
  const result = await runProcess("git", args, WORKSPACE_ROOT);
  res.json({
    ok: result.code === 0,
    command: `git ${args.join(" ")}`,
    ...result
  });
}));

app.post("/api/command/run", asyncHandler(async (req, res) => {
  const input = commandSchema.parse(req.body);
  validateCommand(input.command);
  const cwd = resolveCommandCwd(input.cwd);
  const timeoutMs = input.timeoutMs || COMMAND_TIMEOUT_MS;

  const result = await new Promise((resolve) => {
    const child = spawn("powershell.exe", ["-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", input.command], {
      cwd,
      windowsHide: true
    });
    const stdout = [];
    const stderr = [];
    let timedOut = false;

    const timer = setTimeout(() => {
      timedOut = true;
      child.kill();
    }, timeoutMs);

    child.stdout.on("data", (chunk) => stdout.push(Buffer.from(chunk)));
    child.stderr.on("data", (chunk) => stderr.push(Buffer.from(chunk)));
    child.on("close", (code, signal) => {
      clearTimeout(timer);
      const out = truncateBuffer(Buffer.concat(stdout), MAX_COMMAND_OUTPUT_BYTES);
      const err = truncateBuffer(Buffer.concat(stderr), MAX_COMMAND_OUTPUT_BYTES);
      resolve({
        code,
        signal,
        timedOut,
        stdout: out.text,
        stderr: err.text,
        stdoutTruncated: out.truncated,
        stderrTruncated: err.truncated
      });
    });
  });

  res.json({ cwd: toWorkspacePath(cwd), command: input.command, ...result });
}));

function runProcess(file, args, cwd, stdin = null) {
  return new Promise((resolve) => {
    const child = spawn(file, args, { cwd, windowsHide: true });
    const stdout = [];
    const stderr = [];

    child.stdout.on("data", (chunk) => stdout.push(Buffer.from(chunk)));
    child.stderr.on("data", (chunk) => stderr.push(Buffer.from(chunk)));
    child.on("close", (code, signal) => {
      const out = truncateBuffer(Buffer.concat(stdout), MAX_COMMAND_OUTPUT_BYTES);
      const err = truncateBuffer(Buffer.concat(stderr), MAX_COMMAND_OUTPUT_BYTES);
      resolve({
        code,
        signal,
        stdout: out.text,
        stderr: err.text,
        stdoutTruncated: out.truncated,
        stderrTruncated: err.truncated
      });
    });

    if (stdin !== null) {
      child.stdin.end(stdin);
    }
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
  for (const filePath of paths) {
    resolveWritePath(filePath);
  }
}

app.use((error, _req, res, _next) => {
  if (error instanceof z.ZodError) {
    res.status(400).json({ error: "Invalid request body.", details: error.errors });
    return;
  }
  res.status(400).json({ error: error.message || "Request failed." });
});

app.listen(PORT, HOST, () => {
  console.log(`Local GPT Action server listening at http://${HOST}:${PORT}`);
  console.log(`Workspace root: ${WORKSPACE_ROOT}`);
});

function buildOpenApi(serverUrl) {
  const bearer = [{ bearerAuth: [] }];
  return {
    openapi: "3.1.0",
    info: {
      title: "Local Codex GPT Action",
      version: "0.1.0",
      description: "Operate on a bounded local workspace: list/read/write/edit/delete files and run PowerShell commands."
    },
    servers: [{ url: serverUrl }],
    components: {
      securitySchemes: {
        bearerAuth: {
          type: "http",
          scheme: "bearer"
        }
      },
      schemas: {
        FileEntry: {
          type: "object",
          properties: {
            path: { type: "string" },
            type: { type: "string", enum: ["file", "directory", "other"] },
            size: { type: "number" },
            modifiedAt: { type: "string" }
          }
        }
      }
    },
    paths: {
      "/health": {
        get: {
          operationId: "getHealth",
          summary: "Check whether the local action server is online.",
          "x-openai-isConsequential": false,
          responses: { "200": { description: "Server health." } }
        }
      },
      "/api/fs/list": {
        post: {
          operationId: "listWorkspaceFiles",
          summary: "List files and directories inside the configured workspace.",
          "x-openai-isConsequential": false,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            properties: {
              path: { type: "string", default: "." },
              recursive: { type: "boolean", default: false },
              maxEntries: { type: "integer", minimum: 1, maximum: 500, default: 100 }
            }
          }),
          responses: { "200": { description: "Directory listing." } }
        }
      },
      "/api/fs/read": {
        post: {
          operationId: "readWorkspaceFile",
          summary: "Read a UTF-8 file inside the configured workspace.",
          "x-openai-isConsequential": false,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            required: ["path"],
            properties: {
              path: { type: "string" },
              maxBytes: { type: "integer", minimum: 1, maximum: 1000000 }
            }
          }),
          responses: { "200": { description: "File contents." } }
        }
      },
      "/api/fs/write": {
        post: {
          operationId: "writeWorkspaceFile",
          summary: "Create or overwrite a UTF-8 file inside the configured workspace.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            required: ["path", "content"],
            properties: {
              path: { type: "string" },
              content: { type: "string" },
              createDirs: { type: "boolean", default: true }
            }
          }),
          responses: { "200": { description: "Write result." } }
        }
      },
      "/api/fs/replace": {
        post: {
          operationId: "replaceInWorkspaceFile",
          summary: "Replace exact text inside a UTF-8 workspace file.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            required: ["path", "oldText", "newText"],
            properties: {
              path: { type: "string" },
              oldText: { type: "string" },
              newText: { type: "string" },
              replaceAll: { type: "boolean", default: false }
            }
          }),
          responses: { "200": { description: "Replace result." } }
        }
      },
      "/api/fs/mkdir": {
        post: {
          operationId: "makeWorkspaceDirectory",
          summary: "Create a directory inside the configured workspace.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            required: ["path"],
            properties: { path: { type: "string" } }
          }),
          responses: { "200": { description: "Directory creation result." } }
        }
      },
      "/api/fs/delete": {
        post: {
          operationId: "deleteWorkspacePath",
          summary: "Delete a file or directory inside the configured workspace.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            required: ["path"],
            properties: {
              path: { type: "string" },
              recursive: { type: "boolean", default: false }
            }
          }),
          responses: { "200": { description: "Delete result." } }
        }
      },
      "/api/fs/apply-patch": {
        post: {
          operationId: "applyWorkspacePatch",
          summary: "Apply a unified diff patch inside the configured workspace.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            required: ["patch"],
            properties: {
              patch: { type: "string", description: "A unified diff compatible with git apply." }
            }
          }),
          responses: { "200": { description: "Patch application result." } }
        }
      },
      "/api/git/status": {
        post: {
          operationId: "getGitStatus",
          summary: "Get git status for the configured workspace without running arbitrary commands.",
          "x-openai-isConsequential": false,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            properties: {
              porcelain: { type: "boolean", default: false }
            }
          }),
          responses: { "200": { description: "Git status result." } }
        }
      },
      "/api/command/run": {
        post: {
          operationId: "runWorkspaceCommand",
          summary: "Run a PowerShell command inside the configured workspace.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: jsonBody({
            type: "object",
            required: ["command"],
            properties: {
              command: { type: "string" },
              cwd: { type: "string", default: "." },
              timeoutMs: { type: "integer", minimum: 1000, maximum: 120000 }
            }
          }),
          responses: { "200": { description: "Command execution result." } }
        }
      }
    }
  };
}

function jsonBody(schema) {
  return {
    required: true,
    content: {
      "application/json": {
        schema
      }
    }
  };
}
