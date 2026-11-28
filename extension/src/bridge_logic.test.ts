import * as assert from "node:assert/strict";
import test from "node:test";
import {
  detectIdeAiTools,
  nextBackoffMs,
  parseLockfile,
  toRelativePosix,
} from "./bridge_logic";

test("parseLockfile rejects invalid JSON or missing token", () => {
  assert.equal(parseLockfile("not-json"), null);
  assert.equal(parseLockfile(JSON.stringify({ ide_bridge_port: 7750 })), null);
  const valid = parseLockfile(
    JSON.stringify({
      pid: 1,
      ws_port: 7749,
      ide_bridge_port: 7750,
      local_token: "abc",
    }),
  );
  assert.equal(valid?.ide_bridge_port, 7750);
  assert.equal(valid?.local_token, "abc");
});

test("nextBackoffMs doubles up to cap", () => {
  assert.equal(nextBackoffMs(1000), 2000);
  assert.equal(nextBackoffMs(10000), 15000);
});

test("toRelativePosix confines files inside workspace root", () => {
  assert.equal(
    toRelativePosix("/home/dev/repo", "/home/dev/repo/src/main.ts"),
    "src/main.ts",
  );
  assert.equal(toRelativePosix("/home/dev/repo", "/etc/passwd"), null);
});

test("detectIdeAiTools identifies host editor and active AI extensions", () => {
  const tools = detectIdeAiTools(
    "Antigravity",
    ["github.copilot-chat", "anthropic.claude-code"],
    [{ vendor: "copilot", family: "gpt-4o", name: "GPT-4o" }],
  );
  assert.equal(tools[0].id, "antigravity");
  assert.equal(
    tools.some(
      (t) => t.id === "github.copilot-chat" && t.models.includes("gpt-4o"),
    ),
    true,
  );
  assert.equal(
    tools.some((t) => t.id === "anthropic.claude-code"),
    true,
  );
});
