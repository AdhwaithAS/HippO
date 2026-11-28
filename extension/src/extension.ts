import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as vscode from "vscode";
import { type RawData, WebSocket } from "ws";
import {
  detectIdeAiTools,
  type IdeContext,
  nextBackoffMs,
  parseLockfile,
  toRelativePosix,
} from "./bridge_logic";

let socket: WebSocket | null = null;
let reconnectTimer: NodeJS.Timeout | null = null;
let debounceTimer: NodeJS.Timeout | null = null;
let lockWatcher: fs.FSWatcher | null = null;
let backoffMs = 1000;
let statusBar: vscode.StatusBarItem;
let disposed = false;

let cachedAiTools: IdeContext["ai_tools"] | null = null;
const lastSentPayloads = new Map<string, string>();

export function activate(context: vscode.ExtensionContext): void {
  disposed = false;
  cachedAiTools = null;
  lastSentPayloads.clear();

  statusBar = vscode.window.createStatusBarItem(
    vscode.StatusBarAlignment.Left,
    50,
  );
  statusBar.command = "hippo.reconnect";
  setStatus(false);
  statusBar.show();
  context.subscriptions.push(statusBar);

  context.subscriptions.push(
    vscode.commands.registerCommand("hippo.reconnect", () => {
      backoffMs = 1000;
      void connectToDaemon();
    }),
    vscode.window.onDidChangeActiveTextEditor(() => scheduleContextPush()),
    vscode.workspace.onDidChangeTextDocument(() => scheduleContextPush()),
    vscode.workspace.onDidSaveTextDocument(() => scheduleContextPush()),
    vscode.languages.onDidChangeDiagnostics(() => scheduleContextPush()),
    vscode.extensions.onDidChange(() => {
      cachedAiTools = null;
      scheduleContextPush();
    }),
  );

  const lm = (
    vscode as unknown as {
      lm?: { onDidChangeChatModels?: (cb: () => void) => vscode.Disposable };
    }
  ).lm;
  if (lm?.onDidChangeChatModels) {
    context.subscriptions.push(
      lm.onDidChangeChatModels(() => {
        cachedAiTools = null;
        scheduleContextPush();
      }),
    );
  }

  watchLockfile();
  void connectToDaemon();
}

export function deactivate(): void {
  disposed = true;
  if (reconnectTimer) clearTimeout(reconnectTimer);
  if (debounceTimer) clearTimeout(debounceTimer);
  if (lockWatcher) {
    lockWatcher.close();
    lockWatcher = null;
  }
  if (socket) {
    socket.close();
    socket = null;
  }
}

function setStatus(connected: boolean): void {
  if (connected) {
    statusBar.text = "$(radio-tower) Hippo: Connected";
    statusBar.tooltip = "Connected to hippo-daemon";
  } else {
    statusBar.text = "$(debug-disconnect) Hippo: Offline";
    statusBar.tooltip = "Click to reconnect to hippo-daemon";
  }
}

function watchLockfile(): void {
  if (lockWatcher) return;
  const hippoDir = path.join(os.homedir(), ".hippo");
  try {
    if (!fs.existsSync(hippoDir)) return;
    lockWatcher = fs.watch(hippoDir, (_eventType, filename) => {
      if (disposed || filename !== "daemon.json") return;
      if (!socket || socket.readyState !== WebSocket.OPEN) {
        backoffMs = 1000;
        void connectToDaemon();
      }
    });
  } catch {
    // Ignore watcher errors on unsupported filesystems.
  }
}

async function connectToDaemon(): Promise<void> {
  if (disposed) return;
  if (reconnectTimer) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }
  if (socket) {
    socket.removeAllListeners();
    socket.terminate();
    socket = null;
  }
  lastSentPayloads.clear();

  const lockPath = path.join(os.homedir(), ".hippo", "daemon.json");
  let lockRaw: string | null = null;
  try {
    lockRaw = await fs.promises.readFile(lockPath, "utf8");
  } catch {
    lockRaw = null;
  }
  const lock = lockRaw ? parseLockfile(lockRaw) : null;
  if (!lock) {
    setStatus(false);
    scheduleReconnect();
    return;
  }

  const ws = new WebSocket(`ws://127.0.0.1:${lock.ide_bridge_port}/ide`);
  socket = ws;

  ws.on("open", () => {
    backoffMs = 1000;
    setStatus(true);
    ws.send(JSON.stringify({ type: "auth", local_token: lock.local_token }));
    void pushContextNow();
  });

  ws.on("message", (raw: RawData) => {
    try {
      const msg = JSON.parse(raw.toString());
      if (
        msg.type === "file_updated_by_mobile" &&
        typeof msg.path === "string"
      ) {
        vscode.window.setStatusBarMessage(
          `Hippo mobile updated ${msg.path}`,
          4000,
        );
      }
    } catch {
      // Ignore malformed daemon notification.
    }
  });

  ws.on("close", () => {
    setStatus(false);
    lastSentPayloads.clear();
    scheduleReconnect();
  });

  ws.on("error", () => {
    setStatus(false);
  });
}

