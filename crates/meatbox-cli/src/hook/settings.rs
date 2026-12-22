use super::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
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
    pub created_hooks_object: bool,
    #[serde(default)]
    pub created_stop_array: bool,
    #[serde(default)]
    pub entry: Value,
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
    let bundled = env::var_os("HOME")
        .map(|home| PathBuf::from(home).join(".local/share/meatbox/bin/meatbox"))
        .filter(|path| executable(path));
    let invoked = env::args_os().next().map(PathBuf::from).and_then(|path| {
        if path.components().count() > 1 {
            std::path::absolute(path).ok()
        } else {
            env::split_paths(&env::var_os("PATH")?)
                .map(|dir| dir.join(&path))
                .find(|path| executable(path))
        }
    });
    match invoked.or_else(|| env::current_exe().ok()) {
        Some(path) if path.to_string_lossy().contains(".app/Contents/") => bundled.unwrap_or(path),
        Some(path) => path,
        None => PathBuf::from("meatbox"),
    }
}

fn shell_quote(path: &Path) -> String {
    format!("'{}'", path.to_string_lossy().replace('\'', "'\\''"))
}

fn entry() -> Value {
    json!({
        "hooks": [{
            "type": "command",
            "command": format!("{} hook check --claude || true", shell_quote(&binary_path())),
            "timeout": 10
        }]
    })
}

