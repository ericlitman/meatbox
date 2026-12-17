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
#[serde(rename_all = "camelCase")]
struct Create {
    proposed_credential_id: String,
    proposed_token_hash: String,
    poll_secret_hash: String,
    device_name: String,
}

fn hash(value: &str) -> Result<[u8; 32]> {
    let mut bytes = [0; 32];
    hex::decode_to_slice(value, &mut bytes).map_err(|_| INVALID)?;
    Ok(bytes)
}

async fn create(
    State(db): State<App>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    Json(input): Json<Create>,
) -> Result<Response> {
    pairing::charge(&db.pair_request_creations, addr)?;
    let credential = &input.proposed_credential_id;
    if input.device_name.trim().is_empty()
        || credential
            .strip_prefix("cred_")
            .and_then(|s| B64.decode(s).ok())
            .is_none_or(|v| v.len() != 16)
    {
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
            proposed_token_hash,poll_secret_hash,device_name,status,created_at,expires_at)
            VALUES (?,?,?,?,?,?,'pending',?,?)",
            params![
                request,
                account.account_id,
                input.proposed_credential_id,
                token,
                poll,
                input.device_name.trim(),
                start,
                expires
            ],
        )?;
        Ok((
            (
                StatusCode::CREATED,
                Json(json!({"requestId":request,
            "expiresAt":timestamp(expires)?})),
            )
                .into_response(),
            true,
        ))
    })
    .await
}

fn code(
    request: &str,
    account: &str,
    key: &str,
    url: &str,
    credential: &str,
    hash: &str,
) -> String {
    let bytes = Sha256::digest(format!(
        "meatbox-pair-request-v1\n{request}\n{account}\n{key}\n{url}\n{credential}\n{hash}"
    ));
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
}

fn deadline(seconds: u64) -> Result<Instant> {
    Instant::now()
        .checked_add(Duration::from_secs(seconds))
        .ok_or(INVALID)
}

async fn list(auth: Auth, Query(wait): Query<Wait>) -> Result<Response> {
    let end = deadline(wait.wait_seconds)?;
    loop {
        let changed = auth.db.changed.notified();
        let response = auth
            .clone()
            .run(|conn, account, caller| {
                caller.require_owner()?;
                let mut stmt = conn.prepare(
                    "SELECT request_id,device_name,proposed_credential_id,
                proposed_token_hash,expires_at FROM pair_requests WHERE account_id=?
                AND status='pending' AND expires_at>? ORDER BY rowid",
                )?;
                let mut rows = stmt.query(params![account.account_id, now()])?;
                let mut requests = Vec::new();
                while let Some(row) = rows.next()? {
                    requests.push(json!({
                        "requestId":row.get::<_,String>(0)?, "deviceName":row.get::<_,String>(1)?,
                        "proposedCredentialId":row.get::<_,String>(2)?,
                        "proposedTokenHash":hex::encode(row.get::<_,Vec<u8>>(3)?),
                        "expiresAt":timestamp(row.get(4)?)?,
                    }));
                }
                let mut response = Json(json!({"requests":requests})).into_response();
                response.extensions_mut().insert(requests.is_empty());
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
                "SELECT proposed_credential_id,proposed_token_hash
            FROM pair_requests WHERE request_id=? AND account_id=? AND status='pending'
            AND expires_at>?",
                params![id, account.account_id, now()],
                |r| {
                    Ok(code(
                        &id,
                        &account.account_id,
                        &account.public_key_ed25519,
                        &account.public_url,
                        &r.get::<_, String>(0)?,
                        &hex::encode(r.get::<_, Vec<u8>>(1)?),
                    ))
                },
            )
            .optional()?
            .ok_or(MISSING)?;
        if input.approve && input.code.as_ref() != Some(&expected) {
            return Err(INVALID);
        }
        let status = if input.approve { "approved" } else { "denied" };
        conn.execute(
            "UPDATE pair_requests SET status=?,decided_at=?,deciding_credential_id=?
            WHERE request_id=?",
            params![status, now(), caller.credential_id, id],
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
}

fn poll(conn: &Connection, account: &Account, id: &str, proof: &Poll) -> Result<(String, i64)> {
    let request = conn
        .query_row(
            "SELECT proposed_credential_id,proposed_token_hash,
        poll_secret_hash,device_name,status,expires_at FROM pair_requests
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
            let prefix = format!("mbx_owner_device_{}.", request.credential);
            if !bool::from(request.token_hash.ct_eq(&Sha256::digest(token)[..]))
                || token
                    .strip_prefix(&prefix)
                    .and_then(|s| B64.decode(s).ok())
                    .is_none_or(|v| v.len() != 32)
            {
                return Err(FORBIDDEN);
            }
            Grants {
                label: request.device,
                ..Grants::owner()
            }
            .insert(conn, account, request.credential, token)?;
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
                super::code(
                    request,
                    "acct_example",
                    "key",
                    "https://example.invalid",
                    "cred_example",
                    &"0".repeat(64)
                ),
                expected
            );
        }
    }
}
