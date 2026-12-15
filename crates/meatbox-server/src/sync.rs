use super::*;
use axum::extract::Query;

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/sync", get(changes))
        .route("/v1/sync/snapshot", get(snapshot))
        .route(
            "/v1/requests/{id}/drafts",
            get(drafts).put(save).delete(delete_draft),
        )
}

pub(super) fn values(
    conn: &Connection,
    sql: &str,
    args: impl rusqlite::Params,
) -> Result<Vec<Value>> {
    let mut stmt = conn.prepare(sql)?;
    let mut rows = stmt.query(args)?;
    let mut values = vec![];
    while let Some(row) = rows.next()? {
        values.push(serde_json::from_str(&row.get::<_, String>(0)?)?);
    }
    Ok(values)
}

pub(super) fn log(conn: &Connection, account: &str, change: Value) -> Result<()> {
    conn.execute(
        "INSERT INTO cursor_log(account_id,change_json) VALUES (?,?)",
        params![account, change.to_string()],
    )?;
    Ok(())
}

fn bounds(conn: &Connection, account: &Account) -> Result<(u64, u64)> {
    Ok(conn.query_row(
        "SELECT compacted_before_seq,
            max(compacted_before_seq,coalesce((SELECT max(seq) FROM cursor_log WHERE
            account_id=?1),0))
            FROM accounts WHERE account_id=?1",
        [&account.account_id],
        |r| Ok((r.get::<_, i64>(0)? as u64, r.get::<_, i64>(1)? as u64)),
    )?)
}

#[derive(Deserialize)]
struct Page {
    cursor: u64,
    limit: Option<u32>,
}

async fn changes(auth: Auth, Query(page): Query<Page>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        let limit = page.limit.unwrap_or(500);
        if limit == 0 {
            return Err(INVALID);
        }
        let (min, latest) = bounds(conn, account)?;
        if !(min..=latest).contains(&page.cursor) {
            return Err(Error(
                StatusCode::GONE,
                "cursor_expired",
                json!({"minCursor":min,"latestCursor":latest}),
            ));
        }
        let changes = values(
            conn,
            "SELECT json_set(change_json,'$.seq',seq) FROM cursor_log
            WHERE account_id=? AND seq>? ORDER BY seq LIMIT ?",
            params![account.account_id, page.cursor as i64, limit],
        )?;
        let cursor = changes
            .last()
            .and_then(|v| v["seq"].as_u64())
            .unwrap_or(page.cursor);
        Ok(Json(json!({"cursor":cursor,"hasMore":cursor<latest,
            "configVersion":account.version(conn)?,"changes":changes}))
        .into_response())
    })
    .await
}

