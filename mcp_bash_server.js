#!/usr/bin/env node

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { execFileSync, spawnSync } = require("node:child_process");

const { McpServer } = require("@modelcontextprotocol/sdk/server/mcp.js");
const { StdioServerTransport } = require("@modelcontextprotocol/sdk/server/stdio.js");
const z = require("zod");

const SERVER_NAME = "bash-mcp";
const SERVER_VERSION = "0.3.0";
const DEFAULT_TIMEOUT_SECONDS = 120;
const MAX_OUTPUT_CHARS = 200000;
const COMMON_BASH_DIRS = [
  "/bin",
  "/usr/bin",
  "/usr/local/bin",
  "/opt/homebrew/bin",
  "/opt/local/bin",
  "/snap/bin",
  "/run/current-system/sw/bin",
  "/nix/var/nix/profiles/default/bin",
];

function dedupe(values) {
  return [...new Set(values)];
}

function trimOutput(text) {
  if (text.length <= MAX_OUTPUT_CHARS) {
    return { text, truncated: false };
  }
  const suffix = "\n...[truncated by bash-mcp]...";
  return {
    text: text.slice(0, MAX_OUTPUT_CHARS - suffix.length) + suffix,
    truncated: true,
  };
}

function firstNonEmptyLine(text) {
  for (const line of text.split(/\r?\n/)) {
    if (line.trim()) {
      return line.trim();
    }
  }
  return "";
}

function expandHome(candidatePath) {
  return candidatePath.startsWith("~") ? path.join(os.homedir(), candidatePath.slice(1)) : candidatePath;
}

function findPathCandidates() {
  const candidates = [];

  if (process.env.SHELL && path.basename(process.env.SHELL) === "bash") {
    candidates.push(process.env.SHELL);
  }

  for (const entry of (process.env.PATH || "").split(path.delimiter).filter(Boolean)) {
    candidates.push(path.join(entry, "bash"));
  }

  const shellProbe =
    "command -v -a bash >/dev/null 2>&1 && command -v -a bash || which -a bash 2>/dev/null || true";
  for (const shPath of ["/bin/sh", "/usr/bin/sh"]) {
    if (!fs.existsSync(shPath)) {
      continue;
    }
    try {
      const output = execFileSync(shPath, ["-c", shellProbe], { encoding: "utf8" });
      for (const line of output.split(/\r?\n/)) {
        if (line.trim()) {
          candidates.push(line.trim());
        }
      }
      break;
    } catch {
      // Ignore shell probing failures.
    }
  }

  for (const directory of COMMON_BASH_DIRS) {
    candidates.push(path.join(directory, "bash"));
  }

  return dedupe(candidates);
}

function inspectBash(candidatePath) {
  const expanded = expandHome(candidatePath);
  if (!fs.existsSync(expanded)) {
    return null;
  }

  try {
    fs.accessSync(expanded, fs.constants.X_OK);
  } catch {
    return null;
  }

  let stats;
  try {
    stats = fs.statSync(expanded);
  } catch {
    return null;
  }
  if (!stats.isFile()) {
    return null;
  }

  const versionProc = spawnSync(expanded, ["--version"], { encoding: "utf8" });
  const versionLine = firstNonEmptyLine(`${versionProc.stdout || ""}\n${versionProc.stderr || ""}`);
  if (!versionLine.toLowerCase().includes("bash")) {
    return null;
  }

  let realpath;
  try {
    realpath = fs.realpathSync(expanded);
  } catch {
    realpath = expanded;
  }

  let defaultRealpath = "";
  if (process.env.SHELL) {
    try {
      defaultRealpath = fs.realpathSync(process.env.SHELL);
    } catch {
      defaultRealpath = process.env.SHELL;
    }
  }

  return {
    path: expanded,
    realpath,
    version: versionLine,
    is_default: defaultRealpath !== "" && realpath === defaultRealpath,
  };
}

function listBashExecutables() {
  const executables = [];
  const seenRealpaths = new Set();

  for (const candidate of findPathCandidates()) {
    const inspected = inspectBash(candidate);
    if (!inspected || seenRealpaths.has(inspected.realpath)) {
      continue;
    }
    seenRealpaths.add(inspected.realpath);
    executables.push(inspected);
  }

  return executables;
}

