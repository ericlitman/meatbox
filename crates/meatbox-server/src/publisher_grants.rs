use super::*;
use axum::extract::ConnectInfo;
use subtle::ConstantTimeEq;

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/pair/grants", post(mint))
        .route("/v1/pair/grants/exchange", post(exchange))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Mint {
    environment_id: String,
    allow_all_projects: bool,
    approved_project_ids: Vec<String>,
}

fn publisher(environment: &str, all: bool, projects: Vec<String>) -> Grants {
    Grants {
        credential_kind: "publisher".into(),
        label: format!("T3 {environment}"),
        allowed_operations: vec!["publish".into()],
        allow_all_projects: all,
        allowed_project_ids: projects,
    }
}

async fn mint(auth: Auth, Json(input): Json<Mint>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        if !pair_requests::valid_environment(&input.environment_id)
            || !input.allow_all_projects && input.approved_project_ids.is_empty()
        {
            return Err(INVALID);
        }
        let grants = publisher(
            &input.environment_id,
            input.allow_all_projects,
            input.approved_project_ids,
        );
        grants.validate(conn, account)?;
        let grant = id("grant")?;
        let secret = B64.encode(random::<32>()?);
        let hash: [u8; 32] = Sha256::digest(&secret).into();
        let start = now();
        let expires = start + 300;
        conn.execute(
            "INSERT INTO publisher_grants(grant_id,account_id,environment_id,secret_hash,
             allow_all_projects,project_ids_json,created_at,expires_at,issuing_credential_id)
             VALUES (?,?,?,?,?,?,?,?,?)",
            params![
                grant,
                account.account_id,
                input.environment_id,
                hash,
                grants.allow_all_projects,
                serde_json::to_string(&grants.allowed_project_ids)?,
                start,
                expires,
                caller.credential_id
            ],
        )?;
        Ok((
            StatusCode::CREATED,
            Json(json!({
                "grant":format!("{grant}.{secret}"),"expiresAt":timestamp(expires)?
            })),
        )
            .into_response())
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Exchange {
    grant: String,
    environment_id: String,
    proposed_credential_id: String,
    proposed_token_hash: String,
}

async fn exchange(
    State(db): State<App>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    Json(input): Json<Exchange>,
) -> Result<Json<Value>> {
    let result = db
        .clone()
        .transaction(Access::Write, move |conn, account| {
            let (grant, secret) = input.grant.split_once('.').ok_or(FORBIDDEN)?;
            let (hash, environment, expires, used, all, projects) = conn
                .query_row(
                    "SELECT secret_hash,environment_id,expires_at,used_at IS NOT NULL,
                     allow_all_projects,project_ids_json FROM publisher_grants
                     WHERE grant_id=? AND account_id=?",
                    params![grant, account.account_id],
                    |row| {
                        Ok((
                            row.get::<_, [u8; 32]>(0)?,
                            row.get::<_, String>(1)?,
                            row.get::<_, i64>(2)?,
                            row.get::<_, bool>(3)?,
                            row.get(4)?,
                            row.get::<_, String>(5)?,
                        ))
                    },
                )
                .optional()?
                .ok_or(FORBIDDEN)?;
            if !bool::from(hash.ct_eq(&Sha256::digest(secret)[..]))
                || environment != input.environment_id
                || used
            {
                return Err(FORBIDDEN);
            }
            let at = now();
            if expires <= at {
                return Err(Error::new(StatusCode::GONE, "pairing_token_expired"));
            }
            if !pair_requests::valid_id(&input.proposed_credential_id) {
                return Err(INVALID);
            }
            conn.execute(
                "UPDATE publisher_grants SET used_at=? WHERE grant_id=?",
                params![at, grant],
            )?;
            publisher(&environment, all, serde_json::from_str(&projects)?).insert_hash(
                conn,
                account,
                input.proposed_credential_id,
                pair_requests::hash(&input.proposed_token_hash)?,
            )?;
            Ok((Json(json!({"status":"completed"})), true))
        })
        .await;
    if matches!(&result, Err(e) if e.0 == StatusCode::FORBIDDEN) {
        pairing::charge(&db.attempts, addr)?;
    }
    result
}
