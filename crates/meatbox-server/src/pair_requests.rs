use super::*;
use axum::extract::{ConnectInfo, Query};
use subtle::ConstantTimeEq;
use tokio::time::{timeout_at, Instant};

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/pair/requests", post(create).get(list))
        .route("/v1/pair/requests/{id}/decision", post(decide))
        .route("/v1/pair/requests/{id}/status", post(status))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Create {
    proposed_credential_id: String,
    proposed_token_hash: String,
    poll_secret_hash: String,
    device_name: String,
    purpose: Option<String>,
    environment_id: Option<String>,
}

pub(super) fn valid_id(value: &str) -> bool {
    value
        .strip_prefix("cred_")
        .and_then(|s| B64.decode(s).ok())
        .is_some_and(|v| v.len() == 16)
}

pub(super) fn hash(value: &str) -> Result<[u8; 32]> {
    let mut bytes = [0; 32];
    hex::decode_to_slice(value, &mut bytes).map_err(|_| INVALID)?;
    Ok(bytes)
}

pub(super) fn valid_environment(env: &str) -> bool {
    !env.is_empty()
        && env
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

async fn create(
    State(db): State<App>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    Json(input): Json<Create>,
) -> Result<Response> {
    pairing::charge(&db.pair_request_creations, addr)?;
    let purpose = input.purpose.as_deref().unwrap_or("owner_device");
    match (purpose, input.environment_id.as_deref()) {
        ("owner_device", None) => (),
        ("publisher" | "workflow_publisher", Some(env)) if valid_environment(env) => {}
        _ => return Err(INVALID),
    }
    let purpose = purpose.to_string();
    if input.device_name.trim().is_empty() || !valid_id(&input.proposed_credential_id) {
        return Err(INVALID);
    }
    let token = hash(&input.proposed_token_hash)?;
    let poll = hash(&input.poll_secret_hash)?;
    let request = id("pair")?;
    db.transaction(Access::Write, move |conn, account| {
        let start = now();
        let expires = start + 300;
        conn.execute("DELETE FROM pair_requests WHERE expires_at<=?", [start])?;
        conn.execute(
            "INSERT INTO pair_requests(request_id,account_id,proposed_credential_id,
            proposed_token_hash,poll_secret_hash,device_name,status,created_at,expires_at,purpose,environment_id)
            VALUES (?,?,?,?,?,?,'pending',?,?,?,?)",
            params![
                request,
                account.account_id,
                input.proposed_credential_id,
                token,
                poll,
                input.device_name.trim(),
                start,
                expires, purpose, input.environment_id
            ],
        )?;
        Ok((
            (
                StatusCode::CREATED,
                Json(json!({"requestId":request,
            "expiresAt":timestamp(expires)?,
            "code":code(&request,account,&input.proposed_credential_id,&hex::encode(token),&purpose,input.environment_id.as_deref())})),
            )
                .into_response(),
            true,
        ))
    })
    .await
}

fn code(
    request: &str,
    account: &Account,
    credential: &str,
    hash: &str,
    purpose: &str,
    environment: Option<&str>,
) -> String {
    let pins = [
        account.account_id.as_str(),
        &account.public_key_ed25519,
        &account.public_url,
    ];
    request_code(request, pins, credential, hash, purpose, environment)
}

pub fn request_code(
    request: &str,
    [account, key, url]: [&str; 3],
    credential: &str,
    hash: &str,
    purpose: &str,
    environment: Option<&str>,
) -> String {
    let mut message = format!(
        "meatbox-pair-request-v1\n{request}\n{account}\n{key}\n{url}\n{credential}\n{hash}"
    );
    if let Some(env) = environment {
        message.push_str(&format!("\n{purpose}\n{env}"));
    }
    comparison(&message)
}

