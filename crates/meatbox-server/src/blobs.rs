use super::*;
use axum::{body::Body, http::header, routing::put};
use futures_util::{stream, StreamExt};
use meatbox_core::{AnswerPayload, Availability, ContentDigest, DecisionRequest, TerminalOutcome};
use std::{
    fs,
    io::{ErrorKind, Seek, SeekFrom},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/uploads/init", post(init))
        .route("/v1/uploads/{upload_id}", put(upload).delete(abort))
        .route("/v1/blobs/{sha256_hex}", get(download))
}

impl Account {
    fn blob(&self, hex: &str) -> PathBuf {
        self.blobs.join(&self.account_id).join(&hex[..2]).join(hex)
    }
    fn part(&self, upload: &str) -> Result<PathBuf> {
        let attempt = B64.encode(random::<16>()?);
        Ok(self
            .blobs
            .join(".tmp")
            .join(format!("{upload}.{attempt}.part")))
    }
}

pub(super) fn private_dir(path: &std::path::Path) -> std::io::Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)
}

pub(super) fn sync_dirs(from: &std::path::Path, root: &std::path::Path) -> std::io::Result<()> {
    for dir in from.ancestors().take_while(|d| d.starts_with(root)) {
        fs::File::open(dir)?.sync_all()?;
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FileSpec {
    digest: ContentDigest,
    byte_size: i64,
    media_type: String,
}

const UPLOAD_IDLE_SECONDS: i64 = 3600;

async fn init(auth: Auth, Json(input): Json<Value>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        let operation = input["operationKind"].as_str().ok_or(INVALID)?;
        let owner_upload = match operation {
            "replyAttachment" => {
                caller.require_owner()?;
                true
            }
            "buildCheck" if caller.require_owner().is_ok() => true,
            _ => {
                caller.operation(operation)?;
                false
            }
        };
        let project = inbox::resolve(conn, account, caller, &input, operation)?;
        let files: Vec<FileSpec> =
            serde_json::from_value(input["files"].clone()).map_err(|_| INVALID)?;
        let mut uploads = Vec::new();
        let expires = now() + UPLOAD_IDLE_SECONDS;
        for file in files {
            if operation == "replyAttachment"
                && file.byte_size > meatbox_core::MAX_REPLY_ATTACHMENT_BYTES as i64
            {
                return Err(Error::new(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "upload_too_large",
                ));
            }
            if file.byte_size < 0 || file.media_type.trim().is_empty() {
                return Err(INVALID);
            }
            let hex = &file.digest.as_str()[7..];
            let present = Claimant {
                account: &account.account_id,
                project: &project.project_id,
                credential: &caller.credential_id,
                owner_uploads: owner_upload,
            }
            .attachable_size(conn, hex)?;
            if present.is_some_and(|n| n != file.byte_size) {
                return Err(INVALID);
            }
            let upload = id("upl")?;
            let mut entry = json!({"digest":file.digest,"expiresAt":timestamp(expires)?,
                "status":"alreadyPresent"});
            if present.is_none() {
                entry["status"] = json!("uploadRequired");
                entry["uploadId"] = json!(upload);
            }
            conn.execute(
                "INSERT INTO staged_uploads (upload_id,account_id,project_id,credential_id,
                sha256_hex,byte_size,status,expires_at,operation_kind)
                VALUES (?,?,?,?,?,?,?,?,?)",
                params![
                    upload,
                    account.account_id,
                    project.project_id,
                    caller.credential_id,
                    hex,
                    file.byte_size,
                    if present.is_some() {
                        "uploaded"
                    } else {
                        "pending"
                    },
                    expires,
                    operation
                ],
            )?;
            uploads.push(entry);
        }
        Ok(Json(json!({"resolvedProjectId":project.project_id,"uploads":uploads})).into_response())
    })
    .await
}

struct Pending {
    hex: String,
    size: u64,
    expires: i64,
}

