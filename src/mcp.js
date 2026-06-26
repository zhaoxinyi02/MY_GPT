import express from "express";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { z } from "zod";
import { VERSION } from "./runtime.js";

const ENABLE_MCP_WRITE_TOOLS = ["1", "true", "yes", "on"].includes(String(process.env.ENABLE_MCP_WRITE_TOOLS || "").toLowerCase());
const ENABLE_MCP_COMMAND_TOOLS = ["1", "true", "yes", "on"].includes(String(process.env.ENABLE_MCP_COMMAND_TOOLS || "").toLowerCase());

const READ_ONLY_TOOLS = [
  {
    name: "computer_health",
    title: "Computer Health",
    description: "Use this when you need runtime, system, memory, disk, and process health.",
    category: "system",
    tool: "health",
    inputSchema: {},
    annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: false }
  },
  {
    name: "list_files",
    title: "List Files",
    description: "Use this when you need to list files in a directory.",
    category: "fs",
    tool: "list",
    inputSchema: {
      path: z.string().optional().describe("Directory or file path."),
      recursive: z.boolean().optional().describe("Whether to recursively list descendants."),
      maxEntries: z.number().int().min(1).max(1000).optional().describe("Maximum entries to return.")
    },
    annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: true }
  },
  {
    name: "read_file",
    title: "Read File",
    description: "Use this when you need to read a non-protected local file.",
    category: "fs",
    tool: "read",
    inputSchema: {
      path: z.string().describe("File path to read."),
      maxBytes: z.number().int().min(1).max(2000000).optional().describe("Maximum bytes to read.")
    },
    annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: true }
  },
  {
    name: "search_files",
    title: "Search Files",
    description: "Use this when you need to search file names with bounded traversal.",
    category: "files",
    tool: "search",
    inputSchema: {
      roots: z.array(z.string()).min(1).max(20).optional().describe("Root directories to search."),
      query: z.string().optional().describe("Case-insensitive file-name query."),
      extensions: z.array(z.string()).max(50).optional().describe("File extensions without dots."),
      maxResults: z.number().int().min(1).max(500).optional(),
      maxDepth: z.number().int().min(0).max(12).optional(),
      maxVisited: z.number().int().min(1).max(100000).optional()
    },
    annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: true }
  },
  {
    name: "file_metadata",
    title: "File Metadata",
    description: "Use this when you need metadata for a non-protected file.",
    category: "files",
    tool: "metadata",
    inputSchema: {
      path: z.string().describe("File path to inspect."),
      includeHash: z.boolean().optional().describe("Whether to include a SHA-256 file hash.")
    },
    annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: true }
  },
  {
    name: "git_status",
    title: "Git Status",
    description: "Use this when you need git status for a local repository.",
    category: "git",
    tool: "status",
    inputSchema: {
      cwd: z.string().optional().describe("Repository working directory."),
      porcelain: z.boolean().optional().describe("Return porcelain status format.")
    },
    annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: true }
  },
  {
    name: "list_projects",
    title: "List Projects",
    description: "Use this when you need to discover local projects with bounded traversal.",
    category: "projects",
    tool: "list",
    inputSchema: {
      roots: z.array(z.string()).min(1).max(20).optional(),
      maxDepth: z.number().int().min(0).max(8).optional(),
      maxResults: z.number().int().min(1).max(300).optional(),
      includeGitStatus: z.boolean().optional()
    },
    annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: true }
  },
  {
    name: "inspect_project",
    title: "Inspect Project",
    description: "Use this when you need to inspect one local project.",
    category: "projects",
    tool: "inspect",
    inputSchema: {
      path: z.string().describe("Project directory path."),
      includeGitStatus: z.boolean().optional().describe("Whether to include git status.")
    },
    annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: true }
  }
];

const WRITE_TOOLS = [
  {
    name: "write_file",
    title: "Write File",
    description: "Use this when you need to create or overwrite a local file.",
    category: "fs",
    tool: "write",
    inputSchema: {
      path: z.string().describe("File path to write."),
      content: z.string().describe("Text content to write."),
      createDirs: z.boolean().optional().describe("Create parent directories if needed.")
    },
    annotations: { readOnlyHint: false, destructiveHint: true, openWorldHint: true }
  },
  {
    name: "replace_in_file",
    title: "Replace In File",
    description: "Use this when you need to replace text inside a local file.",
    category: "fs",
    tool: "replace",
    inputSchema: {
      path: z.string().describe("File path to edit."),
      oldText: z.string().describe("Exact text to replace."),
      newText: z.string().describe("Replacement text."),
      replaceAll: z.boolean().optional().describe("Replace all occurrences.")
    },
    annotations: { readOnlyHint: false, destructiveHint: true, openWorldHint: true }
  },
  {
    name: "apply_patch",
    title: "Apply Patch",
    description: "Use this when you need to apply a git-style patch to local files.",
    category: "fs",
    tool: "applyPatch",
    inputSchema: {
      patch: z.string().describe("Unified diff patch text.")
    },
    annotations: { readOnlyHint: false, destructiveHint: true, openWorldHint: true }
  }
];

const COMMAND_TOOLS = [
  {
    name: "run_command",
    title: "Run PowerShell Command",
    description: "Use this when you need to run a PowerShell command on the local computer.",
    category: "command",
    tool: "run",
    inputSchema: {
      command: z.string().describe("PowerShell command to run."),
      cwd: z.string().optional().describe("Working directory."),
      timeoutMs: z.number().int().min(1000).max(300000).optional().describe("Timeout in milliseconds.")
    },
    annotations: { readOnlyHint: false, destructiveHint: true, openWorldHint: true }
  }
];

const MCP_TOOLS = [
  ...READ_ONLY_TOOLS,
  ...(ENABLE_MCP_WRITE_TOOLS ? WRITE_TOOLS : []),
  ...(ENABLE_MCP_COMMAND_TOOLS ? COMMAND_TOOLS : [])
];

export function createMcpRouter({ dispatchTool }) {
  const router = express.Router();

  router.get("/", (_req, res) => {
    res.json({
      ok: true,
      transport: "streamable-http",
      name: "local-computer-manager",
      version: VERSION
    });
  });

  router.post("/", async (req, res) => {
    const server = createServer({ dispatchTool });
    const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined });
    try {
      await server.connect(transport);
      await transport.handleRequest(req, res, req.body);
      res.on("close", () => {
        transport.close();
        server.close();
      });
    } catch (error) {
      console.error("MCP request failed:", error);
      if (!res.headersSent) {
        res.status(500).json({
          jsonrpc: "2.0",
          error: { code: -32603, message: "Internal server error" },
          id: null
        });
      }
    }
  });

  router.get("/messages", (_req, res) => {
    res.status(405).json({ error: "SSE transport is not enabled. Use Streamable HTTP POST on this MCP URL." });
  });

  return router;
}

function createServer({ dispatchTool }) {
  const server = new McpServer(
    { name: "local-computer-manager", version: VERSION },
    { capabilities: { tools: {} } }
  );

  for (const toolDef of MCP_TOOLS) {
    server.registerTool(
      toolDef.name,
      {
        title: toolDef.title,
        description: toolDef.description,
        inputSchema: toolDef.inputSchema,
        annotations: toolDef.annotations
      },
      async (args) => {
        const result = await dispatchTool(
          toolDef.category,
          { tool: toolDef.tool, arguments: args || {} },
          {}
        );
        return {
          isError: !result.ok,
          content: [{ type: "text", text: JSON.stringify(result, null, 2) }],
          structuredContent: result
        };
      }
    );
  }

  return server;
}
