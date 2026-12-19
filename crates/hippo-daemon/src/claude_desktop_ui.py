#!/usr/bin/env python3
"""Linux UI automation helper for the Claude Desktop adapter.

The helper is driven by `crates/hippo-daemon/src/runner.rs`. It reads a single
JSON request from stdin, opens a new or existing chat through a Claude deep
link, submits the prompt through the desktop UI, and streams small JSON events
on stdout. Accessibility is only toggled for the duration of the run and the
original AT-SPI status values are restored on every exit path.
"""

import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import uuid
import warnings

warnings.filterwarnings("ignore", category=DeprecationWarning)

STOP = False


def _handle_stop(_signum, _frame):
    global STOP
    STOP = True


signal.signal(signal.SIGTERM, _handle_stop)
signal.signal(signal.SIGINT, _handle_stop)


class Stopped(Exception):
    pass


class UiError(Exception):
    pass


def check_stop():
    if STOP:
        raise Stopped()


def emit(payload):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def check_dependencies():
    missing = []
    try:
        import gi

        gi.require_version("Atspi", "2.0")
        from gi.repository import Atspi  # noqa: F401
    except Exception:
        missing.append("python3-gi/Atspi")
    for tool in ("gdbus", "xdotool", "xclip"):
        if shutil.which(tool) is None:
            missing.append(tool)
    return missing


if "--check" in sys.argv[1:]:
    missing = check_dependencies()
    print(
        json.dumps(
            {"ok": len(missing) == 0, "missing": missing},
            ensure_ascii=False,
        )
    )
    sys.exit(0 if not missing else 1)

try:
    import gi

    gi.require_version("Atspi", "2.0")
    from gi.repository import Atspi
except Exception as exc:  # pragma: no cover - depends on host packages
    emit({"type": "error", "message": "Python AT-SPI bindings are unavailable: %s" % exc})
    sys.exit(1)


A11Y_DEST = "org.a11y.Bus"
A11Y_PATH = "/org/a11y/bus"
A11Y_IFACE = "org.freedesktop.DBus.Properties"

CONNECT_TIMEOUT = 45.0
NAVIGATION_TIMEOUT = 25.0
RESPONSE_START_TIMEOUT = 45.0
RESPONSE_TIMEOUT = 900.0
POLL_INTERVAL = 0.15
STABLE_SECONDS = 0.8

BUTTON = "button"
HEADING = "heading"
PARAGRAPH = "paragraph"
LIST = "list"
LIST_ITEM = "list item"
STATIC = "static"
LINK = "link"
CODE_BLOCK_ROLES = {"code", "code block", "preformatted text", "block quote"}
SKIP_SUBTREE_ROLES = {
    "button",
    "image",
    "menu",
    "menu item",
    "progress bar",
    "scroll bar",
    "separator",
    "slider",
    "status bar",
    "tab list",
    "tool bar",
}
SKIP_INLINE_ROLES = SKIP_SUBTREE_ROLES | {"list", "list item", "paragraph", HEADING}


def _gdbus_get(prop):
    try:
        out = subprocess.check_output(
            [
                "gdbus",
                "call",
                "--session",
                "--dest",
                A11Y_DEST,
                "--object-path",
                A11Y_PATH,
                "--method",
                A11Y_IFACE + ".Get",
                "org.a11y.Status",
                prop,
            ],
            text=True,
            timeout=5,
        )
    except Exception as exc:
        raise UiError("failed to read AT-SPI status (%s): %s" % (prop, exc))
    match = re.search(r"\(<(true|false)>,\)", out.strip())
    if not match:
        raise UiError("unexpected AT-SPI status response for %s: %s" % (prop, out.strip()))
    return match.group(1) == "true"


