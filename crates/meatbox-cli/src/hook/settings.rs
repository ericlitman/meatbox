use super::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::BTreeSet,
    fs,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Harness {
    Claude,
    Antigravity,
}

#[derive(Clone, Copy)]
struct Slot {
    group: &'static str,
    event: &'static str,
}

const CLAUDE_SLOT: Slot = Slot {
    group: "hooks",
    event: "PreToolUse",
};
const ANTIGRAVITY_SLOT: Slot = Slot {
    group: "meatbox",
    event: "PreToolUse",
};
const LEGACY_STOP_SLOT: Slot = Slot {
    group: "hooks",
    event: "Stop",
};

#[derive(Serialize, Deserialize, Clone, Default)]
#[serde(rename_all = "camelCase")]
pub struct Edit {
    pub settings_path: PathBuf,
    pub created_file: bool,
    #[serde(default, alias = "createdHooksObject")]
    pub created_group: bool,
    #[serde(default, alias = "createdStopArray")]
    pub created_event: bool,
    #[serde(default)]
    pub entry: Value,
}

impl Harness {
    const ALL: [Self; 2] = [Self::Claude, Self::Antigravity];

    pub fn installed() -> Vec<Self> {
        Self::ALL
            .into_iter()
            .filter(|harness| match harness {
                Self::Claude => claude_installed(),
                Self::Antigravity => antigravity_installed(),
            })
            .collect()
    }

    pub fn key(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Antigravity => "antigravity",
        }
    }

    fn name(self) -> &'static str {
        match self {
            Self::Claude => "Claude Code",
            Self::Antigravity => "Antigravity",
        }
    }

    fn slot(self) -> Slot {
        match self {
            Self::Claude => CLAUDE_SLOT,
            Self::Antigravity => ANTIGRAVITY_SLOT,
        }
    }

    fn settings_path(self) -> Option<PathBuf> {
        match self {
            Self::Claude => Some(claude_config_dir()?.join("settings.json")),
            Self::Antigravity => {
                Some(PathBuf::from(env::var_os("HOME")?).join(".gemini/config/hooks.json"))
            }
        }
    }

    fn entry(self) -> Value {
        let binary = shell_quote(&binary_path());
        let (matcher, command) = match self {
            Self::Claude => (
                "AskUserQuestion",
                format!("{binary} hook check --claude || true"),
            ),
            Self::Antigravity => (
                "ask_question",
                format!("{binary} hook check --antigravity || echo '{{\"decision\":\"allow\"}}'"),
            ),
        };
        json!({
            "matcher": matcher,
            "hooks": [{"type": "command", "command": command, "timeout": 10}]
        })
    }
}