fn atomic(path: &Path, bytes: &[u8], mode: Option<u32>) -> io::Result<()> {
    let resolved = fs::canonicalize(path);
    let path = resolved.as_deref().unwrap_or(path);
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

#[derive(Clone, Copy)]
struct MemberSpan {
    full_start: usize,
    full_end: usize,
    value_start: usize,
    value_end: usize,
}

fn object_members(
    bytes: &[u8],
    object_start: usize,
    object_end: usize,
) -> Option<Vec<(String, MemberSpan)>> {
    if bytes.get(object_start) != Some(&b'{')
        || bytes.get(object_end.checked_sub(1)?) != Some(&b'}')
    {
        return None;
    }
    let mut members = Vec::new();
    let mut cursor = object_start + 1;
    while cursor < object_end - 1 {
        cursor = skip_ws(bytes, cursor);
        if cursor >= object_end - 1 {
            break;
        }
        let full_start = cursor;
        let key_end = string_end(bytes, cursor)?;
        let key: String = serde_json::from_slice(&bytes[cursor..key_end]).ok()?;
        let colon = skip_ws(bytes, key_end);
        if bytes.get(colon) != Some(&b':') {
            return None;
        }
        let value_start = skip_ws(bytes, colon + 1);
        let value_end = value_end(bytes, value_start)?;
        members.push((
            key,
            MemberSpan {
                full_start,
                full_end: value_end,
                value_start,
                value_end,
            },
        ));
        cursor = skip_ws(bytes, value_end);
        if bytes.get(cursor) == Some(&b',') {
            cursor += 1;
        } else if cursor < object_end - 1 {
            return None;
        }
    }
    Some(members)
}

fn object_member_span(
    bytes: &[u8],
    object_start: usize,
    object_end: usize,
    key: &str,
) -> Option<(usize, usize)> {
    object_members(bytes, object_start, object_end)?
        .into_iter()
        .rfind(|(name, _)| name == key)
        .map(|(_, span)| (span.value_start, span.value_end))
}

fn root_hooks_stop_span(bytes: &[u8]) -> Option<(Option<(usize, usize)>, bool)> {
    let root_start = skip_ws(bytes, 0);
    let root_end = value_end(bytes, root_start)?;
    if bytes.get(root_start) != Some(&b'{') || bytes.get(root_end - 1) != Some(&b'}') {
        return None;
    }
    let hooks = object_member_span(bytes, root_start, root_end, "hooks");
    let Some((hooks_start, hooks_end)) = hooks else {
        return Some((None, true));
    };
    if bytes.get(hooks_start) != Some(&b'{') || bytes.get(hooks_end - 1) != Some(&b'}') {
        return Some((None, false));
    }
    Some((
        object_member_span(bytes, hooks_start, hooks_end, "Stop"),
        true,
    ))
}

fn array_elements(bytes: &[u8], span: (usize, usize)) -> Option<Vec<(usize, usize)>> {
    let (start, end) = span;
    if bytes.get(start) != Some(&b'[') || bytes.get(end.checked_sub(1)?) != Some(&b']') {
        return None;
    }
    let mut elements = Vec::new();
    let mut cursor = start + 1;
    while cursor < end - 1 {
        cursor = skip_ws(bytes, cursor);
        if cursor >= end - 1 {
            break;
        }
        let element_start = cursor;
        let element_end = value_end(bytes, cursor)?;
        elements.push((element_start, element_end));
        cursor = skip_ws(bytes, element_end);
        if bytes.get(cursor) == Some(&b',') {
            cursor += 1;
        } else if cursor < end - 1 {
            return None;
        }
    }
    Some(elements)
}

fn replace_element(
    bytes: &[u8],
    span: (usize, usize),
    index: usize,
    value: &Value,
) -> Option<Vec<u8>> {
    let elements = array_elements(bytes, span)?;
    let (start, end) = elements.get(index).copied()?;
    let mut out = bytes.to_vec();
    out.splice(start..end, serde_json::to_vec(value).ok()?);
    Some(out)
}

fn append_element(bytes: &[u8], span: (usize, usize), value: &Value) -> Option<Vec<u8>> {
    let mut add = serde_json::to_vec(value).ok()?;
    let at = match array_elements(bytes, span)?.last() {
        Some((_, end)) => {
            add.insert(0, b',');
            *end
        }
        None => span.1 - 1,
    };
    let mut out = bytes.to_vec();
    out.splice(at..at, add);
    Some(out)
}

fn patch_entry(
    bytes: &[u8],
    stop_span: (usize, usize),
    old: Option<&Value>,
    new: &Value,
) -> Option<Vec<u8>> {
    let elements = array_elements(bytes, stop_span)?;
    if let Some(old) = old {
        if let Some(index) = elements.iter().position(|(start, end)| {
            serde_json::from_slice::<Value>(&bytes[*start..*end])
                .ok()
                .as_ref()
                == Some(old)
        }) {
            return replace_element(bytes, stop_span, index, new);
        }
    }
    append_element(bytes, stop_span, new)
}

fn command_entry(v: &Value) -> Option<&Value> {
    v.get("hooks")?.as_array()?.iter().find(|item| {
        item["type"] == "command"
            && item["command"]
                .as_str()
                .is_some_and(|s| s.contains("meatbox") && s.contains("hook check"))
    })
}

fn is_ours(v: &Value) -> bool {
    command_entry(v).is_some()
}

fn remove_object_member(bytes: &[u8], object_span: (usize, usize), key: &str) -> Option<Vec<u8>> {
    let members = object_members(bytes, object_span.0, object_span.1)?;
    let index = members.iter().rposition(|(name, _)| name == key)?;
    let member = members[index].1;
    let (from, to) = if members.len() == 1 {
        (member.full_start, member.full_end)
    } else if index + 1 < members.len() {
        (member.full_start, members[index + 1].1.full_start)
    } else {
        let previous_end = members[index - 1].1.full_end;
        let comma = bytes[previous_end..member.full_start]
            .iter()
            .position(|byte| *byte == b',')
            .map_or(previous_end, |offset| previous_end + offset);
        (comma, member.full_end)
    };
    let mut out = bytes.to_vec();
    out.splice(from..to, std::iter::empty());
    Some(out)
}

fn is_entry(value: &Value, entry: &Value) -> bool {
    value["hooks"].as_array().is_some_and(|hooks| {
        hooks.len() == 1 && hooks[0]["command"] == entry["hooks"][0]["command"]
    })
}

fn remove_element(bytes: &[u8], stop_span: (usize, usize), entry: &Value) -> Option<Vec<u8>> {
    let elements = array_elements(bytes, stop_span)?;
    let index = elements.iter().position(|(start, end)| {
        serde_json::from_slice(&bytes[*start..*end]).is_ok_and(|value| is_entry(&value, entry))
    })?;
    let (from, to) = if elements.len() == 1 {
        elements[index]
    } else if index + 1 < elements.len() {
        (elements[index].0, elements[index + 1].0)
    } else {
        (elements[index - 1].1, elements[index].1)
    };
    let mut out = bytes.to_vec();
    out.splice(from..to, std::iter::empty());
    Some(out)
}

fn entry_remains(path: &Path) -> bool {
    match fs::read(path) {
        Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
            Ok(settings) => settings["hooks"]["Stop"]
                .as_array()
                .is_some_and(|groups| groups.iter().any(is_ours)),
            Err(_) => String::from_utf8_lossy(&bytes).contains("hook check --claude"),
        },
        Err(error) => error.kind() != io::ErrorKind::NotFound,
    }
}