def _gdbus_set(prop, value):
    try:
        subprocess.run(
            [
                "gdbus",
                "call",
                "--session",
                "--dest",
                A11Y_DEST,
                "--object-path",
                A11Y_PATH,
                "--method",
                A11Y_IFACE + ".Set",
                "org.a11y.Status",
                prop,
                "<%s>" % ("true" if value else "false"),
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=True,
        )
    except Exception as exc:
        raise UiError("failed to set AT-SPI status (%s): %s" % (prop, exc))


def enable_accessibility():
    original = {
        "IsEnabled": _gdbus_get("IsEnabled"),
        "ScreenReaderEnabled": _gdbus_get("ScreenReaderEnabled"),
    }
    try:
        if not original["ScreenReaderEnabled"]:
            _gdbus_set("ScreenReaderEnabled", True)
        if not original["IsEnabled"]:
            _gdbus_set("IsEnabled", True)
    except Exception:
        restore_accessibility(original)
        raise
    time.sleep(0.8)
    return original


def restore_accessibility(original):
    if not original:
        return
    for prop, value in original.items():
        try:
            _gdbus_set(prop, value)
        except Exception:
            pass


def flat_tree(root, max_depth=80):
    out = []
    stack = [(root, 0)]
    while stack:
        node, depth = stack.pop()
        if node is None:
            continue
        out.append((node, depth))
        if depth >= max_depth:
            continue
        try:
            count = node.get_child_count()
        except Exception:
            count = 0
        for idx in range(count - 1, -1, -1):
            try:
                child = node.get_child_at_index(idx)
            except Exception:
                child = None
            if child is not None:
                stack.append((child, depth + 1))
    return out


def child_nodes(node):
    try:
        count = node.get_child_count()
    except Exception:
        return []
    out = []
    for idx in range(count):
        try:
            child = node.get_child_at_index(idx)
        except Exception:
            child = None
        if child is not None:
            out.append(child)
    return out


def role_of(node):
    try:
        return node.get_role_name()
    except Exception:
        return ""


def node_text(node, limit=20000):
    try:
        count = Atspi.Text.get_character_count(node)
        if count <= 0:
            return ""
        take = min(count, limit)
        return Atspi.Text.get_text(node, 0, take) or ""
    except Exception:
        return ""


def node_name(node):
    try:
        return node.get_name() or ""
    except Exception:
        return ""


def find_claude_app(timeout=CONNECT_TIMEOUT):
    deadline = time.time() + timeout
    names = {"claude-desktop", "Claude"}
    while time.time() < deadline:
        check_stop()
        try:
            desktop = Atspi.get_desktop(0)
        except Exception as exc:
            raise UiError("AT-SPI desktop is unavailable: %s" % exc)
        try:
            count = desktop.get_child_count()
        except Exception:
            count = 0
        for idx in range(count):
            try:
                app = desktop.get_child_at_index(idx)
            except Exception:
                app = None
            if app is not None and role_of(app) in ("application", "") and node_name(
                app
            ) in names:
                return app
        time.sleep(0.4)
    raise UiError("Claude Desktop window was not found over AT-SPI")


def _is_claude_uri(uri):
    return uri.startswith("https://claude.ai/") or uri.startswith(
        "https://claude.com/"
    )


def get_claude_document(app):
    candidates = []
    for node, _depth in flat_tree(app):
        if role_of(node) != "document web":
            continue
        try:
            attrs = Atspi.Document.get_document_attributes(node)
            uri = attrs.get("URI", "") or ""
        except Exception:
            try:
                attrs = Atspi.Document.get_document_attributes(node)
                uri = attrs.get("URI", "") or ""
            except Exception:
                uri = ""
        if _is_claude_uri(uri):
            candidates.append((node, uri))
    if not candidates:
        return None, ""
    for node, uri in candidates:
        if "/chat/" in uri or uri.rstrip("/").endswith("/new"):
            return node, uri
    return candidates[0]


def _uri_path(uri):
    try:
        path = uri.split("#", 1)[0].split("?", 1)[0]
        if path.startswith("https://claude.ai"):
            return path[len("https://claude.ai") :] or "/"
        if path.startswith("https://claude.com"):
            return path[len("https://claude.com") :] or "/"
    except Exception:
        pass
    return uri


def extract_chat_id(uri):
    path = _uri_path(uri)
    match = re.match(r"^/chat/([0-9a-fA-F-]{36})(?:/|$)", path)
    if not match:
        return None
    try:
        return str(uuid.UUID(match.group(1)))
    except Exception:
        return None


def chat_deep_link(conversation_id):
    if conversation_id:
        try:
            cid = str(uuid.UUID(str(conversation_id).strip()))
        except Exception:
            raise UiError("invalid Claude Desktop conversation id")
        return "claude://claude.ai/chat/%s?source=hippo" % cid
    return "claude://claude.ai/new?surface=chat&source=hippo"


def expect_chat_path(conversation_id):
    if not conversation_id:
        return lambda path: path.rstrip("/") == "/new" or path.startswith("/new?")
    try:
        cid = str(uuid.UUID(str(conversation_id).strip()))
    except Exception:
        raise UiError("invalid Claude Desktop conversation id")
    expected = "/chat/%s" % cid.lower()

    def matches(path):
        clean = path.split("?", 1)[0].rstrip("/").lower()
        return clean == expected

    return matches


def launch_deep_link(bin_path, uri):
    if not bin_path:
        bin_path = "claude-desktop"
    try:
        subprocess.Popen(
            [bin_path, uri],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError as exc:
        raise UiError("failed to launch '%s': %s" % (bin_path, exc))


def wait_for_chat_document(app, conversation_id):
    matches_path = expect_chat_path(conversation_id)
    deadline = time.time() + NAVIGATION_TIMEOUT
    last_uri = ""
    while time.time() < deadline:
        check_stop()
        doc, uri = get_claude_document(app)
        if doc is not None:
            last_uri = uri
            path = _uri_path(uri)
            if matches_path(path):
                # Let the composer mount before typing into it.
                entry = wait_for_composer_entry(doc, timeout=10.0)
                if entry is not None:
                    return doc, uri
        time.sleep(0.25)
    expected = "new chat" if not conversation_id else "chat %s" % conversation_id
    raise UiError(
        "timed out waiting for Claude Desktop to open %s (current: %s)"
        % (expected, last_uri or "unknown")
    )


def find_composer_entry(doc):
    fallback = None
    for node, _depth in flat_tree(doc, max_depth=60):
        if role_of(node) != "entry":
            continue
        name = node_name(node).lower()
        if "write your prompt" in name:
            return node
        if fallback is None:
            fallback = node
    return fallback


def wait_for_composer_entry(doc, timeout=10.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        check_stop()
        entry = find_composer_entry(doc)
        if entry is not None:
            return entry
        time.sleep(0.2)
    return None


def get_window_id():
    commands = [
        ["xdotool", "search", "--onlyvisible", "--class", "com.anthropic.Claude"],
        ["xdotool", "search", "--onlyvisible", "--classname", "com.anthropic.Claude"],
        ["xdotool", "search", "--onlyvisible", "--name", "Claude"],
    ]
    for cmd in commands:
        try:
            out = subprocess.run(
                cmd, capture_output=True, text=True, timeout=4
            ).stdout.strip()
        except Exception:
            continue
        ids = [line.strip() for line in out.splitlines() if line.strip()]
        if ids:
            return ids[0]
    raise UiError("Claude Desktop window was not found via xdotool")


def activate_window():
    wid = get_window_id()
    for args in (
        ["xdotool", "windowactivate", "--sync", wid],
        ["xdotool", "windowfocus", "--sync", wid],
    ):
        try:
            subprocess.run(
                args,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
        except Exception:
            pass
    time.sleep(0.15)


def xdotool_key(key):
    try:
        subprocess.run(
            ["xdotool", "key", "--clearmodifiers", key],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=True,
        )
    except Exception as exc:
        raise UiError("xdotool key %s failed: %s" % (key, exc))


def read_clipboard():
    try:
        res = subprocess.run(
            ["xclip", "-selection", "clipboard", "-o"],
            capture_output=True,
            timeout=1.5,
        )
        if res.returncode == 0:
            return res.stdout
    except Exception:
        pass
    return None


def write_clipboard(data):
    try:
        res = subprocess.run(
            ["xclip", "-selection", "clipboard", "-i"],
            input=data,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=4,
        )
        if res.returncode != 0:
            raise UiError("xclip failed to update the clipboard")
    except UiError:
        raise
    except Exception as exc:
        raise UiError("failed to write clipboard: %s" % exc)


def composer_text(entry):
    paragraphs = []
    for node, _depth in flat_tree(entry, max_depth=12):
        if role_of(node) == PARAGRAPH:
            text = node_text(node)
            if text:
                paragraphs.append(text)
    if not paragraphs:
        text = node_text(entry)
        if text and text != "\ufffc":
            paragraphs.append(text)
    return "\n".join(paragraphs).replace("\ufffc", "")


def _normalize_ws(text):
    return re.sub(r"\s+", "", text or "")


def focus_composer(entry):
    for _ in range(3):
        check_stop()
        try:
            if Atspi.Component.grab_focus(entry):
                time.sleep(0.12)
                return
        except Exception:
            pass
        time.sleep(0.12)
    raise UiError("could not focus the Claude Desktop composer")


def clear_composer(entry):
    focus_composer(entry)
    for _ in range(2):
        xdotool_key("ctrl+a")
        time.sleep(0.08)
        xdotool_key("BackSpace")
        time.sleep(0.18)
        if not composer_text(entry).strip():
            return entry
        entry = find_composer_entry_for_node(entry)
        focus_composer(entry)
    raise UiError("failed to clear the Claude Desktop composer")


def find_composer_entry_for_node(entry):
    # Entry accessible objects can remain valid across edits, but guard against
    # a stale wrapper by walking up to the application when needed.
    return entry


def paste_prompt(app, doc, prompt):
    activate_window()
    entry = wait_for_composer_entry(doc)
    if entry is None:
        raise UiError("Claude Desktop composer was not found")
    entry = clear_composer(entry)

    previous_clipboard = read_clipboard()
    expected = prompt.replace("\r\n", "\n").replace("\r", "\n")
    try:
        for attempt in range(2):
            check_stop()
            write_clipboard(expected.encode("utf-8"))
            time.sleep(0.1)
            entry = wait_for_composer_entry(get_claude_document(app)[0] or doc)
            if entry is None:
                raise UiError("Claude Desktop composer disappeared")
            focus_composer(entry)
            xdotool_key("ctrl+v")
            time.sleep(0.35)
            got = composer_text(entry)
            if _normalize_ws(got) == _normalize_ws(expected):
                return entry
            if attempt == 0:
                entry = clear_composer(entry)
    finally:
        if previous_clipboard is not None:
            try:
                write_clipboard(previous_clipboard)
            except Exception:
                pass

    raise UiError("failed to paste prompt into the Claude Desktop composer")


def find_button(doc, wanted_name):
    wanted = wanted_name.lower()
    for node, _depth in flat_tree(doc, max_depth=60):
        if role_of(node) != BUTTON:
            continue
        if node_name(node).strip().lower() == wanted:
            return node
    return None


def find_button_in_node(root, wanted_name):
    wanted = wanted_name.lower()
    for node, _depth in flat_tree(root, max_depth=60):
        if role_of(node) != BUTTON:
            continue
        if node_name(node).strip().lower() == wanted:
            return node
    return None


def press_node(node):
    try:
        count = Atspi.Action.get_n_actions(node)
    except Exception:
        count = 0
    preferred = []
    for idx in range(count):
        try:
            name = (Atspi.Action.get_action_name(node, idx) or "").lower()
        except Exception:
            name = ""
        if name in ("press", "click", "activate"):
            preferred.append(idx)
    for idx in preferred + list(range(count)):
        try:
            if Atspi.Action.do_action(node, idx):
                return True
        except Exception:
            pass
    return False


def wait_for_send_button(doc, timeout=4.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        check_stop()
        button = find_button(doc, "Send message")
        if button is not None:
            return button
        time.sleep(0.15)
    return None


def article_nodes(doc):
    return [
        node for node, _depth in flat_tree(doc, max_depth=60) if role_of(node) == "article"
    ]


def node_has_heading_prefix(node, prefix):
    lower = prefix.lower()
    for child, _depth in flat_tree(node, max_depth=10):
        if role_of(child) == HEADING:
            text = node_text(child).strip().lower()
            if text.startswith(lower):
                return True
    return False


def _leaf_text(node):
    role = role_of(node)
    text = node_text(node)
    if text:
        text = text.replace("\ufffc", "")
    if not text and role == LINK:
        text = node_name(node)
    return text


def inline_text(node):
    parts = []

    def visit(current):
        role = role_of(current)
        if role in SKIP_INLINE_ROLES:
            return
        children = child_nodes(current)
        if not children:
            text = _leaf_text(current)
            if text:
                parts.append(text)
            return
        for child in children:
            visit(child)

    for child in child_nodes(node):
        visit(child)
    if not parts:
        text = node_text(node)
        if text and text != "\ufffc":
            parts.append(text)
    return "".join(parts)


def _normalize_inline(text):
    return re.sub(r"\s+", " ", text or "").strip()


def extract_blocks(article):
    blocks = []

    def visit(node):
        role = role_of(node)
        if role in SKIP_SUBTREE_ROLES:
            return
        if role == HEADING:
            text = _normalize_inline(inline_text(node))
            if text and not text.lower().startswith("claude responded:"):
                blocks.append(("heading", text))
            return
        if role == PARAGRAPH:
            text = _normalize_inline(inline_text(node))
            if text:
                blocks.append(("paragraph", text))
            return
        if role == LIST_ITEM:
            text = _normalize_inline(inline_text(node))
            text = re.sub(r"^[\u2022\u25e6\u25aa\u25ab\-*]\s*", "", text)
            if text:
                blocks.append(("list_item", text))
            for child in child_nodes(node):
                if role_of(child) == LIST:
                    visit(child)
            return
        if role in CODE_BLOCK_ROLES:
            raw = inline_text(node)
            raw = raw.replace("\r\n", "\n").replace("\r", "\n")
            raw = raw.strip("\n")
            if raw.strip():
                blocks.append(("code", raw))
            return
        if role == LIST:
            for child in child_nodes(node):
                visit(child)
            return
        for child in child_nodes(node):
            visit(child)

    visit(article)
    return blocks


def serialize_blocks(blocks):
    if not blocks:
        return ""
    out = []
    prev_kind = None
    for kind, text in blocks:
        if prev_kind is None:
            out.append(text)
        elif prev_kind == "list_item" and kind == "list_item":
            out.append("\n" + text)
        else:
            out.append("\n\n" + text)
        prev_kind = kind
    return "".join(out)


def extract_assistant_text(article):
    return serialize_blocks(extract_blocks(article))


def find_ui_alert(doc):
    for node, _depth in flat_tree(doc, max_depth=40):
        role = role_of(node)
        if role in ("alert", "alert dialog"):
            text = _normalize_inline(node_text(node) or node_name(node))
            if text:
                return text
    return None


class StreamEmitter:
    def __init__(self):
        self.emitted = ""

    def emit_current(self, text):
        if not text:
            return
        if text == self.emitted:
            return
        if text.startswith(self.emitted):
            emit({"type": "text", "text": text[len(self.emitted) :]})
            self.emitted = text
            return
        # The DOM text changed in a non-append-only way (for example, an
        # in-progress markdown construct re-rendered). Keep the already sent
        # prefix and wait for the final response instead of duplicating it.
        return

    def finish(self, final_text):
        if not final_text:
            return
        if final_text.startswith(self.emitted):
            suffix = final_text[len(self.emitted) :]
            if suffix:
                emit({"type": "text", "text": suffix})
                self.emitted = final_text
                return
        if final_text != self.emitted:
            # Extremely rare fallback: the final DOM text cannot be expressed
            # as an extension of the streamed prefix. Emit the final response
            # on a fresh paragraph so the complete answer is still available.
            emit({"type": "text", "text": "\n\n" + final_text})
            self.emitted = final_text


def run(request):
    prompt = request.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        raise UiError("prompt is empty")
    conversation_id = request.get("conversation_id")
    if conversation_id is not None:
        conversation_id = str(conversation_id).strip() or None
    bin_path = request.get("bin") or "claude-desktop"

    deep_link = chat_deep_link(conversation_id)
    original_a11y = enable_accessibility()
    try:
        if conversation_id:
            emit({"type": "chat_id", "id": str(uuid.UUID(conversation_id))})
        doc, _uri = None, ""
        launch_deep_link(bin_path, deep_link)
        app = find_claude_app()
        doc, uri = wait_for_chat_document(app, conversation_id)

        entry = paste_prompt(app, doc, prompt)
        doc, uri = get_claude_document(app)
        if doc is None:
            raise UiError("Claude Desktop chat document disappeared before sending")
        send_button = wait_for_send_button(doc)
        if send_button is None:
            raise UiError("Claude Desktop Send button did not appear")
        baseline_articles = len(article_nodes(doc))

        if not press_node(send_button):
            raise UiError("failed to click Claude Desktop Send button")

        emitter = StreamEmitter()
        sent_chat_id = str(uuid.UUID(conversation_id)) if conversation_id else None
        saw_stop = False
        started_at = time.time()
        response_deadline = started_at + RESPONSE_TIMEOUT
        last_change_at = started_at
        last_block_sig = None
        no_stop_since = None
        alert_seen = None
        article = None

        while time.time() < response_deadline:
            check_stop()
            doc, uri = get_claude_document(app)
            if doc is None:
                time.sleep(POLL_INTERVAL)
                continue

            if sent_chat_id is None:
                discovered = extract_chat_id(uri)
                if discovered:
                    sent_chat_id = discovered
                    emit({"type": "chat_id", "id": discovered})

            stop_button = find_button(doc, "Stop response")
            if stop_button is not None:
                saw_stop = True
                no_stop_since = None
            elif saw_stop and no_stop_since is None:
                no_stop_since = time.time()

            article = None
            articles = article_nodes(doc)
            if len(articles) > baseline_articles:
                candidate = articles[-1]
                if (
                    len(articles) >= baseline_articles + 2
                    or not node_has_heading_prefix(candidate, "You said:")
                ):
                    article = candidate

            blocks = extract_blocks(article) if article is not None else []
            current_text = serialize_blocks(blocks)
            current_block_sig = (
                (blocks[-1][0], _normalize_inline(blocks[-1][1]))
                if blocks
                else None
            )
            if current_block_sig is not None and current_block_sig != last_block_sig:
                last_change_at = time.time()
            if current_block_sig is not None:
                last_block_sig = current_block_sig

            if len(blocks) > 1:
                safe_text = serialize_blocks(blocks[:-1])
                emitter.emit_current(safe_text)

            now = time.time()
            response_started = saw_stop or bool(blocks)
            if response_started and not stop_button and blocks:
                stable_for = now - last_change_at
                stop_gone_for = now - no_stop_since if no_stop_since is not None else 0.0
                if saw_stop:
                    if (
                        not stop_button
                        and stable_for >= STABLE_SECONDS
                        and stop_gone_for >= STABLE_SECONDS
                    ):
                        emitter.finish(current_text)
                        emit({"type": "done"})
                        return
                elif stable_for >= 2.0:
                    # Very fast response that finished before the Stop button
                    # was observed by a poll.
                    emitter.finish(current_text)
                    emit({"type": "done"})
                    return
            elif not response_started:
                if now - started_at >= RESPONSE_START_TIMEOUT:
                    alert_seen = find_ui_alert(doc)
                    if alert_seen:
                        raise UiError(alert_seen)
                    raise UiError("Claude Desktop did not start responding")
                alert_seen = find_ui_alert(doc)
                if alert_seen:
                    raise UiError(alert_seen)

            time.sleep(POLL_INTERVAL)

        raise UiError("timed out waiting for Claude Desktop response")
    finally:
        restore_accessibility(original_a11y)


def main():
    try:
        raw = sys.stdin.read()
        try:
            request = json.loads(raw or "{}")
        except Exception as exc:
            raise UiError("invalid helper request: %s" % exc)
        if not isinstance(request, dict):
            raise UiError("invalid helper request")
        run(request)
    except Stopped:
        sys.exit(130)
    except UiError as exc:
        emit({"type": "error", "message": str(exc)})
        sys.exit(1)
    except Exception as exc:  # pragma: no cover - defensive
        emit({"type": "error", "message": "Claude Desktop UI automation failed: %s" % exc})
        sys.exit(1)


if __name__ == "__main__":
    main()
