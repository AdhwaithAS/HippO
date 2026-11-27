# Hippo IDE Bridge (`hippo-ext`)

Thin local bridge connecting **VS Code**, **Antigravity**, **Cursor**, or **Windsurf** to your local `hippo` daemon.

## Features

- Auto-discovers `~/.hippo/daemon.json` over localhost WebSocket.
- Streams active file, unsaved dirty-buffer flags, and error/warning diagnostics to `hippo`.
- Protects open unsaved editor tabs from blind remote overwrites.

## Install from `.vsix`

```bash
code --install-extension hippo-ext-0.1.0.vsix
# or in Antigravity:
antigravity --install-extension hippo-ext-0.1.0.vsix
```

Repository: https://github.com/adhwaithAS/hippo