fn pending(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    upload: &str,
    at: i64,
) -> Result<Pending> {
    let (hex, size, project, expires): (String, i64, String, i64) = conn
        .query_row(
            "SELECT sha256_hex,byte_size,project_id,expires_at FROM staged_uploads
            WHERE account_id=? AND credential_id=? AND upload_id=? AND
            status='pending' AND expires_at>?",
            params![account.account_id, caller.credential_id, upload, at],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()?
        .ok_or(MISSING)?;
    caller.project(&project)?;
    Ok(Pending {
        hex,
        size: size as u64,
        expires,
    })
}

async fn still_pending(auth: &Auth, upload: &str) -> Result<Pending> {
    let headers = auth.headers.clone();
    let upload = upload.to_owned();
    auth.db
        .clone()
        .transaction(Access::Read, move |conn, account| {
            let caller = credentials::authenticate(conn, account, &headers)?;
            Ok((pending(conn, account, &caller, &upload, now())?, true))
        })
        .await
}

async fn extend(auth: &Auth, upload: &str, arrived: i64) -> Result<i64> {
    let headers = auth.headers.clone();
    let upload = upload.to_owned();
    auth.db
        .clone()
        .transaction(Access::Write, move |conn, account| {
            let caller = credentials::authenticate(conn, account, &headers)?;
            pending(conn, account, &caller, &upload, arrived)?;
            let expires = arrived + UPLOAD_IDLE_SECONDS;
            conn.execute(
                "UPDATE staged_uploads SET expires_at=? WHERE upload_id=?",
                params![expires, upload],
            )?;
            Ok((expires, true))
        })
        .await
}

fn idle_deadline(expires: i64) -> Result<tokio::time::Instant> {
    Ok(tokio::time::Instant::now() + until(expires).ok_or(MISSING)?)
}

async fn upload(auth: Auth, Path(upload): Path<String>, body: Body) -> Result<Response> {
    let db = auth.db.clone();
    let mut changed = std::pin::pin!(db.changed.notified());
    changed.as_mut().enable();
    let Pending {
        hex,
        size,
        mut expires,
    } = still_pending(&auth, &upload).await?;
    let mut deadline = idle_deadline(expires)?;
    let path = auth.db.account.part(&upload)?;
    let (file, part) = tokio::task::spawn_blocking(move || {
        fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&path)
            .map(|file| (file, PartFile(path)))
    })
    .await
    .map_err(|_| INTERNAL)??;
    let mut file = tokio::fs::File::from_std(file);
    let mut bytes = body.into_data_stream();
    let mut hash = Sha256::new();
    let mut remaining = size;
    loop {
        tokio::select! {
            biased;
            chunk = bytes.next() => {
                let Some(chunk) = chunk else {
                    break;
                };
                let arrived = now();
                let chunk = chunk.map_err(|_| INVALID)?;
                remaining = remaining.checked_sub(chunk.len() as u64).ok_or(Error::new(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "upload_too_large",
                ))?;
                hash.update(&chunk);
                if arrived + UPLOAD_IDLE_SECONDS > expires {
                    expires = extend(&auth, &upload, arrived).await?;
                    deadline = idle_deadline(expires)?;
                }
                file.write_all(&chunk).await?;
            }
            () = &mut changed => {
                changed.set(db.changed.notified());
                changed.as_mut().enable();
                still_pending(&auth, &upload).await?;
            }
            () = tokio::time::sleep_until(deadline) => return Err(MISSING),
        }
    }
    if remaining != 0 || hex::encode(hash.finalize()) != hex {
        return Err(Error::new(
            StatusCode::UNPROCESSABLE_ENTITY,
            "digest_mismatch",
        ));
    }
    file.flush().await?;
    file.sync_all().await?;
    auth.run(move |conn, account, caller| {
        pending(conn, account, caller, &upload, now())?;
        part.install(conn, account, &hex, size)?;
        conn.execute(
            "UPDATE staged_uploads SET status='uploaded' WHERE upload_id=?",
            [upload],
        )?;
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}

struct PartFile(PathBuf);

impl PartFile {
    fn install(self, conn: &Connection, account: &Account, hex: &str, size: u64) -> Result<()> {
        let path = account.blob(hex);
        let shard = path.parent().ok_or(INTERNAL)?;
        private_dir(shard)?;
        fs::rename(&self.0, &path)?;
        sync_dirs(shard, account.blobs.parent().ok_or(INTERNAL)?)?;
        conn.execute(
            "INSERT OR IGNORE INTO blobs VALUES (?,?,?)",
            params![account.account_id, hex, size as i64],
        )?;
        Ok(())
    }
}

impl Drop for PartFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

async fn abort(auth: Auth, Path(upload): Path<String>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        if conn.execute(
            "UPDATE staged_uploads SET status='aborted',expires_at=?
            WHERE account_id=? AND credential_id=? AND upload_id=? AND
            status!='attached'",
            params![now(), account.account_id, caller.credential_id, upload],
        )? == 0
        {
            return Err(MISSING);
        }
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}

fn remove(path: PathBuf) -> Result<()> {
    match fs::remove_file(&path) {
        Ok(()) => Ok(fs::File::open(path.parent().ok_or(INTERNAL)?)?.sync_all()?),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e.into()),
    }
}

pub(super) fn remove_orphans(conn: &Connection, account: &Account) -> Result<()> {
    let shards = match fs::read_dir(account.blobs.join(&account.account_id)) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        shards => shards?,
    };
    for shard in shards {
        for file in fs::read_dir(shard?.path())? {
            let path = file?.path();
            let hex = path.file_name().and_then(|name| name.to_str());
            let known: bool = conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM blobs WHERE account_id=?1 AND sha256_hex=?2)
                OR EXISTS(SELECT 1 FROM staged_uploads WHERE account_id=?1 AND sha256_hex=?2)",
                params![account.account_id, hex],
                |r| r.get(0),
            )?;
            if !known {
                remove(path)?;
            }
        }
    }
    Ok(())
}