async fn snapshot(auth: Auth) -> Result<Response> {
    auth.run(|conn, account, caller| {
        caller.require_owner()?;
        let requests = values(
            conn,
            "SELECT request_json FROM active_requests WHERE account_id=?",
            [&account.account_id],
        )?;
        let delivery = values(
            conn,
            "SELECT json_object('eventId',event_id,'delivery',delivery)
            FROM delivery_events WHERE account_id=? ORDER BY rowid",
            [&account.account_id],
        )?;
        let mut drafts = vec![];
        for key in values(
            conn,
            "SELECT json_array(request_id,base_revision) FROM drafts WHERE account_id=?
            AND branch_id='main' AND draft_json IS NOT NULL ORDER BY rowid",
            [&account.account_id],
        )? {
            let rid = key[0].as_str().ok_or(INTERNAL)?;
            let base = key[1]
                .as_u64()
                .and_then(|v| v.try_into().ok())
                .ok_or(INTERNAL)?;
            drafts.extend(remote(conn, account, rid, base)?);
        }
        Ok(Json(
            json!({"cursor":bounds(conn,account)?.1,"configVersion":account.version(conn)?,
            "projects":projects::visible(conn,account,&caller.grants)?,"requests":requests,
            "deliveryStates":delivery,"drafts":drafts}),
        )
        .into_response())
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Base {
    base_revision: u32,
    branch_id: Option<String>,
    expected_version: Option<u64>,
}

struct Primary {
    version: i64,
    edited: i64,
    draft: Option<Value>,
}

impl Primary {
    fn stale(&self, expected: u64) -> bool {
        i64::try_from(expected).map_or(true, |e| e < self.edited || e > self.version)
    }
}

fn primary(conn: &Connection, account: &Account, rid: &str, base: u32) -> Result<Primary> {
    let row = conn
        .query_row(
            "SELECT draft_version,edited_version,draft_json FROM drafts WHERE account_id=? AND
            request_id=? AND base_revision=? AND branch_id='main'",
            params![account.account_id, rid, base],
            |r| Ok((r.get(0)?, r.get(1)?, r.get::<_, Option<String>>(2)?)),
        )
        .optional()?;
    let Some((version, edited, raw)) = row else {
        return Ok(Primary {
            version: 0,
            edited: 0,
            draft: None,
        });
    };
    Ok(Primary {
        version,
        edited,
        draft: raw.map(|raw| serde_json::from_str(&raw)).transpose()?,
    })
}

fn remote(conn: &Connection, account: &Account, rid: &str, base: u32) -> Result<Option<Value>> {
    let Primary {
        version,
        draft: Some(draft),
        ..
    } = primary(conn, account, rid, base)?
    else {
        return Ok(None);
    };
    let branches = values(
        conn,
        "SELECT json_object('branchId',branch_id,'draft',json(draft_json)) FROM drafts
        WHERE account_id=? AND request_id=? AND base_revision=? AND branch_id<>'main'
        ORDER BY rowid",
        params![account.account_id, rid, base],
    )?;
    Ok(Some(
        json!({"draftVersion":version,"draft":draft,"conflictBranches":branches}),
    ))
}

fn log_draft(conn: &Connection, account: &Account, rid: &str, base: u32) -> Result<Value> {
    let draft = remote(conn, account, rid, base)?.ok_or(INTERNAL)?;
    log(conn, &account.account_id, json!({"draft":draft}))?;
    Ok(draft)
}

async fn drafts(auth: Auth, Path(rid): Path<String>, Query(base): Query<Base>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        inbox::load(conn, account, caller, &rid)?;
        let draft = remote(conn, account, &rid, base.base_revision)?.ok_or(MISSING)?;
        Ok(Json(draft).into_response())
    })
    .await
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Edit {
    base_revision: u32,
    expected_version: u64,
    draft: meatbox_core::DraftDocument,
}

async fn save(auth: Auth, Path(rid): Path<String>, Json(input): Json<Value>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        inbox::load(conn, account, caller, &rid)?;
        let mut edit: Edit = meatbox_core::decode_write(&input).map_err(Error::validation)?;
        let base = edit.base_revision;
        if edit.draft.request_id.as_str() != rid
            || edit.draft.account_id.as_str() != account.account_id
            || edit.draft.base_revision != base
        {
            return Err(INVALID);
        }
        let current = primary(conn, account, &rid, base)?;
        let stale = current.stale(edit.expected_version);
        if !stale && input["draft"].get("replyText").is_none() {
            edit.draft.reply_text = current
                .draft
                .as_ref()
                .and_then(|draft| draft["replyText"].as_str())
                .map(str::to_owned);
        }
        let stored = serde_json::to_string(&edit.draft)?;
        if let Some(existing) = current.draft.filter(|_| stale) {
            if existing == json!(edit.draft) {
                let saved = remote(conn, account, &rid, base)?.ok_or(INTERNAL)?;
                return Ok(Json(saved).into_response());
            }
            let edited = Sha256::digest(serde_json::to_vec(&edit)?);
            let branch = format!("conflict_{}", &hex::encode(edited)[..32]);
            let draft = if conn.execute(
                "INSERT INTO drafts(account_id,request_id,base_revision,branch_id,
                draft_version,draft_json) VALUES (?,?,?,?,1,?)
                ON CONFLICT(account_id,request_id,base_revision,branch_id) DO NOTHING",
                params![account.account_id, rid, base, branch, stored],
            )? == 1
            {
                log_draft(conn, account, &rid, base)?
            } else {
                remote(conn, account, &rid, base)?.ok_or(INTERNAL)?
            };
            return Ok((
                StatusCode::CONFLICT,
                Json(
                    json!({"code":"draft_conflict","currentVersion":current.version,
                "currentDraft":existing,"savedConflictBranchId":branch,
                "conflictBranches":draft["conflictBranches"]}),
                ),
            )
                .into_response());
        }
        conn.execute(
            "INSERT INTO drafts(account_id,request_id,base_revision,branch_id,
            draft_version,edited_version,draft_json) VALUES (?1,?2,?3,'main',?4,?4,?5)
            ON CONFLICT(account_id,request_id,base_revision,branch_id) DO UPDATE SET
            draft_json=excluded.draft_json,draft_version=excluded.draft_version,
            edited_version=excluded.edited_version",
            params![account.account_id, rid, base, current.version + 1, stored],
        )?;
        Ok(Json(log_draft(conn, account, &rid, base)?).into_response())
    })
    .await
}