function selectBashExecutable(requestedPath) {
  const executables = listBashExecutables();
  if (executables.length === 0) {
    throw new Error("No Bash executables were found on this system");
  }

  const desired = requestedPath || process.env.BASH_MCP_BASH_PATH;
  if (!desired) {
    return executables[0];
  }

  const expanded = expandHome(desired);
  for (const executable of executables) {
    if (expanded === executable.path || expanded === executable.realpath) {
      return executable;
    }
  }

  const inspected = inspectBash(expanded);
  if (!inspected) {
    throw new Error("Requested 'bash_executable' is not a valid Bash binary");
  }
  return inspected;
}

function executeCommand({ command, bash_executable, cwd, env = {}, timeout_seconds = DEFAULT_TIMEOUT_SECONDS }) {
  if (!command || !command.trim()) {
    throw new Error("'command' must be a non-empty string");
  }
  if (cwd && !fs.existsSync(cwd)) {
    throw new Error("'cwd' must point to an existing directory");
  }
  if (typeof timeout_seconds !== "number" || timeout_seconds <= 0) {
    throw new Error("'timeout_seconds' must be a positive number");
  }

  for (const [key, value] of Object.entries(env)) {
    if (typeof value !== "string") {
      throw new Error(`Environment override '${key}' must be a string`);
    }
  }

  const selectedBash = selectBashExecutable(bash_executable);
  const resolvedCwd = cwd ? fs.realpathSync(cwd) : process.cwd();
  const bootstrap = `
if [ -r "$HOME/.profile" ]; then . "$HOME/.profile"; fi
if [ -r "$HOME/.bashrc" ]; then . "$HOME/.bashrc"; fi
cd "$BASH_MCP_CWD" || exit 1
eval "$BASH_MCP_COMMAND"
`;

  const start = process.hrtime.bigint();
  const procEnv = {
    ...process.env,
    ...env,
    BASH_MCP_COMMAND: command,
    BASH_MCP_CWD: resolvedCwd,
  };

  const result = spawnSync(selectedBash.path, ["--noprofile", "--norc", "-c", bootstrap], {
    encoding: "utf8",
    env: procEnv,
    timeout: Math.round(timeout_seconds * 1000),
  });

  const durationMs = Number(process.hrtime.bigint() - start) / 1_000_000;
  const stdout = trimOutput(result.stdout || "");
  const stderr = trimOutput(result.stderr || "");

  return {
    stdout: stdout.text,
    stderr: stderr.text,
    exit_code: typeof result.status === "number" ? result.status : 124,
    timed_out: !!result.error && result.error.code === "ETIMEDOUT",
    duration_ms: Math.round(durationMs * 1000) / 1000,
    bash_executable: selectedBash.path,
    bash_realpath: selectedBash.realpath,
    cwd: resolvedCwd,
    loaded_init_files: {
      ".profile": path.join(os.homedir(), ".profile"),
      ".bashrc": path.join(os.homedir(), ".bashrc"),
    },
    stdout_truncated: stdout.truncated,
    stderr_truncated: stderr.truncated,
  };
}

const server = new McpServer(
  {
    name: SERVER_NAME,
    version: SERVER_VERSION,
  },
  {
    instructions: "Use bash_exec to run local commands. Commands always source ~/.profile and ~/.bashrc first.",
  },
);

server.registerTool(
  "list_bash_executables",
  {
    title: "List Bash Executables",
    description: "Enumerate discoverable Bash executables on this machine.",
    inputSchema: {},
  },
  async () => {
    const result = { executables: listBashExecutables() };
    return {
      content: [{ type: "text", text: JSON.stringify(result, null, 2) }],
      structuredContent: result,
    };
  },
);

server.registerTool(
  "bash_exec",
  {
    title: "Execute Bash Command",
    description: "Execute a command with Bash after sourcing ~/.profile and ~/.bashrc.",
    inputSchema: {
      command: z.string(),
      bash_executable: z.string().optional(),
      cwd: z.string().optional(),
      env: z.record(z.string(), z.string()).optional(),
      timeout_seconds: z.number().positive().optional(),
    },
  },
  async (args) => {
    try {
      const result = executeCommand(args);
      return {
        content: [{ type: "text", text: JSON.stringify(result, null, 2) }],
        structuredContent: result,
      };
    } catch (error) {
      return {
        content: [{ type: "text", text: error instanceof Error ? error.message : String(error) }],
        isError: true,
      };
    }
  },
);

async function main() {
  const transport = new StdioServerTransport();
  await server.connect(transport);
}

main().catch((error) => {
  console.error(error instanceof Error ? error.stack || error.message : String(error));
  process.exit(1);
});
