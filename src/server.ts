import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { join } from "node:path";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { z } from "zod";
import { SessionsApi } from "./api.js";
import { VERSION } from "./version.js";
import { createTokenReader } from "./credentials.js";
import { defaultDiscoveryDeps } from "./discovery.js";
import { fileRegistry } from "./registry.js";
import { DEFAULT_TASK_LABELS, type TaskLabels } from "./run.js";
import {
  ALLOWED_PERMISSION_MODES, archiveSession, deleteSession, listInstances, listSessions,
  readSession, sendMessage, sessionStatus, setModel, spawnSession, unarchiveSession, waitForIdle, type ToolDeps,
} from "./tools.js";

export interface ServerConfig {
  port: number;
  host: string;
  credentialsPath: string;
  claudeConfigDir: string;
  maxSpawned: number;
  /** Where the spawn registry lives; shared by the server and the CLI. */
  stateDir: string;
  /** What `claude-sessions run` remembers about the last run of each task. */
  taskStateDir: string;
  /** Tag and title of the sessions `claude-sessions run` starts. */
  taskLabels: TaskLabels;
}

export function loadConfig(env: NodeJS.ProcessEnv): ServerConfig {
  const home = env.HOME ?? "";
  const host = env.HOST ?? "127.0.0.1";
  if (host !== "127.0.0.1" && host !== "localhost" && host !== "::1") {
    throw new Error(
      `Refusing to bind ${host}: this server spawns agents and is meant for the loopback interface only.`,
    );
  }
  const ownState = join(env.XDG_STATE_HOME || join(home, ".local", "state"), "claude-sessions-mcp");
  const claudeConfigDir = env.CLAUDE_CONFIG_DIR ?? join(home, ".claude");
  return {
    host,
    port: Number(env.PORT ?? 8765),
    credentialsPath: env.CLAUDE_CREDENTIALS_PATH ?? join(claudeConfigDir, ".credentials.json"),
    claudeConfigDir,
    maxSpawned: Number(env.CLAUDE_SESSIONS_MCP_MAX_SPAWNED ?? 6),
    stateDir: env.CLAUDE_SESSIONS_MCP_STATE_DIR ?? join(ownState, "spawned"),
    taskStateDir: join(ownState, "tasks"),
    taskLabels: {
      tag: env.CLAUDE_SESSIONS_TASK_TAG || DEFAULT_TASK_LABELS.tag,
      title: env.CLAUDE_SESSIONS_TASK_TITLE || DEFAULT_TASK_LABELS.title,
    },
  };
}

const asJson = (value: unknown) => ({
  content: [{ type: "text" as const, text: JSON.stringify(value, null, 2) }],
});

export function buildServer(deps: ToolDeps): McpServer {
  const server = new McpServer({ name: "claude-sessions-mcp", version: VERSION });

  server.registerTool("list_instances", {
    description: "Remote Control bridges running on this machine, with their environment ids and how many workers each has in use.",
    inputSchema: {},
  }, async () => asJson(await listInstances(deps)));

  server.registerTool("list_sessions", {
    description: "Sessions of one bridge, or of every bridge when no instance is named.",
    inputSchema: { instance: z.string().optional() },
  }, async (args) => asJson(await listSessions(deps, args)));

  server.registerTool("spawn_session", {
    description:
      "Start a new Claude Code session inside a running bridge and give it a first prompt. " +
      "The session belongs to that bridge: its worker runs under the bridge process and it " +
      "appears in the session list like any other. Effort defaults to medium; " +
      `permission_mode is one of ${ALLOWED_PERMISSION_MODES.join(", ")} (bypassPermissions is refused).`,
    inputSchema: {
      instance: z.string(),
      prompt: z.string(),
      title: z.string().optional(),
      effort: z.enum(["low", "medium", "high", "xhigh", "max"]).optional(),
      permission_mode: z.string().optional(),
      caller: z.string().optional().describe("Who is asking, recorded on the session as spawned-by"),
    },
  }, async (args) => asJson(await spawnSession(deps, args)));

  server.registerTool("send_message", {
    description:
      "Send a message to a live session, as if typed by its user. `delivered` means accepted by the " +
      "server, not read: the session may be archived before its next turn. An archived or a deleted " +
      "(or unknown) session is an error that says the message was not delivered; session_status tells " +
      "beforehand whether a session can be reached.",
    inputSchema: { session_id: z.string(), text: z.string() },
  }, async (args) => asJson(await sendMessage(deps, args)));

  server.registerTool("session_status", {
    description:
      "Whether one session can be reached, without sending anything: its state (`active`, `archived` " +
      "or `deleted`, which an id that never existed also reports), whether it has a worker, where " +
      "its turn stands, and `can_receive`.",
    inputSchema: { session_id: z.string() },
  }, async (args) => asJson(await sessionStatus(deps, args)));

  server.registerTool("set_model", {
    description: "Switch the model of a live session; takes effect from its next turn and starts none. Only when the user asked for it. The next turn re-reads the whole conversation without the prompt cache.",
    inputSchema: { session_id: z.string(), model: z.string().min(1) },
  }, async (args) => asJson(await setModel(deps, args)));

  server.registerTool("read_session", {
    description: "Recent events of a session, condensed to the conversation. Pass verbose for the machinery, cursor to continue.",
    inputSchema: {
      session_id: z.string(),
      limit: z.number().int().positive().max(200).optional(),
      cursor: z.string().optional(),
      verbose: z.boolean().optional(),
    },
  }, async (args) => asJson(await readSession(deps, args)));

  server.registerTool("wait_for_idle", {
    description:
      "Wait on the session's event stream until its current turn finishes, then return the answer, " +
      "stop reason, permission denials and cost. Returns an `outcome` saying why the wait ended: " +
      "`result` when the turn finished, `archived` or `deleted` when the session stopped and no " +
      "result can arrive, `timeout` when it is still working.",
    inputSchema: { session_id: z.string(), timeout_s: z.number().int().positive().max(3600).optional() },
  }, async (args) => asJson(await waitForIdle(deps, args)));

  server.registerTool("archive_session", {
    description: "Stop a session and free its slot on the bridge, keeping its history.",
    inputSchema: { session_id: z.string() },
  }, async (args) => asJson(await archiveSession(deps, args)));

  server.registerTool("unarchive_session", {
    description: "Return an archived session to active. This does NOT restart its worker — a client has to open the session for it to run again.",
    inputSchema: { session_id: z.string() },
  }, async (args) => asJson(await unarchiveSession(deps, args)));

  server.registerTool("delete_session", {
    description: "Delete a session and stop its worker.",
    inputSchema: { session_id: z.string() },
  }, async (args) => asJson(await deleteSession(deps, args)));

  return server;
}