fn settings_path() -> Result<PathBuf> {
    config_dir()
        .map(|dir| dir.join("settings.json"))
        .ok_or_else(|| "missing HOME".into())
}

pub fn ensure_installed(requested: bool) -> Result<Value> {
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
    let path = settings_path()?;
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
        Ok(value) if value.is_object() => value,
        _ => return Ok(json!({"status":"skipped_malformed","settingsPath":path})),
    };
    let prior = state.claude.as_ref().and_then(|claude| {
        (!claude.entry.is_null() && claude.settings_path == path).then_some(claude.entry.clone())
    });
    let Some((stop_span, structurally_valid)) = root_hooks_stop_span(&raw) else {
        return Ok(json!({"status":"skipped_malformed","settingsPath":path}));
    };
    if !structurally_valid {
        return Ok(json!({"status":"skipped_malformed","settingsPath":path}));
    }
    let existing = stop_span.and_then(|span| {
        array_elements(&raw, span).and_then(|elements| {
            elements
                .into_iter()
                .map(|(start, end)| serde_json::from_slice(&raw[start..end]).ok())
                .collect::<Option<Vec<Value>>>()
        })
    });
    if stop_span.is_some() && existing.is_none() {
        return Ok(json!({"status":"skipped_malformed","settingsPath":path}));
    }
    let has_ours = existing
        .as_ref()
        .is_some_and(|items| items.iter().any(is_ours));
    if has_ours && prior.is_none() {
        return Ok(json!({"status":"skipped_modified","settingsPath":path}));
    }
    let already = existing.as_ref().and_then(|items| {
        prior
            .as_ref()
            .and_then(|old| items.iter().position(|item| item == old))
    });
    if has_ours && prior.is_some() && already.is_none() {
        return Ok(json!({"status":"skipped_modified","settingsPath":path}));
    }
    if prior.is_some() && already.is_none() && !created_file && !requested {
        return Ok(
            json!({"status":"skipped_removed","settingsPath":path,"enableCommand":"meatbox hook on"}),
        );
    }
    let (patched, created_hooks_object, created_stop_array) = if let Some(span) = stop_span {
        let patched = if let Some(index) = already {
            let items = existing.as_ref().expect("Stop array was parsed");
            if items[index] == new_entry {
                raw.clone()
            } else {
                replace_element(&raw, span, index, &new_entry).ok_or("invalid Stop hooks")?
            }
        } else {
            patch_entry(&raw, span, prior.as_ref(), &new_entry).ok_or("invalid Stop hooks")?
        };
        (patched, false, false)
    } else if parsed.get("hooks").is_none() {
        let root_start = skip_ws(&raw, 0);
        let root_end = value_end(&raw, root_start).ok_or("invalid settings")?;
        let close = root_end - 1;
        let mut add = Vec::new();
        let members = object_members(&raw, root_start, root_end).ok_or("invalid settings")?;
        if !members.is_empty() {
            add.push(b',');
        }
        add.extend_from_slice(b"\"hooks\":{\"Stop\":[");
        add.extend(serde_json::to_vec(&new_entry)?);
        add.extend_from_slice(b"]}");
        let mut out = raw.clone();
        out.splice(close..close, add);
        (out, true, true)
    } else if parsed["hooks"].is_object() {
        let root_start = skip_ws(&raw, 0);
        let root_end = value_end(&raw, root_start).ok_or("invalid settings")?;
        let (hooks_start, hooks_end) =
            object_member_span(&raw, root_start, root_end, "hooks").ok_or("invalid hooks")?;
        let members = object_members(&raw, hooks_start, hooks_end).ok_or("invalid hooks")?;
        let close = hooks_end - 1;
        let mut add = Vec::new();
        if !members.is_empty() {
            add.push(b',');
        }
        add.extend_from_slice(b"\"Stop\":[");
        add.extend(serde_json::to_vec(&new_entry)?);
        add.extend_from_slice(b"]");
        let mut out = raw.clone();
        out.splice(close..close, add);
        (out, false, true)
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
    claude.created_file |= created_file;
    claude.created_hooks_object |= created_hooks_object || created_file;
    claude.created_stop_array |= created_stop_array || created_file;
    claude.entry = new_entry;
    state.claude = Some(claude);
    save_state(&state)?;
    Ok(json!({
        "status": if changed { "enabled" } else { "already_enabled" },
        "settingsPath": path,
        "disableCommand":"meatbox hook off",
        "enableCommand":"meatbox hook on",
        "message":"Meatbox holds a Claude Code turn when the reply asks the owner without a request. It is on by default and fails open."
    }))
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
        if let Some((Some(stop_span), true)) = root_hooks_stop_span(&bytes) {
            let was_only_stop =
                array_elements(&bytes, stop_span).is_some_and(|items| items.len() == 1);
            if let Some(mut patched) = remove_element(&bytes, stop_span, &claude.entry) {
                if was_only_stop && claude.created_stop_array {
                    let root_start = skip_ws(&patched, 0);
                    let root_end = value_end(&patched, root_start).unwrap_or(patched.len());
                    if let Some((hooks_start, hooks_end)) =
                        object_member_span(&patched, root_start, root_end, "hooks")
                    {
                        patched = remove_object_member(&patched, (hooks_start, hooks_end), "Stop")
                            .unwrap_or(patched);
                    }
                }
                if claude.created_hooks_object {
                    let root_start = skip_ws(&patched, 0);
                    let root_end = value_end(&patched, root_start).unwrap_or(patched.len());
                    if let Some((hooks_start, hooks_end)) =
                        object_member_span(&patched, root_start, root_end, "hooks")
                    {
                        if object_members(&patched, hooks_start, hooks_end)
                            .is_some_and(|members| members.is_empty())
                        {
                            patched =
                                remove_object_member(&patched, (root_start, root_end), "hooks")
                                    .unwrap_or(patched);
                        }
                    }
                }
                if serde_json::from_slice::<Value>(&patched).is_ok() && patched != bytes {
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
                if claude.created_file {
                    if let Ok(value) = serde_json::from_slice::<Value>(&patched) {
                        if value.as_object().is_some_and(|object| object.is_empty()) {
                            let _ = fs::remove_file(path);
                        }
                    }
                }
            }
        }
    } else if claude.created_file {
        let _ = fs::remove_file(path);
    }
    let settings_path = path.clone();
    let remains = entry_remains(&settings_path);
    state.claude = None;
    if disable {
        state.disabled = true;
        save_state(&state)?;
    } else if state.disabled {
        save_state(&state)?;
    } else if let Some(path) = state_path() {
        let _ = fs::remove_file(path);
    }
    let mut output = json!({
        "status": if disable { "disabled" } else { "removed" },
        "settingsPath": settings_path
    });
    if remains {
        output["entryRemains"] = json!(true);
        output["message"] = json!("The check is off, but its entry is still in this settings file because the file was changed or could not be read. Delete the Stop hook that runs meatbox hook check.");
    }
    Ok(output)
}

