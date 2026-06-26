import crypto from "node:crypto";
import express from "express";
import helmet from "helmet";
import { z } from "zod";
import {
  EXPORTS_DIR,
  HOST,
  PORT,
  VERSION,
  commandRun,
  dispatchSingleTool,
  dispatchTool,
  fail,
  fsApplyPatch,
  fsDelete,
  fsList,
  fsMkdir,
  fsRead,
  fsReplace,
  fsWrite,
  getPublicBaseUrl,
  getRuntimeHealth,
  gitStatus
} from "./runtime.js";
import { createMcpRouter } from "./mcp.js";

const ACTION_TOKEN = process.env.ACTION_TOKEN || "";
const MCP_PATH_SECRET = process.env.MCP_PATH_SECRET || "";
const ENABLE_MCP = !["0", "false", "no", "off"].includes(String(process.env.ENABLE_MCP || "").toLowerCase());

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

app.get("/health", asyncHandler(async (_req, res) => {
  res.json(getRuntimeHealth());
}));

app.get("/openapi.json", (req, res) => {
  res.json(buildOpenApi(getPublicBaseUrl(req)));
});

app.post("/api/tools/:category", requireAuth, asyncHandler(async (req, res) => {
  const result = await dispatchTool(req.params.category, req.body, { req });
  res.status(result.ok ? 200 : 400).json(result);
}));

app.post("/api/tool", requireAuth, asyncHandler(async (req, res) => {
  const result = await dispatchSingleTool(req.body, { req });
  res.status(result.ok ? 200 : 400).json(result);
}));

if (ENABLE_MCP && MCP_PATH_SECRET) {
  app.use(`/mcp/${MCP_PATH_SECRET}`, createMcpRouter({ dispatchTool, getRuntimeHealth }));
  app.use(`/sse/${MCP_PATH_SECRET}`, createMcpRouter({ dispatchTool, getRuntimeHealth }));
} else {
  app.all(["/mcp", "/mcp/*", "/sse", "/sse/*"], (_req, res) => {
    res.status(404).json({
      ok: false,
      error: "MCP endpoint is disabled. Set ENABLE_MCP=true and MCP_PATH_SECRET to enable it.",
      code: "MCP_DISABLED"
    });
  });
}

app.all(["/mcp", "/sse"], (_req, res) => {
  res.status(404).json({ ok: false, error: "MCP requires the secret path segment.", code: "MCP_SECRET_REQUIRED" });
});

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
  console.log(`MCP endpoint: ${ENABLE_MCP ? "enabled at /mcp" : "disabled"}`);
});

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
      },
      schemas: {}
    },
    paths: {
      "/api/tool": {
        post: {
          operationId: "runTool",
          summary: "Run one local computer tool.",
          description: "Single entry point. Pass argumentsJson as a JSON string.",
          "x-openai-isConsequential": true,
          security: bearer,
          requestBody: {
            required: true,
            content: {
              "application/json": {
                schema: {
                  type: "object",
                  required: ["category", "tool"],
                  additionalProperties: false,
                  properties: {
                    category: {
                      type: "string",
                      enum: ["fs", "git", "command", "system", "files", "projects", "tasks", "ops"],
                      description: "Tool category."
                    },
                    tool: {
                      type: "string",
                      description: "Tool name inside the selected category."
                    },
                    argumentsJson: {
                      type: "string",
                      description: "JSON string of arguments for the selected tool. Use {} if no arguments are needed."
                    }
                  }
                },
                examples: {
                  systemHealth: {
                    summary: "system health",
                    value: { category: "system", tool: "health", argumentsJson: "{}" }
                  },
                  fsRead: {
                    summary: "read a file",
                    value: { category: "fs", tool: "read", argumentsJson: "{\"path\":\"D:\\\\MY_GPT\\\\package.json\"}" }
                  },
                  projectsInspect: {
                    summary: "inspect a project",
                    value: { category: "projects", tool: "inspect", argumentsJson: "{\"path\":\"D:\\\\MY_GPT\"}" }
                  },
                  commandRun: {
                    summary: "run a command",
                    value: { category: "command", tool: "run", argumentsJson: "{\"cwd\":\"D:\\\\MY_GPT\",\"command\":\"npm run check\"}" }
                  }
                }
              }
            }
          },
          responses: json
        }
      }
    }
  };
}
