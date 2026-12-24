use super::*;
use crate::hook::settings::{self, Harness};
use meatbox_harness::T3HarnessAdapter;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{fs, io::Write, os::unix::fs::symlink, path::Path};

const SKILL: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/skill.rs"));

const RULE_LINE: &str = "When you need a decision, approval, or choice from the user, use the meatbox skill instead of asking in chat.";

#[derive(Serialize, Deserialize, Clone, Default)]
#[serde(rename_all = "camelCase")]
struct RuleRecord {
    path: PathBuf,
    digest: String,
}

#[derive(Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct Installation {
    t3_home: Option<PathBuf>,
    environment_id: Option<String>,
    target: PathBuf,
    links: Vec<PathBuf>,
    digest: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    claude_rule: Option<RuleRecord>,
}

fn files(root: &Path, dir: &Path, items: &mut Vec<PathBuf>) -> Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let kind = entry.file_type()?;
        if kind.is_dir() {
            files(root, &path, items)?;
        } else if kind.is_file() {
            items.push(path.strip_prefix(root)?.to_owned());
        } else {
            return Err(invalid("Unmanaged skill entry"));
        }
    }
    Ok(())
}

fn digest(dir: &Path) -> Result<String> {
    if !dir.symlink_metadata()?.is_dir() {
        return Err(invalid("Unmanaged skill directory"));
    }
    let mut items = Vec::new();
    files(dir, dir, &mut items)?;
    items.sort();
    let mut hash = Sha256::new();
    for item in items {
        hash.update(item.as_os_str().as_encoded_bytes());
        hash.update([0]);
        hash.update(Sha256::digest(fs::read(dir.join(item))?));
    }
    Ok(hex::encode(hash.finalize()))
}

fn save(path: &Path, record: &Installation) -> Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(path.parent().ok_or("Missing directory")?)?;
    file.write_all(&serde_json::to_vec(record)?)?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

fn rule_is_unmodified(rule: &RuleRecord) -> Result<bool> {
    Ok(rule.path.symlink_metadata()?.is_file()
        && hex::encode(Sha256::digest(fs::read(&rule.path)?)) == rule.digest)
}

fn absent(path: &Path) -> Result<bool> {
    match path.symlink_metadata() {
        Ok(_) => Ok(false),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(true),
        Err(e) => Err(e.into()),
    }
}

fn install_rule(record: &Path, prior: &mut Installation) -> Result<Value> {
    let path = settings::claude_config_dir()
        .ok_or("Missing HOME")?
        .join("rules/meatbox.md");
    let content = format!("{RULE_LINE}\n");
    let rule = RuleRecord {
        path: path.clone(),
        digest: hex::encode(Sha256::digest(&content)),
    };
    let known = prior.claude_rule.as_ref().filter(|r| r.path == path);
    let status = match (absent(&path)?, known) {
        (true, Some(_)) => "skipped_removed",
        (true, None) => "installed",
        (false, Some(known)) if rule_is_unmodified(known)? => {
            if known.digest == rule.digest {
                "already_installed"
            } else {
                "updated"
            }
        }
        (false, _) => "preserved",
    };
    if matches!(status, "installed" | "updated") {
        settings::atomic(&path, content.as_bytes(), 0o644)?;
        prior.claude_rule = Some(rule);
        fs::create_dir_all(record.parent().ok_or("Missing directory")?)?;
        save(record, prior)?;
    }
    Ok(json!({"status": status, "path": path}))
}

fn remove_rule(prior: &mut Installation) -> Result<Value> {
    let Some(rule) = prior.claude_rule.take() else {
        return Ok(json!({"status": "not_installed"}));
    };
    let status = if absent(&rule.path)? {
        "removed"
    } else if rule_is_unmodified(&rule)? {
        fs::remove_file(&rule.path)?;
        "removed"
    } else {
        "preserved"
    };
    Ok(json!({"status": status, "path": rule.path}))
}

