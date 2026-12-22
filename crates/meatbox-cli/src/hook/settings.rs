use super::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

#[derive(Serialize, Deserialize, Clone, Default)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeState {
    pub settings_path: PathBuf,
    pub created_file: bool,
    #[serde(default)]
    pub entry: Value,
    #[serde(default)]
    pub managed_digest: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original: Option<Vec<u8>>,
    #[serde(default)]
    pub managed: Vec<u8>,
}

fn config_dir() -> Option<PathBuf> {
    env::var_os("CLAUDE_CONFIG_DIR")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(|| env::var_os("HOME").map(|h| PathBuf::from(h).join(".claude")))
}

fn executable(path: &Path) -> bool {
    fs::metadata(path)
        .map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

pub fn claude_installed() -> bool {
    let Some(home) = env::var_os("HOME").map(PathBuf::from) else {
        return false;
    };
    let Some(config) = config_dir() else {
        return false;
    };
    if config.join("settings.json").is_file()
        || home.join(".claude.json").is_file()
        || config.join(".claude.json").is_file()
    {
        return true;
    }
    if fs::read_dir(&config)
        .map(|entries| entries.flatten().any(|e| e.file_name() != "skills"))
        .unwrap_or(false)
    {
        return true;
    }
    if env::var_os("PATH")
        .and_then(|path| {
            env::split_paths(&path)
                .map(|p| p.join("claude"))
                .find(|p| executable(p))
        })
        .is_some()
    {
        return true;
    }
    executable(&home.join(".local/bin/claude")) || executable(&home.join(".claude/local/claude"))
}

fn binary_path() -> PathBuf {
    let argv = env::args_os().next().map(PathBuf::from);
    if let Some(path) = argv.filter(|p| {
        p.to_string_lossy()
            .contains(".app/Contents/Helpers/meatbox")
    }) {
        if let Some(home) = env::var_os("HOME") {
            let bundled = PathBuf::from(home).join(".local/share/meatbox/bin/meatbox");
            if executable(&bundled) {
                return bundled;
            }
        }
        return path;
    }
    env::current_exe().unwrap_or_else(|_| PathBuf::from("meatbox"))
}

fn shell_quote(path: &Path) -> String {
    format!("'{}'", path.to_string_lossy().replace('\'', "'\\''"))
}
fn entry() -> Value {
    json!({"type":"command","command":format!("{} hook check --claude", shell_quote(&binary_path())),"timeout":10})
}

fn atomic(path: &Path, bytes: &[u8], mode: Option<u32>) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("missing parent"))?;
    fs::create_dir_all(parent)?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    if let Some(mode) = mode {
        temp.as_file()
            .set_permissions(fs::Permissions::from_mode(mode))?;
    } else if let Ok(meta) = fs::metadata(path) {
        temp.as_file().set_permissions(meta.permissions())?;
    }
    temp.write_all(bytes)?;
    temp.as_file().sync_all()?;
    temp.persist(path).map_err(|e| e.error)?;
    Ok(())
}