/**
 * Host header values accepted when DNS-rebinding protection is on. The endpoint
 * is loopback-only by design, so the list is the loopback names with and
 * without the port rather than anything configurable.
 */
export function loopbackAllowedHosts(port: number): string[] {
  const names = ["127.0.0.1", "localhost", "[::1]", "::1"];
  return names.flatMap((name) => [name, `${name}:${port}`]);
}

const INTERNAL_ERROR_BODY = JSON.stringify({
  jsonrpc: "2.0",
  error: { code: -32603, message: "Internal server error" },
  id: null,
});

/**
 * One MCP server and one transport per POST. The SDK's stateless transport
 * refuses to be reused across requests, and this server keeps no state between
 * calls anyway, so the per-request pair is both what the SDK documents and what
 * the design asks for.
 */
export function createRequestHandler(
  deps: ToolDeps,
  options: { allowedHosts: string[] },
): (req: IncomingMessage, res: ServerResponse) => void {
  return (req, res) => {
    void handleRequest(deps, options, req, res);
  };
}

async function handleRequest(
  deps: ToolDeps,
  options: { allowedHosts: string[] },
  req: IncomingMessage,
  res: ServerResponse,
): Promise<void> {
  if (!req.url?.startsWith("/mcp")) {
    res.writeHead(404).end();
    return;
  }
  if (req.method !== "POST") {
    // Stateless: there is no session to attach a server-initiated stream to,
    // and nothing to DELETE.
    res.writeHead(405, { allow: "POST", "content-type": "application/json" })
      .end(JSON.stringify({
        jsonrpc: "2.0",
        error: { code: -32000, message: "Method not allowed: this endpoint is stateless and serves POST only." },
        id: null,
      }));
    return;
  }

  const server = buildServer(deps);
  const transport = new StreamableHTTPServerTransport({
    sessionIdGenerator: undefined,
    enableDnsRebindingProtection: true,
    allowedHosts: options.allowedHosts,
  });
  const closeBoth = async () => {
    await transport.close().catch(() => undefined);
    await server.close().catch(() => undefined);
  };
  res.on("close", () => {
    void closeBoth();
  });

  try {
    await server.connect(transport);
    await transport.handleRequest(req, res);
  } catch (error) {
    // The rejection used to be discarded with `void`, which is how a transport
    // that refused the request failed silently.
    console.error("claude-sessions-mcp: request failed", error);
    if (!res.headersSent) {
      res.writeHead(500, { "content-type": "application/json" }).end(INTERNAL_ERROR_BODY);
    } else {
      res.end();
    }
    await closeBoth();
  }
}

async function main(): Promise<void> {
  const config = loadConfig(process.env);
  const token = createTokenReader(config.credentialsPath);
  const deps: ToolDeps = {
    api: new SessionsApi({ token }),
    discovery: defaultDiscoveryDeps(config.claudeConfigDir),
    maxSpawned: config.maxSpawned,
    registry: fileRegistry(config.stateDir),
  };

  const handler = createRequestHandler(deps, { allowedHosts: loopbackAllowedHosts(config.port) });
  createServer(handler).listen(config.port, config.host, () => {
    console.log(`claude-sessions-mcp listening on http://${config.host}:${config.port}/mcp`);
  });
}

if (process.argv[1]?.endsWith("server.js")) {
  main().catch((error: unknown) => {
    console.error(error);
    process.exit(1);
  });
}
