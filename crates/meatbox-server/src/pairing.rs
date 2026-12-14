use super::*;
use axum::{
    extract::{ConnectInfo, Request},
    middleware::{self, Next},
};
use std::time::{Duration, Instant};

pub(super) fn routes(db: App) -> Router<App> {
    Router::new()
        .route("/v1/pair/inspect", post(inspect))
        .route("/v1/pair/exchange", post(exchange))
        .route_layer(middleware::from_fn_with_state(db, limit))
}

async fn limit(
    State(db): State<App>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    request: Request,
    next: Next,
) -> Result<Response> {
    let charged = Instant::now();
    {
        let mut attempts = db.attempts.lock().map_err(|_| INTERNAL)?;
        attempts.retain(|_, times| {
            times.retain(|t| charged.duration_since(*t) < Duration::from_secs(60));
            !times.is_empty()
        });
        let times = attempts.entry(addr.ip()).or_default();
        if times.len() >= 10 {
            return Err(Error(StatusCode::TOO_MANY_REQUESTS, "rate_limited"));
        }
        times.push(charged);
    }
    let response = next.run(request).await;
    if response.status().is_success() {
        if let Some(times) = db
            .attempts
            .lock()
            .ok()
            .as_mut()
            .and_then(|attempts| attempts.get_mut(&addr.ip()))
        {
            times.retain(|t| *t != charged);
        }
    }
    Ok(response)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Offer {
    #[serde(flatten)]
    grants: Grants,
    ttl_seconds: u64,
    #[serde(default)]
    include_short_code: bool,
}

pub(super) async fn offer(auth: Auth, Json(input): Json<Offer>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        input.grants.validate(conn, account)?;
        let token = B64.encode(random::<32>()?);
        let short = if input.include_short_code {
            let alphabet = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
            Some(
                random::<8>()?
                    .into_iter()
                    .map(|b| alphabet[(b & 31) as usize] as char)
                    .collect::<String>(),
            )
        } else {
            None
        };
        let offer_id = id("offer")?;
        let expires = expires_at(now(), input.ttl_seconds)?;
        let short_hash = short.as_ref().map(|s| Sha256::digest(s).to_vec());
        conn.execute(
            "INSERT INTO pairing_offers(offer_id,account_id,token_hash,short_code_hash,
                      grants_json,expires_at) VALUES (?,?,?,?,?,?)",
            params![
                offer_id,
                account.account_id,
                &Sha256::digest(&token)[..],
                short_hash,
                serde_json::to_string(&input.grants)?,
                expires
            ],
        )?;
        let query = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("url", &account.public_url)
            .append_pair("token", &token)
            .finish();
        let mut result = json!({
            "offerId":offer_id,"pairingUri":format!("meatbox://pair?{query}"),
            "token":token,"publicKeyEd25519":account.public_key_ed25519,
            "expiresAt":timestamp(expires)?,
        });
        if let Some(short) = short {
            result["shortCode"] = json!(short);
        }
        Ok((StatusCode::CREATED, Json(result)).into_response())
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Proof {
    token: Option<String>,
    short_code: Option<String>,
    device_name: Option<String>,
}

struct Pending {
    id: String,
    grants: Grants,
    expires: i64,
    by_short_code: bool,
}

impl Proof {
    fn pending(self, conn: &Connection, account: &Account) -> Result<Pending> {
        let (token, code) = match (self.token, self.short_code) {
            (Some(token), None) => (Some(Sha256::digest(token).to_vec()), None),
            (None, Some(code)) => (
                None,
                Some(Sha256::digest(code.to_ascii_uppercase()).to_vec()),
            ),
            _ => return Err(INVALID),
        };
        let mut stmt = conn.prepare(
            "SELECT offer_id,grants_json,expires_at,used_at,attempts>=max_attempts
             FROM pairing_offers WHERE account_id=? AND (token_hash=? OR short_code_hash=?)",
        )?;
        let mut rows = stmt.query(params![account.account_id, token, code])?;
        let row = rows
            .next()?
            .ok_or(Error(StatusCode::NOT_FOUND, "pairing_token_invalid"))?;
        if row.get::<_, Option<i64>>(3)?.is_some() {
            return Err(Error(StatusCode::CONFLICT, "pairing_token_used"));
        }
        let expires = row.get(2)?;
        if expires <= now() {
            return Err(Error(StatusCode::GONE, "pairing_token_expired"));
        }
        if code.is_some() && row.get::<_, bool>(4)? {
            return Err(Error(
                StatusCode::TOO_MANY_REQUESTS,
                "pairing_attempts_exhausted",
            ));
        }
        Ok(Pending {
            id: row.get(0)?,
            grants: serde_json::from_str(&row.get::<_, String>(1)?)?,
            expires,
            by_short_code: code.is_some(),
        })
    }
}

async fn inspect(State(db): State<App>, Json(proof): Json<Proof>) -> Result<Response> {
    db.transaction(true, move |conn, account| {
        let offer = proof.pending(conn, account)?;
        if offer.by_short_code {
            conn.execute(
                "UPDATE pairing_offers SET attempts=attempts+1 WHERE offer_id=?",
                [&offer.id],
            )?;
        }
        let mut data = json!(account);
        data["offerId"] = json!(offer.id);
        data["credentialKind"] = json!(offer.grants.credential_kind);
        data["label"] = json!(offer.grants.label);
        data["allowedProjects"] = json!(projects::visible(conn, account, &offer.grants)?);
        data["allowedOperations"] = json!(offer.grants.allowed_operations);
        data["expiresAt"] = json!(timestamp(offer.expires)?);
        Ok((Json(data).into_response(), true))
    })
    .await
}

async fn exchange(State(db): State<App>, Json(proof): Json<Proof>) -> Result<Response> {
    db.transaction(true, move |conn, account| {
        let device = proof
            .device_name
            .as_deref()
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .ok_or(INVALID)?
            .to_owned();
        let mut offer = proof.pending(conn, account)?;
        offer.grants.label = format!("{} ({device})", offer.grants.label);
        conn.execute(
            "UPDATE pairing_offers SET used_at=? WHERE offer_id=?",
            params![now(), offer.id],
        )?;
        let (credential, token) = offer.grants.issue(conn, account)?;
        let mut data = json!(account);
        data["credentialId"] = json!(credential.credential_id);
        data["credentialKind"] = json!(credential.grants.credential_kind);
        data["token"] = json!(token);
        data["configVersion"] = json!(account.version(conn)?);
        data["config"] = projects::configuration(conn, account, &credential.grants)?;
        Ok((Json(data).into_response(), true))
    })
    .await
}