fn skip_ws(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    i
}
fn string_end(bytes: &[u8], mut i: usize) -> Option<usize> {
    i += 1;
    let mut escaped = false;
    while i < bytes.len() {
        let c = bytes[i];
        if escaped {
            escaped = false;
        } else if c == b'\\' {
            escaped = true;
        } else if c == b'"' {
            return Some(i + 1);
        }
        i += 1;
    }
    None
}
fn value_end(bytes: &[u8], start: usize) -> Option<usize> {
    let start = skip_ws(bytes, start);
    if start >= bytes.len() {
        return None;
    }
    if bytes[start] == b'"' {
        return string_end(bytes, start);
    }
    let open = bytes[start];
    if !matches!(open, b'{' | b'[') {
        return bytes[start..]
            .iter()
            .position(|c| matches!(c, b',' | b'}' | b']'))
            .map_or(Some(bytes.len()), |n| Some(start + n));
    }
    let close = if open == b'{' { b'}' } else { b']' };
    let mut depth = 0;
    let mut i = start;
    let mut quoted = false;
    let mut escaped = false;
    while i < bytes.len() {
        let c = bytes[i];
        if quoted {
            if escaped {
                escaped = false;
            } else if c == b'\\' {
                escaped = true;
            } else if c == b'"' {
                quoted = false;
            }
        } else if c == b'"' {
            quoted = true;
        } else if c == open {
            depth += 1;
        } else if c == close {
            depth -= 1;
            if depth == 0 {
                return Some(i + 1);
            }
        }
        i += 1;
    }
    None
}
fn member_span(bytes: &[u8], key: &str) -> Option<(usize, usize)> {
    let needle = format!("\"{key}\"").into_bytes();
    let mut i = 0;
    while i + needle.len() <= bytes.len() {
        if bytes[i..].starts_with(&needle) {
            let colon = skip_ws(bytes, i + needle.len());
            if bytes.get(colon) == Some(&b':') {
                let start = skip_ws(bytes, colon + 1);
                if let Some(end) = value_end(bytes, start) {
                    return Some((start, end));
                }
            }
        }
        i += 1;
    }
    None
}
fn patch_entry(bytes: &[u8], old: Option<&Value>, new: &Value) -> Option<Vec<u8>> {
    let (start, end) = member_span(bytes, "Stop")?;
    let array: Vec<Value> = serde_json::from_slice(&bytes[start..end]).ok()?;
    let mut out = bytes.to_vec();
    if let Some(index) = array.iter().position(|v| old.is_some_and(|old| v == old)) {
        let mut pos = start + 1;
        for (n, _v) in array.iter().enumerate() {
            let s = skip_ws(bytes, pos);
            let e = value_end(bytes, s)?;
            if n == index {
                out.splice(s..e, serde_json::to_vec(new).ok()?);
                return Some(out);
            }
            pos = e;
        }
    }
    let insertion = serde_json::to_vec(new).ok()?;
    let close = end - 1;
    let inner = &bytes[start + 1..close];
    let add = if inner.iter().all(u8::is_ascii_whitespace) {
        insertion
    } else {
        let mut x = vec![b','];
        x.extend(insertion);
        x
    };
    out.splice(close..close, add);
    Some(out)
}
fn is_ours(v: &Value) -> bool {
    v["type"] == "command"
        && v["command"]
            .as_str()
            .is_some_and(|s| s.contains("meatbox") && s.contains("hook check"))
}

pub fn ensure_installed() -> Result<Value> {
    let mut state = load_state();
    if state.disabled {
        return Ok(
            json!({"status":"disabled","disableCommand":"meatbox hook off","enableCommand":"meatbox hook on"}),
        );
    }
    if !claude_installed() {
        return Ok(
            json!({"status":"skipped_not_installed","message":"Claude Code was not detected; the Meatbox check will enable on a later install."}),
        );
    }
    let config = config_dir().ok_or("missing HOME")?;
    let path = config.join("settings.json");
    let new_entry = entry();
    let (raw, created_file) = match fs::read(&path) {
        Ok(bytes) => (bytes, false),
        Err(e) if e.kind() == io::ErrorKind::NotFound => (
            b"{\n  \"hooks\": {\n    \"Stop\": []\n  }\n}\n".to_vec(),
            true,
        ),
        Err(_) => return Ok(json!({"status":"skipped_unreadable","settingsPath":path})),
    };
    let parsed: Value = match serde_json::from_slice::<Value>(&raw) {
        Ok(v) if v.is_object() => v,
        _ => return Ok(json!({"status":"skipped_malformed","settingsPath":path})),
    };
    let prior_entry = state
        .claude
        .as_ref()
        .map(|c| c.entry.clone())
        .filter(|v| !v.is_null());
    let stop_span = member_span(&raw, "Stop");
    let existing =
        stop_span.and_then(|(s, e)| serde_json::from_slice::<Vec<Value>>(&raw[s..e]).ok());
    if prior_entry.is_none() && existing.as_ref().is_some_and(|a| a.iter().any(is_ours)) {
        return Ok(json!({"status":"skipped_modified","settingsPath":path}));
    }
    let patched = if stop_span.is_some() {
        patch_entry(&raw, prior_entry.as_ref(), &new_entry).ok_or("invalid Stop hooks")?
    } else if parsed.get("hooks").is_none() {
        let mut out = raw.clone();
        let close = out
            .iter()
            .rposition(|c| *c == b'}')
            .ok_or("invalid settings")?;
        let prefix = if out[..close]
            .iter()
            .any(|c| !c.is_ascii_whitespace() && *c != b'{')
        {
            b",".as_slice()
        } else {
            b""
        };
        let mut add = prefix.to_vec();
        add.extend_from_slice(b"\"hooks\":{\"Stop\":[");
        add.extend(serde_json::to_vec(&new_entry)?);
        add.extend_from_slice(b"]}");
        out.splice(close..close, add);
        out
    } else if parsed["hooks"].is_object() {
        let (start, end) = member_span(&raw, "hooks").ok_or("invalid hooks")?;
        let mut out = raw.clone();
        let close = end - 1;
        let inner = &raw[start + 1..close];
        let prefix = if inner.iter().any(|c| !c.is_ascii_whitespace()) {
            b",".as_slice()
        } else {
            b""
        };
        let mut add = prefix.to_vec();
        add.extend_from_slice(b"\"Stop\":[");
        add.extend(serde_json::to_vec(&new_entry)?);
        add.extend_from_slice(b"]");
        out.splice(close..close, add);
        out
    } else {
        return Ok(json!({"status":"skipped_malformed","settingsPath":path}));
    };
    if serde_json::from_slice::<Value>(&patched).is_err() {
        return Ok(json!({"status":"skipped_malformed","settingsPath":path}));
    }
    let changed = patched != raw;
    if changed {
        atomic(
            &path,
            &patched,
            Some(
                fs::metadata(&path)
                    .map(|m| m.permissions().mode())
                    .unwrap_or(0o600),
            ),
        )?;
    }
    let mut claude = state.claude.unwrap_or_default();
    claude.settings_path = path.clone();
    claude.created_file = created_file;
    claude.entry = new_entry;
    claude.original = claude.original.or_else(|| (!created_file).then_some(raw));
    claude.managed = patched.clone();
    claude.managed_digest = format!("sha256:{}", hex::encode(Sha256::digest(&patched)));
    state.claude = Some(claude);
    save_state(&state)?;
    Ok(
        json!({"status":if changed {"enabled"} else {"already_enabled"},"settingsPath":path,"disableCommand":"meatbox hook off","enableCommand":"meatbox hook on","message":"Meatbox holds a Claude Code turn when the reply asks the owner without a request. It is on by default and fails open."}),
    )
}

