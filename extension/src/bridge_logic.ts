export interface DaemonLockfile {
  pid: number;
  ws_port: number;
  ide_bridge_port: number;
  local_token: string;
}

export interface IdeAiTool {
  id: string;
  name: string;
  models: string[];
}

export interface IdeContext {
  editor: string;
  workspace_root: string;
  active_file: string | null;
  dirty_files: string[];
  diagnostics_summary: string[];
  ai_tools: IdeAiTool[];
}

const KNOWN_AI_EXTENSIONS: ReadonlyArray<{ id: string; name: string }> = [
  { id: "github.copilot-chat", name: "GitHub Copilot Chat" },
  { id: "github.copilot", name: "GitHub Copilot" },
  { id: "google.geminicodeassist", name: "Gemini Code Assist" },
  { id: "anthropic.claude-code", name: "Claude Code (IDE)" },
  { id: "openai.chatgpt", name: "Codex / ChatGPT (IDE)" },
  { id: "saoudrizwan.claude-dev", name: "Cline" },
  { id: "rooveterinaryinc.roo-cline", name: "Roo Code" },
  { id: "continue.continue", name: "Continue" },
  { id: "codeium.codeium", name: "Windsurf / Codeium" },
  { id: "sourcegraph.cody-ai", name: "Sourcegraph Cody" },
];

export function detectIdeAiTools(
  appName: string,
  activeExtensionIds: string[],
  lmModels: Array<{ vendor: string; family: string; name: string }>,
): IdeAiTool[] {
  const tools: IdeAiTool[] = [];
  const lowerIds = new Set(activeExtensionIds.map((id) => id.toLowerCase()));

  const lowerApp = appName.toLowerCase();
  if (lowerApp.includes("antigravity")) {
    tools.push({ id: "antigravity", name: "Antigravity (IDE)", models: [] });
  } else if (lowerApp.includes("cursor")) {
    tools.push({ id: "cursor", name: "Cursor (IDE)", models: [] });
  } else if (lowerApp.includes("windsurf")) {
    tools.push({ id: "windsurf", name: "Windsurf (IDE)", models: [] });
  }

  for (const known of KNOWN_AI_EXTENSIONS) {
    if (lowerIds.has(known.id)) {
      const models = lmModels
        .filter(
          (m) =>
            known.id.includes(m.vendor.toLowerCase()) ||
            (m.vendor.toLowerCase().includes("copilot") &&
              known.id.includes("copilot")),
        )
        .map((m) => m.family || m.name);
      tools.push({
        id: known.id,
        name: known.name,
        models: Array.from(new Set(models)),
      });
    }
  }

  if (lmModels.length > 0 && tools.every((t) => t.models.length === 0)) {
    tools.push({
      id: "vscode.lm",
      name: `${appName || "IDE"} Language Models`,
      models: Array.from(
        new Set(lmModels.map((m) => `${m.vendor}:${m.family || m.name}`)),
      ).slice(0, 8),
    });
  }

  return tools;
}

export function parseLockfile(raw: string): DaemonLockfile | null {
  try {
    const parsed = JSON.parse(raw) as Partial<DaemonLockfile>;
    if (
      typeof parsed.ide_bridge_port !== "number" ||
      typeof parsed.local_token !== "string" ||
      parsed.local_token.length === 0
    ) {
      return null;
    }
    return parsed as DaemonLockfile;
  } catch {
    return null;
  }
}

export function nextBackoffMs(currentMs: number, maxMs = 15000): number {
  return Math.min(Math.max(currentMs * 2, 1000), maxMs);
}

export function toRelativePosix(root: string, filePath: string): string | null {
  const normRoot = root.replace(/\\/g, "/").replace(/\/+$/, "");
  const normFile = filePath.replace(/\\/g, "/");
  if (normFile === normRoot) return "";
  if (!normFile.startsWith(`${normRoot}/`)) return null;
  return normFile.slice(normRoot.length + 1);
}
