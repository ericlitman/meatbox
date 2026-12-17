use super::*;
use meatbox_core::{ContentDigest, ReplyAttachment, TerminalOutcome};
use sha2::{Digest, Sha256};
use std::{io::Write, os::unix::fs::MetadataExt, path::Path};
use tempfile::NamedTempFile;

pub fn run(
    client: &Client,
    request_id: RequestId,
    digest: Option<ContentDigest>,
    out: Option<PathBuf>,
    force: bool,
) -> Result<Value> {
    let destination = match (out, &digest) {
        (Some(path), _) => path,
        (None, Some(_)) => PathBuf::from("."),
        _ => return Err(invalid("use --out DIR to download all files")),
    };
    if destination.to_str().is_none_or(str::is_empty) {
        return Err(invalid("unsafe destination"));
    }
    let detail = requests::get(client, &request_id)?;
    let Some(TerminalOutcome::Answered(record)) =
        serde_json::from_value(detail["outcome"].clone())?
    else {
        return Err(invalid("no current answer"));
    };
    if record.submission.request_id != request_id
        || detail["request"]["identity"]["requestId"] != request_id.as_str()
        || detail["request"]["identity"]["workspaceId"] != client.account()?.as_str()
    {
        return Err("request mismatch".into());
    }
    let mut files = Vec::new();
    let mut written = std::collections::HashSet::new();
    for file in record.submission.answer.attachments() {
        if digest.as_ref().is_some_and(|d| d != &file.digest) {
            continue;
        }
        if !file.valid() {
            return Err("invalid attachment metadata".into());
        }
        let path = if digest.is_none() || destination.is_dir() {
            std::fs::create_dir_all(&destination)?;
            let path = destination.join(component(&file.filename));
            if std::fs::metadata(&path).is_ok_and(|m| written.contains(&(m.dev(), m.ino()))) {
                return Err(invalid("duplicate filename, download by digest instead"));
            }
            path
        } else {
            destination.clone()
        };
        save(client, file, &path, force)?;
        let saved = std::fs::metadata(&path)?;
        written.insert((saved.dev(), saved.ino()));
        let mut result = json!(file);
        result["path"] = json!(path);
        result["verified"] = json!(true);
        files.push(result);
    }
    if digest.is_some() && files.is_empty() {
        return Err(invalid("digest not in current answer"));
    }
    Ok(json!({"requestId":request_id,"eventId":record.event_id,"files":files}))
}

fn component(name: &str) -> String {
    const MAX: usize = 255;
    const STEM: usize = 200;
    if name.len() <= MAX {
        return name.to_owned();
    }
    let (stem, extension) = match name.rsplit_once('.') {
        Some((stem, ext)) if ext.len() < MAX - STEM => (stem, &name[stem.len()..]),
        _ => (name, ""),
    };
    let mut end = MAX - extension.len();
    while !stem.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}{extension}", &stem[..end])
}

fn save(client: &Client, file: &ReplyAttachment, path: &Path, force: bool) -> Result<()> {
    if path.is_symlink() || (path.exists() && !path.is_file()) {
        return Err(invalid("unsafe output file"));
    }
    let mut temp = NamedTempFile::new_in(path.parent().ok_or_else(|| invalid("missing parent"))?)?;
    let mut reader = client.blob(&file.digest)?;
    let mut hash = Sha256::new();
    let mut size = 0;
    let mut buffer = [0; 65536];
    loop {
        let n = reader.read(&mut buffer)?;
        if n == 0 {
            break;
        }
        size += n as u64;
        if size > file.byte_size {
            return Err("attachment too large".into());
        }
        hash.update(&buffer[..n]);
        temp.write_all(&buffer[..n])?;
    }
    if size != file.byte_size || hex::encode(hash.finalize()) != file.digest.as_str()[7..] {
        return Err("attachment verification failed".into());
    }
    temp.as_file().sync_all()?;
    if force {
        temp.persist(path)?;
    } else {
        temp.persist_noclobber(path).map_err(|e| e.error)?;
    }
    Ok(())
}