function scheduleReconnect(): void {
  if (disposed || reconnectTimer) return;
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    void connectToDaemon();
  }, backoffMs);
  backoffMs = nextBackoffMs(backoffMs);
}

function scheduleContextPush(): void {
  if (debounceTimer) clearTimeout(debounceTimer);
  debounceTimer = setTimeout(() => {
    void pushContextNow();
  }, 250);
}

async function gatherAiTools(): Promise<IdeContext["ai_tools"]> {
  if (cachedAiTools !== null) {
    return cachedAiTools;
  }
  const activeIds = vscode.extensions.all
    .filter((ext) => ext.isActive)
    .map((ext) => ext.id);

  const lmModels: Array<{ vendor: string; family: string; name: string }> = [];
  try {
    const lm = (
      vscode as unknown as {
        lm?: {
          selectChatModels?: (
            sel: Record<string, unknown>,
          ) => Promise<Array<{ vendor: string; family: string; name: string }>>;
        };
      }
    ).lm;
    if (lm?.selectChatModels) {
      const models = await lm.selectChatModels({});
      for (const m of models) {
        lmModels.push({
          vendor: m.vendor ?? "",
          family: m.family ?? "",
          name: m.name ?? "",
        });
      }
    }
  } catch {
    // Host editor does not expose vscode.lm.
  }

  cachedAiTools = detectIdeAiTools(
    vscode.env.appName || "VS Code",
    activeIds,
    lmModels,
  );
  return cachedAiTools;
}

async function pushContextNow(): Promise<void> {
  if (!socket || socket.readyState !== WebSocket.OPEN) return;
  const folders = vscode.workspace.workspaceFolders;
  if (!folders || folders.length === 0) return;

  const aiTools = await gatherAiTools();
  const editorName = vscode.env.appName || "VS Code";
  const activeUri = vscode.window.activeTextEditor?.document.uri;
  const activeFsPath =
    activeUri && activeUri.scheme === "file" ? activeUri.fsPath : null;

  // Snapshot dirty documents and diagnostics once across all workspace folders.
  const dirtyDocs = vscode.workspace.textDocuments
    .filter((doc) => doc.isDirty && doc.uri.scheme === "file")
    .map((doc) => doc.uri.fsPath);
  const allDiags = vscode.languages.getDiagnostics();

  for (const folder of folders) {
    const root = folder.uri.fsPath;
    const activeFile = activeFsPath
      ? toRelativePosix(root, activeFsPath)
      : null;

    const dirtyFiles: string[] = [];
    for (const fsPath of dirtyDocs) {
      const rel = toRelativePosix(root, fsPath);
      if (rel !== null) dirtyFiles.push(rel);
    }

    const diagnosticsSummary: string[] = [];
    for (const [uri, diags] of allDiags) {
      if (uri.scheme !== "file") continue;
      const rel = toRelativePosix(root, uri.fsPath);
      if (rel === null) continue;
      for (const d of diags) {
        if (d.severity > vscode.DiagnosticSeverity.Warning) continue;
        const sev =
          d.severity === vscode.DiagnosticSeverity.Error ? "ERR" : "WARN";
        diagnosticsSummary.push(
          `${sev} ${rel}:${d.range.start.line + 1} ${d.message}`,
        );
        if (diagnosticsSummary.length >= 20) break;
      }
      if (diagnosticsSummary.length >= 20) break;
    }

    const context: IdeContext = {
      editor: editorName,
      workspace_root: root,
      active_file: activeFile,
      dirty_files: dirtyFiles,
      diagnostics_summary: diagnosticsSummary,
      ai_tools: aiTools,
    };

    const payload = JSON.stringify({ type: "context_update", context });
    if (lastSentPayloads.get(root) === payload) {
      continue;
    }
    if (socket && socket.readyState === WebSocket.OPEN) {
      lastSentPayloads.set(root, payload);
      socket.send(payload);
    }
  }
}
