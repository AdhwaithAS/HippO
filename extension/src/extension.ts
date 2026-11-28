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

interface VscodeLmApi {
  onDidChangeChatModels?: (cb: () => void) => vscode.Disposable;
  selectChatModels?: (
    sel: Record<string, unknown>,
  ) => Promise<Array<{ vendor: string; family: string; name: string }>>;
}

function getVscodeLmApi(): VscodeLmApi | undefined {
  return (vscode as unknown as { lm?: VscodeLmApi }).lm;
}

class DaemonBridgeClient implements vscode.Disposable {
  private socket: WebSocket | null = null;
  private reconnectTimer: NodeJS.Timeout | null = null;
  private debounceTimer: NodeJS.Timeout | null = null;
  private lockWatcher: fs.FSWatcher | null = null;
  private backoffMs = 1000;
  private disposed = false;
  private cachedAiTools: IdeContext["ai_tools"] | null = null;
  private readonly lastSentPayloads = new Map<string, string>();
  private readonly statusBar: vscode.StatusBarItem;
  private readonly output: vscode.OutputChannel;

  constructor(context: vscode.ExtensionContext) {
    this.output = vscode.window.createOutputChannel("Hippo");
    this.statusBar = vscode.window.createStatusBarItem(
      vscode.StatusBarAlignment.Left,
      50,
    );
    this.statusBar.command = "hippo.reconnect";
    this.setStatus(false);
    this.statusBar.show();

    context.subscriptions.push(this.output, this.statusBar, this);

    context.subscriptions.push(
      vscode.commands.registerCommand("hippo.reconnect", () => {
        this.backoffMs = 1000;
        void this.connectToDaemon();
      }),
      vscode.window.onDidChangeActiveTextEditor(() =>
        this.scheduleContextPush(),
      ),
      vscode.workspace.onDidChangeTextDocument(() =>
        this.scheduleContextPush(),
      ),
      vscode.workspace.onDidSaveTextDocument(() => this.scheduleContextPush()),
      vscode.languages.onDidChangeDiagnostics(() => this.scheduleContextPush()),
      vscode.extensions.onDidChange(() => {
        this.cachedAiTools = null;
        this.scheduleContextPush();
      }),
    );

    const lm = getVscodeLmApi();
    if (lm?.onDidChangeChatModels) {
      context.subscriptions.push(
        lm.onDidChangeChatModels(() => {
          this.cachedAiTools = null;
          this.scheduleContextPush();
        }),
      );
    }

    this.watchLockfile();
    void this.connectToDaemon();
  }

  dispose(): void {
    this.disposed = true;
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.debounceTimer) {
      clearTimeout(this.debounceTimer);
      this.debounceTimer = null;
    }
    if (this.lockWatcher) {
      this.lockWatcher.close();
      this.lockWatcher = null;
    }
    if (this.socket) {
      this.socket.removeAllListeners();
      this.socket.close();
      this.socket = null;
    }
  }

  private setStatus(connected: boolean): void {
    if (connected) {
      this.statusBar.text = "$(radio-tower) Hippo: Connected";
      this.statusBar.tooltip = "Connected to hippo-daemon";
    } else {
      this.statusBar.text = "$(debug-disconnect) Hippo: Offline";
      this.statusBar.tooltip = "Click to reconnect to hippo-daemon";
    }
  }

  private watchLockfile(): void {
    if (this.lockWatcher) return;
    const hippoDir = path.join(os.homedir(), ".hippo");
    try {
      if (!fs.existsSync(hippoDir)) return;
      this.lockWatcher = fs.watch(hippoDir, (_eventType, filename) => {
        if (this.disposed || filename !== "daemon.json") return;
        if (!this.socket || this.socket.readyState !== WebSocket.OPEN) {
          this.backoffMs = 1000;
          void this.connectToDaemon();
        }
      });
    } catch (err) {
      this.output.appendLine(`watchLockfile skipped: ${String(err)}`);
    }
  }

  private async connectToDaemon(): Promise<void> {
    if (this.disposed) return;
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.socket) {
      this.socket.removeAllListeners();
      this.socket.terminate();
      this.socket = null;
    }
    this.lastSentPayloads.clear();

    const lockPath = path.join(os.homedir(), ".hippo", "daemon.json");
    let lockRaw: string | null = null;
    try {
      lockRaw = await fs.promises.readFile(lockPath, "utf8");
    } catch {
      lockRaw = null;
    }
    if (this.disposed) return;

    const lock = lockRaw ? parseLockfile(lockRaw) : null;
    if (!lock) {
      this.setStatus(false);
      this.scheduleReconnect();
      return;
    }

    const ws = new WebSocket(`ws://127.0.0.1:${lock.ide_bridge_port}/ide`);
    this.socket = ws;

    ws.on("open", () => {
      if (this.socket !== ws || this.disposed) return;
      this.backoffMs = 1000;
      this.setStatus(true);
      ws.send(JSON.stringify({ type: "auth", local_token: lock.local_token }));
      void this.pushContextNow();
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
      } catch (err) {
        this.output.appendLine(`malformed daemon message: ${String(err)}`);
      }
    });

    ws.on("close", () => {
      if (this.socket !== ws) return;
      this.socket = null;
      this.setStatus(false);
      this.lastSentPayloads.clear();
      this.scheduleReconnect();
    });

    ws.on("error", (err) => {
      if (this.socket !== ws) return;
      this.output.appendLine(`IDE bridge socket error: ${String(err)}`);
      this.setStatus(false);
    });
  }

  private scheduleReconnect(): void {
    if (this.disposed || this.reconnectTimer) return;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      void this.connectToDaemon();
    }, this.backoffMs);
    this.backoffMs = nextBackoffMs(this.backoffMs);
  }

  private scheduleContextPush(): void {
    if (this.disposed) return;
    if (this.debounceTimer) clearTimeout(this.debounceTimer);
    this.debounceTimer = setTimeout(() => {
      void this.pushContextNow();
    }, 250);
  }

  private async gatherAiTools(): Promise<IdeContext["ai_tools"]> {
    if (this.cachedAiTools !== null) {
      return this.cachedAiTools;
    }
    const activeIds = vscode.extensions.all
      .filter((ext) => ext.isActive)
      .map((ext) => ext.id);

    const lmModels: Array<{ vendor: string; family: string; name: string }> =
      [];
    try {
      const lm = getVscodeLmApi();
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

    this.cachedAiTools = detectIdeAiTools(
      vscode.env.appName || "VS Code",
      activeIds,
      lmModels,
    );
    return this.cachedAiTools;
  }

  private async pushContextNow(): Promise<void> {
    const ws = this.socket;
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    const folders = vscode.workspace.workspaceFolders;
    if (!folders || folders.length === 0) return;

    const aiTools = await this.gatherAiTools();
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
      if (this.lastSentPayloads.get(root) === payload) {
        continue;
      }
      if (this.socket === ws && ws.readyState === WebSocket.OPEN) {
        this.lastSentPayloads.set(root, payload);
        ws.send(payload);
      }
    }
  }
}

let activeClient: DaemonBridgeClient | null = null;

export function activate(context: vscode.ExtensionContext): void {
  activeClient?.dispose();
  activeClient = new DaemonBridgeClient(context);
}

export function deactivate(): void {
  activeClient?.dispose();
  activeClient = null;
}