pub(super) fn comparison(message: &str) -> String {
    let bytes = Sha256::digest(message);
    let bits = bytes[..5].iter().fold(0u64, |n, b| n << 8 | *b as u64);
    (0..8)
        .rev()
        .map(|i| b"0123456789ABCDEFGHJKMNPQRSTVWXYZ"[((bits >> (i * 5)) & 31) as usize] as char)
        .collect()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Wait {
    #[serde(default)]
    wait_seconds: u64,
    publisher_environment_id: Option<String>,
}

fn deadline(seconds: u64) -> Result<Instant> {
    Instant::now()
        .checked_add(Duration::from_secs(seconds))
        .ok_or(INVALID)
}

fn publisher_state(
    conn: &Connection,
    account: &Account,
    environment: &str,
    at: i64,
) -> Result<String> {
    Ok(conn.query_row(
        r#"SELECT CASE WHEN EXISTS (
            SELECT 1 FROM pair_requests WHERE account_id=?1 AND environment_id=?2
            AND purpose='publisher' AND status IN ('pending','approved') AND expires_at>?3
        ) THEN 'pending' WHEN EXISTS (
            SELECT 1 FROM credentials c
            LEFT JOIN credential_project_grants g USING(account_id,credential_id)
            WHERE c.account_id=?1 AND c.kind='publisher' AND c.label='T3 ' || ?2
            AND c.revoked_at IS NULL AND (c.expires_at IS NULL OR c.expires_at>?3)
            AND c.workflow_environment_id IS NULL AND c.allowed_operations_json='["publish"]'
            AND (c.allow_all_projects OR g.project_id IS NOT NULL)
        ) THEN 'enrolled' ELSE 'absent' END"#,
        params![account.account_id, environment, at],
        |row| row.get(0),
    )?)
}

async fn list(auth: Auth, Query(wait): Query<Wait>) -> Result<Response> {
    let end = deadline(wait.wait_seconds)?;
    loop {
        let changed = auth.db.changed.notified();
        let environment = wait.publisher_environment_id.clone();
        let response = auth
            .clone()
            .run(move |conn, account, caller| {
                caller.require_owner()?;
                let mut stmt = conn.prepare(
                    "SELECT request_id,device_name,proposed_credential_id,
                proposed_token_hash,expires_at,purpose,environment_id FROM pair_requests WHERE account_id=?
                AND status='pending' AND expires_at>? ORDER BY rowid",
                )?;
                let at = now();
                let mut rows = stmt.query(params![account.account_id, at])?;
                let mut requests = Vec::new();
                while let Some(row) = rows.next()? {
                    requests.push(json!({
                        "requestId":row.get::<_,String>(0)?, "deviceName":row.get::<_,String>(1)?,
                        "proposedCredentialId":row.get::<_,String>(2)?,
                        "proposedTokenHash":hex::encode(row.get::<_,Vec<u8>>(3)?),
                        "expiresAt":timestamp(row.get(4)?)?, "purpose":row.get::<_,String>(5)?, "environmentId":row.get::<_,Option<String>>(6)?,
                    }));
                }
                let mut body = json!({"requests":requests});
                let waiting = if let Some(environment) = environment {
                    let state = publisher_state(conn, account, &environment, at)?;
                    let pending = state == "pending";
                    body["publisher"] = Value::String(state);
                    pending
                } else {
                    requests.is_empty()
                };
                let mut response = Json(body).into_response();
                response.extensions_mut().insert(waiting);
                Ok(response)
            })
            .await?;
        if response.extensions().get::<bool>() != Some(&true)
            || Instant::now() >= end
            || timeout_at(end, changed).await.is_err()
        {
            return Ok(response);
        }
    }
}

#[derive(Deserialize)]
struct Decision {
    approve: bool,
    code: Option<String>,
    #[serde(rename = "approvedProjectIds")]
    projects: Option<Vec<String>>,
}

async fn decide(
    auth: Auth,
    Path(id): Path<String>,
    Json(input): Json<Decision>,
) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        let expected = conn
            .query_row(
                "SELECT proposed_credential_id,proposed_token_hash,purpose,environment_id
            FROM pair_requests WHERE request_id=? AND account_id=? AND status='pending'
            AND expires_at>?",
                params![id, account.account_id, now()],
                |r| {
                    let purpose: String = r.get(2)?;
                    let environment: Option<String> = r.get(3)?;
                    let expected = code(
                        &id, account, &r.get::<_, String>(0)?,
                        &hex::encode(r.get::<_, Vec<u8>>(1)?), &purpose, environment.as_deref(),
                    );
                    Ok((expected, purpose))
                },
            )
            .optional()?
            .ok_or(MISSING)?;
        if input.approve && input.code.as_ref() != Some(&expected.0) {
            return Err(INVALID);
        }
        let projects = if input.approve && expected.1 != "owner_device" {
            let ids = input.projects.filter(|ids| !ids.is_empty()).ok_or(INVALID)?;
            let mut unique = std::collections::HashSet::new();
            for id in &ids {
                if !unique.insert(id) {
                    return Err(INVALID);
                }
                projects::exists(conn, account, id)?;
            }
            Some(serde_json::to_string(&ids)?)
        } else {
            if input.projects.is_some() {
                return Err(INVALID);
            }
            None
        };
        let status = if input.approve { "approved" } else { "denied" };
        conn.execute(
            "UPDATE pair_requests SET approved_project_ids_json=?,status=?,decided_at=?,deciding_credential_id=?
            WHERE request_id=?",
            params![projects, status, now(), caller.credential_id, id],
        )?;
        Ok(Json(json!({"status":status})).into_response())
    })
    .await
}