const UPLOAD_GC_INTERVAL: std::time::Duration = std::time::Duration::from_secs(60);

pub(super) async fn collect(db: App) {
    let start = tokio::time::Instant::now() + UPLOAD_GC_INTERVAL;
    let mut ticks = tokio::time::interval_at(start, UPLOAD_GC_INTERVAL);
    loop {
        ticks.tick().await;
        if let Err(e) = gc(&db).await {
            eprintln!("Upload GC: {e:?}");
        }
    }
}

impl Service {
    pub async fn gc_expired_uploads(&self) -> std::result::Result<(), ServiceError> {
        gc(&self.db).await.map_err(|e| e.1.into())
    }
}

async fn gc(db: &App) -> Result<()> {
    db.clone()
        .transaction(Access::Write, |conn, account| {
            let cutoff = now();
            let mut stmt = conn.prepare(
                "SELECT sha256_hex FROM staged_uploads
                WHERE account_id=? AND expires_at<=?",
            )?;
            let mut rows = stmt.query(params![account.account_id, cutoff])?;
            while let Some(row) = rows.next()? {
                let hex: String = row.get(0)?;
                let pinned: bool = conn.query_row(
                    "SELECT EXISTS(SELECT 1 FROM staged_uploads
            WHERE account_id=?1 AND sha256_hex=?2 AND expires_at>?3 AND status IN
            ('pending','uploaded'))
            OR EXISTS(SELECT 1 FROM request_revision_blobs WHERE account_id=?1 AND
            sha256_hex=?2)",
                    params![account.account_id, hex, cutoff],
                    |r| r.get(0),
                )?;
                if !pinned {
                    conn.execute(
                        "DELETE FROM blobs WHERE account_id=? AND sha256_hex=?",
                        params![account.account_id, hex],
                    )?;
                    remove(account.blob(&hex))?;
                }
            }
            conn.execute(
                "DELETE FROM staged_uploads WHERE account_id=? AND expires_at<=?",
                params![account.account_id, cutoff],
            )?;
            Ok(((), true))
        })
        .await
}

struct Claimant<'a> {
    account: &'a str,
    project: &'a str,
    credential: &'a str,
    owner_uploads: bool,
}

const STAGED_BY_CLAIMANT: &str = "s.credential_id=?4 OR ?6 AND
    s.operation_kind IN ('buildCheck','replyAttachment')
    AND s.credential_id IN (
    SELECT credential_id FROM credentials WHERE account_id=?1 AND kind='owner_device'
    AND allow_all_projects AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at>?5)
    AND EXISTS(SELECT 1 FROM json_each(allowed_operations_json)
    WHERE value IN ('*','manage')))";

