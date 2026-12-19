use serde_json::Value;

pub const ADAPTER_ID: &str = "claude-desktop";
pub const ADAPTER_DISPLAY_NAME: &str = "Claude Desktop";
pub const UI_SCRIPT: &str = include_str!("claude_desktop_ui.py");

pub fn supported_platform() -> bool {
    cfg!(target_os = "linux")
}

pub fn normalize_chat_id(raw: &str) -> Option<String> {
    uuid::Uuid::parse_str(raw.trim())
        .ok()
        .map(|id| id.hyphenated().to_string())
}

#[allow(dead_code)]
pub fn extract_chat_id_from_uri(uri: &str) -> Option<String> {
    let rest = uri.strip_prefix("https://claude.ai/chat/")?;
    let raw = rest.split(['?', '#', '/']).next()?;
    normalize_chat_id(raw)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UiEvent {
    ChatId(String),
    Text(String),
    Error(String),
    Done,
    Ignore,
}

pub fn parse_ui_event(line: &str) -> UiEvent {
    let Ok(value) = serde_json::from_str::<Value>(line) else {
        return UiEvent::Ignore;
    };
    let Some(kind) = value.get("type").and_then(Value::as_str) else {
        return UiEvent::Ignore;
    };
    match kind {
        "chat_id" => value
            .get("id")
            .and_then(Value::as_str)
            .map(|id| UiEvent::ChatId(id.to_string()))
            .unwrap_or(UiEvent::Ignore),
        "text" => value
            .get("text")
            .and_then(Value::as_str)
            .filter(|text| !text.is_empty())
            .map(|text| UiEvent::Text(text.to_string()))
            .unwrap_or(UiEvent::Ignore),
        "error" => value
            .get("message")
            .and_then(Value::as_str)
            .filter(|message| !message.trim().is_empty())
            .map(|message| UiEvent::Error(message.to_string()))
            .unwrap_or(UiEvent::Ignore),
        "done" => UiEvent::Done,
        _ => UiEvent::Ignore,
    }
}

#[allow(dead_code)]
pub fn check_ui_dependencies() -> Result<(), String> {
    if !supported_platform() {
        return Err("UI automation requires Linux".into());
    }
    let out = std::process::Command::new("python3")
        .args(["-c", UI_SCRIPT, "--check"])
        .output()
        .map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                "python3 is not installed".to_string()
            } else {
                format!("failed to run python3: {e}")
            }
        })?;
    if out.status.success() {
        return Ok(());
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    if let Ok(value) = serde_json::from_str::<Value>(stdout.trim()) {
        if let Some(items) = value.get("missing").and_then(Value::as_array) {
            let missing: Vec<&str> = items.iter().filter_map(Value::as_str).collect();
            if !missing.is_empty() {
                return Err(format!("missing {}", missing.join(", ")));
            }
        }
    }
    let stderr = String::from_utf8_lossy(&out.stderr);
    if !stderr.trim().is_empty() {
        return Err(stderr.trim().chars().take(160).collect());
    }
    Err("UI helper check failed".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_chat_ids_and_extracts_from_uris() {
        let raw = "1292a077-ca6c-3a9e-a151-e6c9095bedc0";
        assert_eq!(normalize_chat_id(raw).as_deref(), Some(raw));
        assert_eq!(normalize_chat_id(&raw.to_uppercase()).as_deref(), Some(raw));
        assert_eq!(normalize_chat_id("not-a-chat"), None);
        assert_eq!(
            extract_chat_id_from_uri(&format!("https://claude.ai/chat/{raw}?model=sonnet")),
            Some(raw.to_string())
        );
        assert_eq!(extract_chat_id_from_uri("https://claude.ai/new"), None);
        assert_eq!(
            extract_chat_id_from_uri("https://claude.ai/chat/not-a-uuid"),
            None
        );
    }

    #[test]
    fn parses_ui_helper_event_lines() {
        assert_eq!(
            parse_ui_event(r#"{"type":"chat_id","id":"abc"}"#),
            UiEvent::ChatId("abc".into())
        );
        assert_eq!(
            parse_ui_event(r#"{"type":"text","text":"hello\n"}"#),
            UiEvent::Text("hello\n".into())
        );
        assert_eq!(
            parse_ui_event(r#"{"type":"error","message":"nope"}"#),
            UiEvent::Error("nope".into())
        );
        assert_eq!(parse_ui_event(r#"{"type":"done"}"#), UiEvent::Done);
        assert_eq!(
            parse_ui_event(r#"{"type":"log","message":"x"}"#),
            UiEvent::Ignore
        );
        assert_eq!(parse_ui_event("not json"), UiEvent::Ignore);
    }
}