#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
struct Poll {
    poll_secret: String,
    proposed_token: Option<String>,
    #[serde(default)]
    wait_seconds: u64,
}

struct Request {
    credential: String,
    token_hash: Vec<u8>,
    poll_hash: Vec<u8>,
    device: String,
    status: String,
    expires: i64,
    purpose: String,
    environment: Option<String>,
    projects: Option<String>,
}

fn poll(conn: &Connection, account: &Account, id: &str, proof: &Poll) -> Result<(String, i64)> {
    let request = conn
        .query_row(
            "SELECT proposed_credential_id,proposed_token_hash,
        poll_secret_hash,device_name,status,expires_at,purpose,environment_id,approved_project_ids_json FROM pair_requests
        WHERE request_id=? AND account_id=?",
            params![id, account.account_id],
            |r| {
                Ok(Request {
                    credential: r.get(0)?,
                    token_hash: r.get(1)?,
                    poll_hash: r.get(2)?,
                    device: r.get(3)?,
                    status: r.get(4)?,
                    expires: r.get(5)?,
                    purpose: r.get(6)?,
                    environment: r.get(7)?,
                    projects: r.get(8)?,
                })
            },
        )
        .optional()?
        .ok_or(FORBIDDEN)?;
    if !bool::from(
        request
            .poll_hash
            .ct_eq(&Sha256::digest(&proof.poll_secret)[..]),
    ) {
        return Err(FORBIDDEN);
    }
    if request.expires <= now() {
        return Err(Error::new(StatusCode::GONE, "pairing_token_expired"));
    }
    if request.status == "approved" {
        if let Some(token) = &proof.proposed_token {
            let owner = request.purpose == "owner_device";
            let kind = if owner { "owner_device" } else { "publisher" };
            let prefix = format!("mbx_{kind}_{}.", request.credential);
            if !bool::from(request.token_hash.ct_eq(&Sha256::digest(token)[..]))
                || token
                    .strip_prefix(&prefix)
                    .and_then(|s| B64.decode(s).ok())
                    .is_none_or(|v| v.len() != 32)
            {
                return Err(FORBIDDEN);
            }
            let grants = if owner {
                Grants {
                    label: request.device,
                    ..Grants::owner()
                }
            } else {
                Grants {
                    label: request.device,
                    credential_kind: kind.into(),
                    allow_all_projects: false,
                    allowed_operations: vec!["publish".into()],
                    allowed_project_ids: serde_json::from_str(&request.projects.ok_or(INVALID)?)?,
                }
            };
            grants.insert(conn, account, request.credential.clone(), token)?;
            if request.purpose == "workflow_publisher" {
                conn.execute(
                    "UPDATE credentials SET workflow_environment_id=? WHERE credential_id=?",
                    params![request.environment.ok_or(INVALID)?, request.credential],
                )?;
            }
            conn.execute(
                "UPDATE pair_requests SET status='completed' WHERE request_id=?",
                [id],
            )?;
            return Ok(("completed".into(), request.expires));
        }
    }
    Ok((request.status, request.expires))
}

async fn status(
    State(db): State<App>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    Path(id): Path<String>,
    Json(proof): Json<Poll>,
) -> Result<Json<Value>> {
    let end = deadline(proof.wait_seconds)?;
    loop {
        let changed = db.changed.notified();
        let request = id.clone();
        let input = proof.clone();
        let access = if input.proposed_token.is_some() {
            Access::Write
        } else {
            Access::Read
        };
        let result = db
            .clone()
            .transaction(access, move |conn, account| {
                Ok((poll(conn, account, &request, &input)?, true))
            })
            .await;
        let (status, expires) = match result {
            Err(e) if e.0 == StatusCode::FORBIDDEN => {
                pairing::charge(&db.attempts, addr)?;
                return Err(e);
            }
            other => other?,
        };
        if status != "pending" || Instant::now() >= end {
            return Ok(Json(json!({"status":status})));
        }
        let wake = Instant::now() + until(expires).unwrap_or_default();
        let _ = timeout_at(end.min(wake), changed).await;
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn codes() {
        for (request, expected) in [("pair_example", "RFR9G7QM"), ("pair_second", "R2CMN0RX")] {
            assert_eq!(
                super::comparison(&format!("meatbox-pair-request-v1\n{request}\nacct_example\nkey\nhttps://example.invalid\ncred_example\n{}", "0".repeat(64))),
                expected
            );
        }
    }
}