impl Claimant<'_> {
    fn attachable_size(&self, conn: &Connection, hex: &str) -> Result<Option<i64>> {
        Ok(conn
            .query_row(
                &format!(
                    "SELECT byte_size FROM blobs WHERE account_id=?1 AND sha256_hex=?2 AND
                    (EXISTS(SELECT 1 FROM staged_uploads s WHERE s.account_id=?1 AND
                    s.sha256_hex=?2 AND s.project_id=?3 AND s.status='uploaded'
                    AND s.expires_at>?5 AND ({STAGED_BY_CLAIMANT}))
                    OR EXISTS(SELECT 1 FROM revision_blobs
                    WHERE account_id=?1 AND sha256_hex=?2 AND project_id=?3
                    AND (published OR publisher_id=?4)))"
                ),
                params![
                    self.account,
                    hex,
                    self.project,
                    self.credential,
                    now(),
                    self.owner_uploads
                ],
                |r| r.get(0),
            )
            .optional()?)
    }

    fn claim_file(
        &self,
        conn: &Connection,
        request: &DecisionRequest,
        digest: &ContentDigest,
        size: u64,
    ) -> Result<()> {
        let hex = &digest.as_str()[7..];
        if self.attachable_size(conn, hex)? != Some(size as i64) {
            return Err(missing_blob());
        }
        self.claim(conn, request, hex)
    }

    fn claim(&self, conn: &Connection, request: &DecisionRequest, hex: &str) -> Result<()> {
        conn.execute(
            "INSERT OR IGNORE INTO request_revision_blobs VALUES (?,?,?,?)",
            params![
                request.identity.request_id.as_str(),
                request.revision.revision,
                self.account,
                hex
            ],
        )?;
        conn.execute(
            &format!(
                "UPDATE staged_uploads AS s SET status='attached' WHERE s.account_id=?1 AND
                s.sha256_hex=?2 AND s.project_id=?3 AND s.status='uploaded'
                AND ({STAGED_BY_CLAIMANT})"
            ),
            params![
                self.account,
                hex,
                self.project,
                self.credential,
                now(),
                self.owner_uploads
            ],
        )?;
        Ok(())
    }
}

fn missing_blob() -> Error {
    Error::new(StatusCode::UNPROCESSABLE_ENTITY, "missing_blob")
}

pub(super) fn attach(conn: &Connection, request: &DecisionRequest) -> Result<()> {
    let claimant = Claimant {
        account: request.authority.recipient_id.as_str(),
        project: request.identity.project_id.as_str(),
        credential: request.authority.publisher_id.as_str(),
        owner_uploads: false,
    };
    for file in &request.evidence.attachments {
        let Availability::Present(media) = &file.availability else {
            continue;
        };
        claimant.claim_file(conn, request, &media.digest, media.byte_size)?;
    }
    Ok(())
}

pub(super) fn promote_answer_blobs(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    request: &DecisionRequest,
) -> Result<()> {
    let Some(TerminalOutcome::Answered(record)) = &request.outcome else {
        return Ok(());
    };
    let claimant = Claimant {
        account: &account.account_id,
        project: request.identity.project_id.as_str(),
        credential: &caller.credential_id,
        owner_uploads: caller.require_owner().is_ok(),
    };
    for file in record.submission.answer.attachments() {
        claimant.claim_file(conn, request, &file.digest, file.byte_size)?;
    }
    let AnswerPayload::BuildCheck(answer) = &record.submission.answer else {
        return Ok(());
    };
    let ids = answer.checks.iter().flat_map(|check| &check.attachment_ids);
    for digest in ids.filter_map(|id| id.as_str().parse::<ContentDigest>().ok()) {
        let hex = &digest.as_str()[7..];
        if claimant.attachable_size(conn, hex)?.is_none() {
            return Err(missing_blob());
        }
        claimant.claim(conn, request, hex)?;
    }
    Ok(())
}

enum Span {
    Whole,
    Part(u64, u64),
    Unsatisfiable,
}