fn cleared(account: &Account, rid: &str, revision: u32) -> Result<meatbox_core::DraftDocument> {
    Ok(meatbox_core::DraftDocument {
        account_id: account.account_id.parse().map_err(|_| INTERNAL)?,
        request_id: rid.parse().map_err(|_| INVALID)?,
        base_revision: revision,
        selected_choice_id: None,
        items: vec![],
        general_note: None,
        reply_text: None,
        scope_extensions: vec![],
        ask_back_draft: None,
        updated_at: inbox::clock()?,
    })
}

fn without_time(draft: &Value) -> Value {
    let mut draft = draft.clone();
    if let Some(fields) = draft.as_object_mut() {
        fields.remove("updatedAt");
    }
    draft
}

async fn delete_draft(
    auth: Auth,
    Path(rid): Path<String>,
    Query(base): Query<Base>,
) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        inbox::load(conn, account, caller, &rid)?;
        let branch = base.branch_id.ok_or(INVALID)?;
        let revision = base.base_revision;
        let current = primary(conn, account, &rid, revision)?;
        let changed = if branch != "main" {
            let removed = conn.execute(
                "DELETE FROM drafts WHERE account_id=? AND request_id=? AND
                base_revision=? AND branch_id=?",
                params![account.account_id, rid, revision, branch],
            )? != 0;
            if removed
                && conn.execute(
                    "UPDATE drafts SET draft_version=draft_version+1 WHERE account_id=? AND
                    request_id=? AND base_revision=? AND branch_id='main'",
                    params![account.account_id, rid, revision],
                )? != 1
            {
                return Err(INTERNAL);
            }
            removed
        } else if current.stale(base.expected_version.ok_or(INVALID)?) {
            let empty = without_time(&json!(cleared(account, &rid, revision)?));
            if let Some(draft) = current.draft.filter(|draft| without_time(draft) != empty) {
                let branches = remote(conn, account, &rid, revision)?.ok_or(INTERNAL)?
                    ["conflictBranches"]
                    .clone();
                return Err(Error(
                    StatusCode::CONFLICT,
                    "draft_conflict",
                    json!({"currentVersion":current.version,"currentDraft":draft,
                        "conflictBranches":branches}),
                ));
            }
            false
        } else if current.draft.is_some() {
            conn.execute(
                "UPDATE drafts SET draft_json=?1,draft_version=?2,edited_version=?2
                WHERE account_id=?3 AND request_id=?4 AND base_revision=?5 AND branch_id='main'",
                params![
                    serde_json::to_string(&cleared(account, &rid, revision)?)?,
                    current.version + 1,
                    account.account_id,
                    rid,
                    revision
                ],
            )? != 0
        } else {
            false
        };
        if changed {
            if let Some(draft) = remote(conn, account, &rid, revision)? {
                log(conn, &account.account_id, json!({"draft":draft}))?;
            }
        }
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}
