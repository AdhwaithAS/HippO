import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import * as vscode from 'vscode';
import WebSocket from 'ws';
import {
  detectIdeAiTools,
  IdeContext,
  nextBackoffMs,
  parseLockfile,
  toRelativePosix,
} from './bridge_logic';

let socket: WebSocket | null = null;
let reconnectTimer: NodeJS.Timeout | null = null;
let debounceTimer: NodeJS.Timeout | null = null;
let backoffMs = 1000;
let statusBar: vscode.StatusBarItem;
let disposed = false;

export function activate(context: vscode.ExtensionContext): void {
  disposed = false;
  statusBar = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 50);
  statusBar.command = 'hippo.reconnect';
  setStatus(false);
  statusBar.show();
  context.subscriptions.push(statusBar);

  context.subscriptions.push(
    vscode.commands.registerCommand('hippo.reconnect', () => {
      backoffMs = 1000;
      connectToDaemon();
    }),
    vscode.window.onDidChangeActiveTextEditor(() => scheduleContextPush()),
    vscode.workspace.onDidChangeTextDocument(() => scheduleContextPush()),
    vscode.workspace.onDidSaveTextDocument(() => scheduleContextPush()),
    vscode.languages.onDidChangeDiagnostics(() => scheduleContextPush()),
    vscode.extensions.onDidChange(() => scheduleContextPush())
  );

  const lm = (vscode as unknown as { lm?: { onDidChangeChatModels?: (cb: () => void) => vscode.Disposable } }).lm;
  if (lm?.onDidChangeChatModels) {
    context.subscriptions.push(lm.onDidChangeChatModels(() => scheduleContextPush()));
  }

  connectToDaemon();
}

export function deactivate(): void {
  disposed = true;
  if (reconnectTimer) clearTimeout(reconnectTimer);
  if (debounceTimer) clearTimeout(debounceTimer);
  if (socket) {
    socket.close();
    socket = null;
  }
}

function setStatus(connected: boolean): void {
  if (connected) {
    statusBar.text = '$(radio-tower) Hippo: Connected';
    statusBar.tooltip = 'Connected to hippo-daemon';
  } else {
    statusBar.text = '$(debug-disconnect) Hippo: Offline';
    statusBar.tooltip = 'Click to reconnect to hippo-daemon';
  }
}

function connectToDaemon(): void {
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

  const lockPath = path.join(os.homedir(), '.hippo', 'daemon.json');
  const lock = fs.existsSync(lockPath)
    ? parseLockfile(fs.readFileSync(lockPath, 'utf8'))
    : null;
  if (!lock) {
    setStatus(false);
    scheduleReconnect();
    return;
  }

  const ws = new WebSocket(`ws://127.0.0.1:${lock.ide_bridge_port}/ide`);
  socket = ws;

  ws.on('open', () => {
    backoffMs = 1000;
    setStatus(true);
    ws.send(JSON.stringify({ type: 'auth', local_token: lock.local_token }));
    void pushContextNow();
  });

  ws.on('message', (raw: WebSocket.RawData) => {
    try {
      const msg = JSON.parse(raw.toString());
      if (msg.type === 'file_updated_by_mobile' && typeof msg.path === 'string') {
        vscode.window.setStatusBarMessage(`Hippo mobile updated ${msg.path}`, 4000);
      }
    } catch {
      // Ignore malformed daemon notification.
    }
  });

  ws.on('close', () => {
    setStatus(false);
    scheduleReconnect();
  });

  ws.on('error', () => {
    setStatus(false);
  });
}

function scheduleReconnect(): void {
  if (disposed || reconnectTimer) return;
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    connectToDaemon();
  }, backoffMs);
  backoffMs = nextBackoffMs(backoffMs);
}

function scheduleContextPush(): void {
  if (debounceTimer) clearTimeout(debounceTimer);
  debounceTimer = setTimeout(() => {
    void pushContextNow();
  }, 250);
}

async function gatherAiTools(): Promise<IdeContext['ai_tools']> {
  const activeIds = vscode.extensions.all
    .filter((ext) => ext.isActive)
    .map((ext) => ext.id);

  const lmModels: Array<{ vendor: string; family: string; name: string }> = [];
  try {
    const lm = (vscode as unknown as {
      lm?: { selectChatModels?: (sel: Record<string, unknown>) => Promise<Array<{ vendor: string; family: string; name: string }>> };
    }).lm;
    if (lm?.selectChatModels) {
      const models = await lm.selectChatModels({});
      for (const m of models) {
        lmModels.push({
          vendor: m.vendor ?? '',
          family: m.family ?? '',
          name: m.name ?? '',
        });
      }
    }
  } catch {
    // Host editor does not expose vscode.lm.
  }

  return detectIdeAiTools(vscode.env.appName || 'VS Code', activeIds, lmModels);
}

async function pushContextNow(): Promise<void> {
  if (!socket || socket.readyState !== WebSocket.OPEN) return;
  const folders = vscode.workspace.workspaceFolders;
  if (!folders || folders.length === 0) return;

  const aiTools = await gatherAiTools();

  for (const folder of folders) {
    const root = folder.uri.fsPath;
    const activeUri = vscode.window.activeTextEditor?.document.uri;
    const activeFile =
      activeUri && activeUri.scheme === 'file'
        ? toRelativePosix(root, activeUri.fsPath)
        : null;

    const dirtyFiles: string[] = [];
    for (const doc of vscode.workspace.textDocuments) {
      if (!doc.isDirty || doc.uri.scheme !== 'file') continue;
      const rel = toRelativePosix(root, doc.uri.fsPath);
      if (rel !== null) dirtyFiles.push(rel);
    }

    const diagnosticsSummary: string[] = [];
    for (const [uri, diags] of vscode.languages.getDiagnostics()) {
      if (uri.scheme !== 'file') continue;
      const rel = toRelativePosix(root, uri.fsPath);
      if (rel === null) continue;
      for (const d of diags) {
        if (d.severity > vscode.DiagnosticSeverity.Warning) continue;
        const sev = d.severity === vscode.DiagnosticSeverity.Error ? 'ERR' : 'WARN';
        diagnosticsSummary.push(`${sev} ${rel}:${d.range.start.line + 1} ${d.message}`);
        if (diagnosticsSummary.length >= 20) break;
      }
      if (diagnosticsSummary.length >= 20) break;
    }

    const context: IdeContext = {
      editor: vscode.env.appName || 'VS Code',
      workspace_root: root,
      active_file: activeFile,
      dirty_files: dirtyFiles,
      diagnostics_summary: diagnosticsSummary,
      ai_tools: aiTools,
    };

    if (socket && socket.readyState === WebSocket.OPEN) {
      socket.send(JSON.stringify({ type: 'context_update', context }));
    }
  }
}