fn span(header: &str, size: u64) -> Span {
    match header.strip_prefix("bytes=") {
        Some(set) if !set.contains(',') => {
            range(set, size).map_or(Span::Unsatisfiable, |(start, end)| Span::Part(start, end))
        }
        _ => Span::Whole,
    }
}

fn range(set: &str, size: u64) -> Option<(u64, u64)> {
    let (start, end) = set.split_once('-')?;
    let last = size.checked_sub(1)?;
    if start.is_empty() {
        let suffix = position(end)?;
        return (suffix > 0).then_some((size.saturating_sub(suffix), last));
    }
    let first = position(start)?;
    let last = if end.is_empty() {
        last
    } else {
        last.min(position(end)?)
    };
    (first <= last).then_some((first, last))
}

fn position(digits: &str) -> Option<u64> {
    (!digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()))
        .then(|| digits.parse().unwrap_or(u64::MAX))
}

fn visible_size(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    hex: &str,
) -> Result<Option<i64>> {
    Ok(conn
        .query_row(
            "SELECT byte_size FROM blobs WHERE account_id=?1 AND sha256_hex=?2
         AND (EXISTS(
             SELECT 1 FROM revision_blobs WHERE account_id=?1 AND sha256_hex=?2
             AND (?3 OR project_id IN (SELECT value FROM json_each(?4)))
             AND (published OR publisher_id=?5 OR ?7))
         OR EXISTS(
             SELECT 1 FROM staged_uploads s WHERE s.account_id=?1 AND s.sha256_hex=?2
             AND s.status='uploaded' AND s.expires_at>?6
             AND (?3 OR s.project_id IN (SELECT value FROM json_each(?4)))
             AND (s.credential_id=?5 OR ?7 AND
             s.operation_kind IN ('buildCheck','replyAttachment')
             AND s.credential_id IN (
                 SELECT credential_id FROM credentials WHERE account_id=?1
                 AND kind='owner_device' AND allow_all_projects AND revoked_at IS NULL
                 AND (expires_at IS NULL OR expires_at>?6)
                 AND EXISTS(SELECT 1 FROM json_each(allowed_operations_json)
                 WHERE value IN ('*','manage'))))))",
            params![
                account.account_id,
                hex,
                caller.grants.allow_all_projects,
                serde_json::to_string(&caller.grants.allowed_project_ids)?,
                caller.credential_id,
                now(),
                caller.require_owner().is_ok()
            ],
            |r| r.get(0),
        )
        .optional()?)
}

async fn download(auth: Auth, Path(hex): Path<String>) -> Result<Response> {
    let headers = auth.headers.clone();
    auth.run(move |conn, account, caller| {
        format!("sha256:{hex}")
            .parse::<ContentDigest>()
            .map_err(|_| MISSING)?;
        let size = visible_size(conn, account, caller, &hex)?.ok_or(MISSING)? as u64;
        let tag = format!("\"{hex}\"");
        let mut response = Response::builder()
            .header(header::CONTENT_TYPE, "application/octet-stream")
            .header(header::CONTENT_DISPOSITION, "attachment")
            .header(header::ETAG, &tag)
            .header(header::ACCEPT_RANGES, "bytes");
        if if_none_match(&headers, &tag) {
            return response
                .status(304)
                .body(Body::empty())
                .map_err(|_| INTERNAL);
        }
        let mut file = fs::File::open(account.blob(&hex)).map_err(|e| {
            if e.kind() == ErrorKind::NotFound {
                MISSING
            } else {
                e.into()
            }
        })?;
        let validated = headers
            .get(header::IF_RANGE)
            .is_none_or(|validator| validator.as_bytes() == tag.as_bytes());
        let requested = headers
            .get(header::RANGE)
            .filter(|_| validated)
            .and_then(|value| value.to_str().ok())
            .map_or(Span::Whole, |value| span(value, size));
        let length = match requested {
            Span::Whole => size,
            Span::Unsatisfiable => {
                return response
                    .status(416)
                    .header(header::CONTENT_RANGE, format!("bytes */{size}"))
                    .body(Body::empty())
                    .map_err(|_| INTERNAL);
            }
            Span::Part(start, end) => {
                file.seek(SeekFrom::Start(start))?;
                response = response
                    .status(206)
                    .header(header::CONTENT_RANGE, format!("bytes {start}-{end}/{size}"));
                end - start + 1
            }
        };
        let reader = tokio::fs::File::from_std(file).take(length);
        let stream = stream::try_unfold(reader, |mut reader| async move {
            let mut chunk = Vec::with_capacity(65536);
            let n = reader.read_buf(&mut chunk).await?;
            Ok::<_, std::io::Error>((n > 0).then_some((chunk, reader)))
        });
        response
            .header(header::CONTENT_LENGTH, length)
            .body(Body::from_stream(stream))
            .map_err(|_| INTERNAL)
    })
    .await
}

