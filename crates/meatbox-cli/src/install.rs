use super::*;
use meatbox_harness::T3HarnessAdapter;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{fs, io::Write, os::unix::fs::symlink, path::Path};

const SKILL: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/skill.rs"));

#[derive(Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct Installation {
    t3_home: Option<PathBuf>,
    environment_id: Option<String>,
    target: PathBuf,
    links: Vec<PathBuf>,
    digest: String,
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

pub fn apply(remove: bool) -> Result<Value> {
    let home = PathBuf::from(env::var_os("HOME").ok_or("Missing HOME")?);
    let path = T3HarnessAdapter::installation().ok_or("Missing HOME")?;
    let root = path.parent().ok_or("Missing installation directory")?;
    let target = root.join("skills/meatbox");
    let claude_present = crate::hook::settings::claude_installed();
    let prior: Installation = match fs::read(&path) {
        Ok(bytes) => serde_json::from_slice(&bytes)?,
        Err(e) if e.kind() == io::ErrorKind::NotFound => Installation::default(),
        Err(e) => return Err(e.into()),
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
    };
    let claude_hook = if remove {
        crate::hook::settings::remove(false).unwrap_or_else(|_| json!({"status":"skipped"}))
    } else if claude_present {
        crate::hook::settings::ensure_installed(false)
            .unwrap_or_else(|_| json!({"status":"skipped_error"}))
    } else {
        json!({"status":"skipped_not_installed","message":"Claude Code was not detected; the Meatbox check will enable on a later install."})
    };
    if !remove {
        if target.symlink_metadata().is_ok() && !owned {
            let mut output = json!({"preserved":target});
            output["claudeHook"] = claude_hook;
            return Ok(output);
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
        if prior.target == target {
            fs::remove_file(path)?;
        }
        let mut output = json!({"installed":false,"preserved":target.symlink_metadata().is_ok()});
        output["claudeHook"] = claude_hook;
        Ok(output)
    } else {
        let mut output = json!({"installed":true,"links":record.links});
        output["claudeHook"] = claude_hook;
        Ok(output)
    }
}