pub fn apply(remove: bool) -> Result<Value> {
    let home = PathBuf::from(env::var_os("HOME").ok_or("Missing HOME")?);
    let path = T3HarnessAdapter::installation().ok_or("Missing HOME")?;
    let root = path.parent().ok_or("Missing installation directory")?;
    let target = root.join("skills/meatbox");
    let detected = Harness::installed();
    let mut prior: Installation = match fs::read(&path) {
        Ok(bytes) => serde_json::from_slice(&bytes)?,
        Err(e) if e.kind() == io::ErrorKind::NotFound => Installation::default(),
        Err(e) => return Err(e.into()),
    };
    let had_rule = prior.claude_rule.is_some();
    let mut rule = if remove {
        remove_rule(&mut prior)
    } else if detected.contains(&Harness::Claude) {
        install_rule(&path, &mut prior)
    } else {
        Ok(json!({"status": "skipped_not_installed"}))
    }
    .unwrap_or_else(settings::failed);
    if !remove {
        rule["line"] = json!(RULE_LINE);
        rule["message"] = json!("Add this line to your own instructions for Codex (~/.codex/AGENTS.md) and Antigravity (~/.gemini/GEMINI.md).");
    }
    let hooks = if remove {
        settings::remove(false)
    } else {
        settings::install(&detected, false)
    }
    .unwrap_or_else(|error| {
        let failed = settings::failed(error);
        json!({"claude": failed, "antigravity": failed})
    });
    let report = |mut output: Value| {
        output["claudeHook"] = hooks["claude"].clone();
        output["antigravityHook"] = hooks["antigravity"].clone();
        output["rule"] = rule.clone();
        output
    };
    let owned = prior.target == target && digest(&target).is_ok_and(|d| d == prior.digest);
    let mut record = Installation {
        target: target.clone(),
        t3_home: T3HarnessAdapter::home(),
        environment_id: T3HarnessAdapter::home_environment(),
        links: if prior.target == target {
            prior.links.clone()
        } else {
            vec![]
        },
        digest: String::new(),
        claude_rule: prior.claude_rule.clone(),
    };
    if !remove {
        if target.symlink_metadata().is_ok() && !owned {
            return Ok(report(json!({"preserved":target})));
        }
        fs::create_dir_all(root.join("skills"))?;
        let temp = tempfile::tempdir_in(root)?;
        for (name, data) in SKILL {
            let file = temp.path().join(name);
            fs::create_dir_all(file.parent().ok_or("Invalid skill path")?)?;
            fs::write(file, data)?;
        }
        record.digest = digest(temp.path())?;
        if !owned || prior.digest != record.digest {
            if owned {
                fs::remove_dir_all(&target)?;
            }
            fs::rename(temp.path(), &target)?;
        }
        save(&path, &record)?;
    }
    for folder in [".agents/skills", ".claude/skills", ".gemini/config/skills"] {
        let link = home.join(folder).join("meatbox");
        match link.symlink_metadata() {
            Ok(meta)
                if meta.is_symlink()
                    && prior.target == target
                    && prior.links.contains(&link)
                    && fs::read_link(&link)? == target =>
            {
                if remove {
                    fs::remove_file(&link)?;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound && !remove => {
                fs::create_dir_all(home.join(folder))?;
                symlink(&target, &link)?;
                if !record.links.contains(&link) {
                    record.links.push(link);
                }
                save(&path, &record)?;
            }
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        }
    }
    if remove {
        if owned {
            fs::remove_dir_all(&target)?;
        }
        if prior.target == target || (prior.target.as_os_str().is_empty() && had_rule) {
            fs::remove_file(path)?;
        } else if had_rule {
            save(&path, &prior)?;
        }
        Ok(report(
            json!({"installed":false,"preserved":target.symlink_metadata().is_ok()}),
        ))
    } else {
        Ok(report(json!({"installed":true,"links":record.links})))
    }
}