pub(super) struct Inline {
    hex: String,
    size: u64,
    part: Option<PartFile>,
}

pub(super) fn normalize(
    account: &Account,
    manifest: &mut Value,
    stage: bool,
) -> Result<Vec<Inline>> {
    use std::io::Write;
    let mut files = Vec::new();
    let Some(items) = manifest
        .get_mut("evidence")
        .and_then(|v| v.get_mut("attachments"))
        .and_then(Value::as_array_mut)
    else {
        return Ok(files);
    };
    for item in items {
        let obj = item.as_object_mut().ok_or(INVALID)?;
        let bytes = match (
            obj.remove("contentText"),
            obj.remove("contentBase64"),
            obj.get("availability"),
        ) {
            (Some(Value::String(s)), None, None) => s.into_bytes(),
            (None, Some(Value::String(s)), None) => base64::engine::general_purpose::STANDARD
                .decode(s)
                .map_err(|_| INVALID)?,
            (None, None, Some(availability)) => {
                if obj
                    .get("digest")
                    .is_some_and(|v| v != &availability["digest"])
                    || obj
                        .get("byteSize")
                        .is_some_and(|v| v != &availability["byteSize"])
                {
                    return Err(INVALID);
                }
                obj.remove("digest");
                obj.remove("byteSize");
                continue;
            }
            _ => return Err(INVALID),
        };
        let hex = hex::encode(Sha256::digest(&bytes));
        let digest = format!("sha256:{hex}");
        let size = bytes.len() as u64;
        if obj.remove("digest").is_some_and(|v| v != digest)
            || obj.remove("byteSize").is_some_and(|v| v != size)
        {
            return Err(Error::new(
                StatusCode::UNPROCESSABLE_ENTITY,
                "digest_mismatch",
            ));
        }
        item["availability"] = json!({"kind":"present","digest":digest,"byteSize":size});
        let part = if stage {
            let path = account.part("inline")?;
            let mut file = fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(&path)?;
            let part = PartFile(path);
            file.write_all(&bytes)?;
            file.sync_all()?;
            Some(part)
        } else {
            None
        };
        files.push(Inline { hex, size, part });
    }
    Ok(files)
}

pub(super) fn verify_inline(
    conn: &Connection,
    account: &Account,
    request: &DecisionRequest,
    files: Vec<Inline>,
    check: bool,
) -> Result<()> {
    let claimant = Claimant {
        account: &account.account_id,
        project: request.identity.project_id.as_str(),
        credential: request.authority.publisher_id.as_str(),
        owner_uploads: false,
    };
    for attachment in &request.evidence.attachments {
        if let Availability::Present(media) = &attachment.availability {
            let hex = &media.digest.as_str()[7..];
            if !files
                .iter()
                .any(|f| f.hex == hex && f.size == media.byte_size)
                && claimant.attachable_size(conn, hex)? != Some(media.byte_size as i64)
            {
                return Err(missing_blob());
            }
        }
    }
    if !check {
        for file in files {
            file.part
                .ok_or(INTERNAL)?
                .install(conn, account, &file.hex, file.size)?;
            conn.execute(
                "INSERT INTO staged_uploads VALUES (?,?,?,?,?,?,'uploaded',?,'publish')",
                params![
                    id("upl")?,
                    claimant.account,
                    claimant.project,
                    claimant.credential,
                    file.hex,
                    file.size as i64,
                    now() + UPLOAD_IDLE_SECONDS
                ],
            )?;
        }
    }
    Ok(())
}