pub(crate) fn claude_config_dir() -> Option<PathBuf> {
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

fn claude_installed() -> bool {
    let Some(home) = env::var_os("HOME").map(PathBuf::from) else {
        return false;
    };
    let Some(config) = claude_config_dir() else {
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

fn antigravity_installed() -> bool {
    let Some(gemini) = env::var_os("HOME").map(|home| PathBuf::from(home).join(".gemini")) else {
        return false;
    };
    ["antigravity", "antigravity-cli", "antigravity-ide"]
        .iter()
        .any(|name| gemini.join(name).exists())
        || fs::read_dir(gemini.join("config"))
            .is_ok_and(|entries| entries.flatten().any(|e| e.file_name() != "skills"))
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

pub(crate) fn atomic(path: &Path, bytes: &[u8], new_file_mode: u32) -> io::Result<()> {
    let resolved = fs::canonicalize(path);
    let path = resolved.as_deref().unwrap_or(path);
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("missing parent"))?;
    fs::create_dir_all(parent)?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    let mode = fs::metadata(path).map_or(new_file_mode, |meta| meta.permissions().mode());
    temp.as_file()
        .set_permissions(fs::Permissions::from_mode(mode))?;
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

fn root_span(bytes: &[u8]) -> Option<(usize, usize)> {
    let start = skip_ws(bytes, 0);
    Some((start, value_end(bytes, start)?))
}

fn group_span(bytes: &[u8], slot: Slot) -> Option<(usize, usize)> {
    let (start, end) = root_span(bytes)?;
    object_member_span(bytes, start, end, slot.group)
}

fn root_slot_span(bytes: &[u8], slot: Slot) -> Option<(Option<(usize, usize)>, bool)> {
    let (root_start, root_end) = root_span(bytes)?;
    if bytes.get(root_start) != Some(&b'{') || bytes.get(root_end - 1) != Some(&b'}') {
        return None;
    }
    let Some((group_start, group_end)) = group_span(bytes, slot) else {
        return Some((None, true));
    };
    if bytes.get(group_start) != Some(&b'{') || bytes.get(group_end - 1) != Some(&b'}') {
        return Some((None, false));
    }
    Some((
        object_member_span(bytes, group_start, group_end, slot.event),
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

fn slot_entries(bytes: &[u8], slot: Slot) -> Option<Vec<Value>> {
    let (Some(span), true) = root_slot_span(bytes, slot)? else {
        return None;
    };
    array_elements(bytes, span)?
        .into_iter()
        .map(|(start, end)| serde_json::from_slice(&bytes[start..end]).ok())
        .collect()
}

fn append_member(
    bytes: &[u8],
    object: (usize, usize),
    key: &str,
    value: &Value,
) -> Option<Vec<u8>> {
    let mut add = Vec::new();
    if !object_members(bytes, object.0, object.1)?.is_empty() {
        add.push(b',');
    }
    add.extend(serde_json::to_vec(key).ok()?);
    add.push(b':');
    add.extend(serde_json::to_vec(value).ok()?);
    let mut out = bytes.to_vec();
    out.splice(object.1 - 1..object.1 - 1, add);
    Some(out)
}

fn insert(
    bytes: &[u8],
    slot: Slot,
    prior: Option<&Value>,
    new: &Value,
) -> Result<(Vec<u8>, bool, bool)> {
    let (patched, created_group, created_event) =
        if let Some((Some(span), true)) = root_slot_span(bytes, slot) {
            let entries = slot_entries(bytes, slot).ok_or("invalid hooks")?;
            let index = entries.iter().position(|entry| Some(entry) == prior);
            let patched = match index {
                Some(index) => replace_element(bytes, span, index, new),
                None => append_element(bytes, span, new),
            };
            (patched, false, false)
        } else if let Some(group) = group_span(bytes, slot) {
            let patched = append_member(bytes, group, slot.event, &json!([new]));
            (patched, false, true)
        } else {
            let root = root_span(bytes).ok_or("invalid settings")?;
            let patched = append_member(bytes, root, slot.group, &json!({slot.event: [new]}));
            (patched, true, true)
        };
    Ok((
        patched.ok_or("invalid hooks")?,
        created_group,
        created_event,
    ))
}

fn extract(
    bytes: &[u8],
    slot: Slot,
    predicate: impl Fn(&Value) -> bool,
    created_group: bool,
    created_event: bool,
) -> Option<Vec<u8>> {
    let mut out = bytes.to_vec();
    while let Some(index) = slot_entries(&out, slot)?.iter().position(&predicate) {
        let (span, _) = root_slot_span(&out, slot)?;
        out = remove_element(&out, span?, index)?;
    }
    if out == bytes {
        return None;
    }
    if created_event && slot_entries(&out, slot)?.is_empty() {
        out = remove_object_member(&out, group_span(&out, slot)?, slot.event)?;
    }
    if created_group {
        let group = group_span(&out, slot)?;
        if object_members(&out, group.0, group.1)?.is_empty() {
            out = remove_object_member(&out, root_span(&out)?, slot.group)?;
        }
    }
    Some(out)
}

fn runs_check(group: &Value) -> bool {
    group["hooks"].as_array().is_some_and(|hooks| {
        hooks.iter().any(|item| {
            item["type"] == "command"
                && item["command"]
                    .as_str()
                    .is_some_and(|s| s.contains("meatbox") && s.contains("hook check"))
        })
    })
}

fn only_hook(group: &Value) -> Option<&Value> {
    match group["hooks"].as_array()?.as_slice() {
        [hook] => Some(hook),
        _ => None,
    }
}

fn is_entry(group: &Value, entry: &Value) -> bool {
    only_hook(group).is_some_and(|hook| hook["command"] == entry["hooks"][0]["command"])
}

fn is_legacy_stop_entry(group: &Value) -> bool {
    group.get("matcher").is_none()
        && only_hook(group).is_some_and(|hook| {
            hook["type"] == "command"
                && hook["command"]
                    .as_str()
                    .is_some_and(|s| s.ends_with("' hook check --claude || true"))
        })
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

fn remove_element(bytes: &[u8], span: (usize, usize), index: usize) -> Option<Vec<u8>> {
    let elements = array_elements(bytes, span)?;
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

fn entry_remains(path: &Path, harness: Harness) -> bool {
    match fs::read(path) {
        Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
            Ok(settings) => settings[harness.slot().group]
                .as_object()
                .is_some_and(|events| {
                    events
                        .values()
                        .filter_map(Value::as_array)
                        .flatten()
                        .any(runs_check)
                }),
            Err(_) => {
                let text = String::from_utf8_lossy(&bytes);
                text.contains("meatbox") && text.contains("hook check")
            }
        },
        Err(error) => error.kind() != io::ErrorKind::NotFound,
    }
}

fn ensure(state: &mut HookState, harness: Harness, requested: bool) -> Result<Value> {
    if state.disabled {
        let mut output = remove_from(state, harness)?;
        output["status"] = json!("disabled");
        output["enableCommand"] = json!("meatbox hook on");
        return Ok(output);
    }
    let slot = harness.slot();
    let path = harness.settings_path().ok_or("missing HOME")?;
    let skipped = |status: &str| json!({"status": status, "settingsPath": path});
    let (raw, created_file) = match fs::read(&path) {
        Ok(bytes) => (bytes, false),
        Err(e) if e.kind() == io::ErrorKind::NotFound => (b"{}\n".to_vec(), true),
        Err(_) => return Ok(skipped("skipped_unreadable")),
    };
    let well_formed = serde_json::from_slice::<Value>(&raw).is_ok_and(|value| value.is_object())
        && match root_slot_span(&raw, slot) {
            Some((Some(_), true)) => slot_entries(&raw, slot).is_some(),
            Some((None, valid)) => valid,
            _ => false,
        };
    if !well_formed {
        return Ok(skipped("skipped_malformed"));
    }
    let mut edit = Edit {
        settings_path: path.clone(),
        created_file,
        entry: harness.entry(),
        ..Edit::default()
    };
    let mut buffer = raw.clone();
    let mut clears_legacy = false;
    if harness == Harness::Claude {
        let legacy = state
            .legacy_stop
            .clone()
            .filter(|legacy| legacy.settings_path == path);
        let stops = slot_entries(&raw, LEGACY_STOP_SLOT).unwrap_or_default();
        if legacy.is_some() && !requested {
            if stops
                .iter()
                .any(|s| runs_check(s) && !is_legacy_stop_entry(s))
            {
                let mut output = skipped("skipped_modified");
                output["entryRemains"] = json!(true);
                return Ok(output);
            }
            if !created_file && !stops.iter().any(is_legacy_stop_entry) {
                let mut output = skipped("skipped_removed");
                output["enableCommand"] = json!("meatbox hook on");
                return Ok(output);
            }
        }
        clears_legacy = legacy.is_some();
        let legacy = legacy.unwrap_or_default();
        if let Some(patched) = extract(
            &raw,
            LEGACY_STOP_SLOT,
            is_legacy_stop_entry,
            legacy.created_group,
            legacy.created_event,
        ) {
            buffer = patched;
            edit.created_file |= legacy.created_file;
            edit.created_group |= legacy.created_group;
        }
    }
    let prior = state
        .hooks
        .get(&harness)
        .filter(|prior| prior.settings_path == path);
    let entries = slot_entries(&buffer, slot).unwrap_or_default();
    let present = prior.filter(|prior| entries.contains(&prior.entry));
    let status = if present.is_none() && entries.iter().any(runs_check) {
        "skipped_modified"
    } else if present.is_none() && prior.is_some() && !created_file && !requested {
        "skipped_removed"
    } else if present.is_some_and(|prior| prior.entry == edit.entry) {
        "already_enabled"
    } else {
        "enabled"
    };
    if let Some(prior) = present {
        edit.created_file |= prior.created_file;
        edit.created_group |= prior.created_group;
        edit.created_event |= prior.created_event;
    }
    if status == "enabled" {
        let (patched, created_group, created_event) = insert(
            &buffer,
            slot,
            present.map(|prior| &prior.entry),
            &edit.entry,
        )?;
        buffer = patched;
        edit.created_group |= created_group;
        edit.created_event |= created_event;
    }
    if serde_json::from_slice::<Value>(&buffer).is_err() {
        return Ok(skipped("skipped_malformed"));
    }
    if buffer != raw {
        atomic(&path, &buffer, 0o600)?;
    }
    if clears_legacy {
        state.legacy_stop = None;
    }
    if matches!(status, "enabled" | "already_enabled") {
        state.hooks.insert(harness, edit);
    }
    let mut output = skipped(status);
    output["disableCommand"] = json!("meatbox hook off");
    output["enableCommand"] = json!("meatbox hook on");
    Ok(output)
}

fn strip(
    path: &Path,
    harness: Harness,
    managed: Option<&Edit>,
    legacy: Option<&Edit>,
) -> io::Result<()> {
    let Ok(raw) = fs::read(path) else {
        return Ok(());
    };
    let mut buffer = raw.clone();
    if harness == Harness::Claude {
        let (created_group, created_event) = legacy.map_or((false, false), |edit| {
            (edit.created_group, edit.created_event)
        });
        buffer = extract(
            &buffer,
            LEGACY_STOP_SLOT,
            is_legacy_stop_entry,
            created_group,
            created_event,
        )
        .unwrap_or(buffer);
    }
    if let Some(edit) = managed {
        buffer = extract(
            &buffer,
            harness.slot(),
            |group| is_entry(group, &edit.entry),
            edit.created_group,
            edit.created_event,
        )
        .unwrap_or(buffer);
    }
    let Ok(left) = serde_json::from_slice::<Value>(&buffer) else {
        return Ok(());
    };
    if buffer == raw {
        return Ok(());
    }
    if left == json!({})
        && managed
            .into_iter()
            .chain(legacy)
            .any(|edit| edit.created_file)
    {
        return fs::remove_file(path);
    }
    atomic(path, &buffer, 0o600)
}

fn remove_from(state: &mut HookState, harness: Harness) -> Result<Value> {
    let managed = state.hooks.get(&harness);
    let legacy = state
        .legacy_stop
        .as_ref()
        .filter(|_| harness == Harness::Claude);
    let mut paths: BTreeSet<PathBuf> = managed
        .into_iter()
        .chain(legacy)
        .map(|edit| edit.settings_path.clone())
        .collect();
    if paths.is_empty() {
        paths.extend(harness.settings_path());
    }
    for path in &paths {
        let here = |edit: &&Edit| edit.settings_path == *path;
        strip(path, harness, managed.filter(here), legacy.filter(here))?;
    }
    state.hooks.remove(&harness);
    if harness == Harness::Claude {
        state.legacy_stop = None;
    }
    let remains = paths.iter().find(|path| entry_remains(path, harness));
    let mut output = json!({"settingsPath": remains.or(paths.first())});
    if remains.is_some() {
        output["entryRemains"] = json!(true);
        output["message"] = json!("The check is off, but its entry is still in this settings file because the file was changed or could not be read. Delete the hook that runs meatbox hook check.");
    }
    Ok(output)
}

pub(crate) fn failed(error: ServiceError) -> Value {
    json!({"status": "skipped_error", "message": error.to_string()})
}

pub fn install(detected: &[Harness], requested: bool) -> Result<Value> {
    let mut state = load_state();
    if requested {
        state.disabled = false;
    }
    let mut output = json!({});
    for harness in Harness::ALL {
        output[harness.key()] = if detected.contains(&harness) {
            ensure(&mut state, harness, requested).unwrap_or_else(failed)
        } else {
            let message = format!(
                "{} was not detected; the Meatbox check will enable on a later install.",
                harness.name()
            );
            json!({"status": "skipped_not_installed", "message": message})
        };
    }
    save_state(&state)?;
    Ok(output)
}

pub fn enable() -> Result<Value> {
    install(&Harness::installed(), true)
}

pub fn remove(disable: bool) -> Result<Value> {
    let mut state = load_state();
    state.disabled |= disable;
    let mut output = json!({});
    for harness in Harness::ALL {
        output[harness.key()] = match remove_from(&mut state, harness) {
            Ok(mut report) => {
                report["status"] = json!(if disable { "disabled" } else { "removed" });
                report
            }
            Err(error) => failed(error),
        };
    }
    if state.disabled || !state.hooks.is_empty() || state.legacy_stop.is_some() {
        save_state(&state)?;
    } else if let Some(path) = state_path() {
        let _ = fs::remove_file(path);
    }
    Ok(output)
}

pub fn status() -> Value {
    let state = load_state();
    let mut output = json!({
        "enabled": false,
        "disabled": state.disabled,
        "disableCommand": "meatbox hook off",
        "enableCommand": "meatbox hook on"
    });
    for harness in Harness::ALL {
        let path = state.hooks.get(&harness).map(|edit| &edit.settings_path);
        let enabled = !state.disabled
            && path
                .and_then(|path| slot_entries(&fs::read(path).ok()?, harness.slot()))
                .is_some_and(|entries| entries.iter().any(runs_check));
        output[harness.key()] = json!({"enabled": enabled, "settingsPath": path});
        if enabled {
            output["enabled"] = json!(true);
        }
    }
    output
}

#[cfg(test)]
mod tests {
    use super::{root_slot_span, CLAUDE_SLOT};

    #[test]
    fn nested_event_keys_do_not_replace_root_hooks() {
        let raw =
            br#"{"nested":{"PreToolUse":[{"type":"other"}]},"hooks":{"PreToolUse":[{"type":"command"}]}}"#;
        let (Some((start, end)), true) = root_slot_span(raw, CLAUDE_SLOT).unwrap() else {
            panic!("root hooks.PreToolUse missing");
        };
        assert_eq!(&raw[start..end], br#"[{"type":"command"}]"#);
    }

    #[test]
    fn non_array_root_event_is_rejected_by_shape_check() {
        let raw = br#"{"hooks":{"PreToolUse":{"type":"command"}}}"#;
        let (Some(span), true) = root_slot_span(raw, CLAUDE_SLOT).unwrap() else {
            panic!("root hooks.PreToolUse missing");
        };
        assert!(serde_json::from_slice::<Vec<serde_json::Value>>(&raw[span.0..span.1]).is_err());
    }
}