pub fn status() -> Value {
    let state = load_state();
    let path = state
        .claude
        .as_ref()
        .map(|claude| claude.settings_path.clone());
    let enabled = !state.disabled && path.as_deref().is_some_and(entry_remains);
    json!({
        "enabled": enabled,
        "disabled": state.disabled,
        "settingsPath": path,
        "disableCommand": "meatbox hook off",
        "enableCommand": "meatbox hook on"
    })
}

#[cfg(test)]
mod tests {
    use super::root_hooks_stop_span;

    #[test]
    fn nested_stop_keys_do_not_replace_root_hooks() {
        let raw =
            br#"{"nested":{"Stop":[{"type":"other"}]},"hooks":{"Stop":[{"type":"command"}]}}"#;
        let (Some((start, end)), true) = root_hooks_stop_span(raw).unwrap() else {
            panic!("root hooks.Stop missing");
        };
        assert_eq!(&raw[start..end], br#"[{"type":"command"}]"#);
    }

    #[test]
    fn non_array_root_stop_is_rejected_by_shape_check() {
        let raw = br#"{"hooks":{"Stop":{"type":"command"}}}"#;
        let (Some(span), true) = root_hooks_stop_span(raw).unwrap() else {
            panic!("root hooks.Stop missing");
        };
        assert!(serde_json::from_slice::<Vec<serde_json::Value>>(&raw[span.0..span.1]).is_err());
    }
}