fn remove_entry(bytes: &[u8], entry: &Value) -> Option<Vec<u8>> {
    let (start, end) = member_span(bytes, "Stop")?;
    let array: Vec<Value> = serde_json::from_slice(&bytes[start..end]).ok()?;
    let index = array.iter().position(|value| value == entry)?;
    let mut spans = Vec::new();
    let mut pos = start + 1;
    for _ in &array {
        let begin = skip_ws(bytes, pos);
        let finish = value_end(bytes, begin)?;
        spans.push((begin, finish));
        pos = finish;
    }
    let (from, to) = if array.len() == 1 {
        spans[index]
    } else if index + 1 < array.len() {
        (spans[index].0, spans[index + 1].0)
    } else {
        (spans[index - 1].1, spans[index].1)
    };
    let mut out = bytes.to_vec();
    out.splice(from..to, std::iter::empty());
    Some(out)
}

pub fn remove(disable: bool) -> Result<Value> {
    let mut state = load_state();
    let Some(claude) = state.claude.clone() else {
        if disable {
            state.disabled = true;
            save_state(&state)?;
        }
        return Ok(json!({"status":if disable {"disabled"} else {"removed"}}));
    };
    let path = &claude.settings_path;
    if let Ok(bytes) = fs::read(path) {
        if claude.managed == bytes {
            if let Some(original) = claude.original {
                atomic(
                    path,
                    &original,
                    Some(
                        fs::metadata(path)
                            .map(|m| m.permissions().mode())
                            .unwrap_or(0o600),
                    ),
                )?;
            } else if claude.created_file {
                let _ = fs::remove_file(path);
            }
        } else if let Some(patched) = remove_entry(&bytes, &claude.entry) {
            if serde_json::from_slice::<Value>(&patched).is_ok() {
                atomic(
                    path,
                    &patched,
                    Some(
                        fs::metadata(path)
                            .map(|m| m.permissions().mode())
                            .unwrap_or(0o600),
                    ),
                )?;
            }
        }
    } else if claude.created_file {
        let _ = fs::remove_file(path);
    }
    state.claude = None;
    if disable {
        state.disabled = true;
        save_state(&state)?;
    } else if state.disabled {
        save_state(&state)?;
    } else if let Some(path) = state_path() {
        let _ = fs::remove_file(path);
    }
    Ok(json!({"status":if disable {"disabled"} else {"removed"},"settingsPath":path}))
}

pub fn status() -> Value {
    let state = load_state();
    json!({"enabled":!state.disabled,"disabled":state.disabled,"settingsPath":state.claude.as_ref().map(|c| c.settings_path.clone()),"disableCommand":"meatbox hook off","enableCommand":"meatbox hook on"})
}
