const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawn } = require("node:child_process");

function send(proc, payload) {
  proc.stdin.write(`${JSON.stringify(payload)}\n`);
}

function readOne(proc, timeoutMs = 3000) {
  return new Promise((resolve, reject) => {
    let buffer = "";

    const timer = setTimeout(() => {
      cleanup();
      reject(new Error("Timed out waiting for server response"));
    }, timeoutMs);

    function cleanup() {
      clearTimeout(timer);
      proc.stdout.off("data", onData);
      proc.stderr.off("data", onStderr);
    }

    function onStderr(chunk) {
      cleanup();
      reject(new Error(`Unexpected stderr: ${chunk.toString()}`));
    }

    function onData(chunk) {
      buffer += chunk.toString();
      const newlineIndex = buffer.indexOf("\n");
      if (newlineIndex === -1) {
        return;
      }
      const line = buffer.slice(0, newlineIndex);
      cleanup();
      resolve(JSON.parse(line));
    }

    proc.stdout.on("data", onData);
    proc.stderr.on("data", onStderr);
  });
}

test("list_bash_executables returns entries", async () => {
  const proc = spawn("node", ["mcp_bash_server.js"], { cwd: path.resolve(__dirname, "..") });
  try {
    send(proc, {
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: {
        protocolVersion: "2025-11-25",
        capabilities: {},
        clientInfo: { name: "test", version: "0.1.0" },
      },
    });
    const init = await readOne(proc);
    assert.equal(init.result.serverInfo.name, "bash-mcp");

    send(proc, { jsonrpc: "2.0", method: "notifications/initialized" });
    send(proc, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "list_bash_executables", arguments: {} } });
    const response = await readOne(proc);
    assert.ok(response.result.structuredContent.executables.length > 0);
    assert.ok(response.result.structuredContent.executables[0].path);
  } finally {
    proc.kill("SIGKILL");
  }
});

test("bash_exec sources profile and bashrc", async () => {
  const tempHome = fs.mkdtempSync(path.join(os.tmpdir(), "bash-mcp-"));
  fs.writeFileSync(path.join(tempHome, ".profile"), "export BASH_MCP_PROFILE_VAR=from_profile\n");
  fs.writeFileSync(path.join(tempHome, ".bashrc"), "export BASH_MCP_BASHRC_VAR=from_bashrc\n");

  const proc = spawn("node", ["mcp_bash_server.js"], {
    cwd: path.resolve(__dirname, ".."),
    env: { ...process.env, HOME: tempHome },
  });

  try {
    send(proc, {
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: {
        protocolVersion: "2025-11-25",
        capabilities: {},
        clientInfo: { name: "test", version: "0.1.0" },
      },
    });
    await readOne(proc);

    send(proc, { jsonrpc: "2.0", method: "notifications/initialized" });
    send(proc, {
      jsonrpc: "2.0",
      id: 2,
      method: "tools/call",
      params: {
        name: "bash_exec",
        arguments: { command: "printf '%s %s' \"$BASH_MCP_PROFILE_VAR\" \"$BASH_MCP_BASHRC_VAR\"" },
      },
    });
    const response = await readOne(proc);
    assert.equal(response.result.structuredContent.stdout, "from_profile from_bashrc");
    assert.equal(response.result.structuredContent.exit_code, 0);
  } finally {
    proc.kill("SIGKILL");
    fs.rmSync(tempHome, { recursive: true, force: true });
  }
});
