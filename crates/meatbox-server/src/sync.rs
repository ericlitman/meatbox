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
        if !(1..=500).contains(&limit) {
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
            "SELECT
            json_object('requestId',request_id,'eventId',event_id,'delivery',delivery)
            FROM delivery_events WHERE account_id=? ORDER BY rowid",
            [&account.account_id],
        )?;
        let drafts = values(
            conn,
            "SELECT json_object('requestId',request_id,'baseRevision',base_revision,
            'branchId',branch_id,'draftVersion',draft_version,'draft',json(draft_json))
            FROM drafts WHERE account_id=?",
            [&account.account_id],
        )?;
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
}

fn read(conn: &Connection, account: &Account, rid: &str, base: u32) -> Result<Value> {
    let mut primary = json!({"draftVersion":0,"draft":null});
    let mut branches = vec![];
    for branch in values(
        conn,
        "SELECT json_object('branchId',branch_id,'draftVersion',draft_version,
            'draft',json(draft_json)) FROM drafts WHERE account_id=? AND
            request_id=? AND base_revision=? ORDER BY rowid",
        params![account.account_id, rid, base],
    )? {
        if branch["branchId"] == "main" {
            primary = branch
        } else {
            branches.push(branch)
        }
    }
    primary["conflictBranches"] = json!(branches);
    Ok(primary)
}

async fn drafts(auth: Auth, Path(rid): Path<String>, Query(base): Query<Base>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        inbox::load(conn, account, caller, &rid)?;
        Ok(Json(read(conn, account, &rid, base.base_revision)?).into_response())
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Edit {
    base_revision: u32,
    expected_version: u64,
    draft: Value,
}

async fn save(auth: Auth, Path(rid): Path<String>, Json(edit): Json<Edit>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        inbox::load(conn, account, caller, &rid)?;
        let base = edit.base_revision;
        let draft = edit.draft;
        if !draft.is_object()
            || draft.get("requestId").is_some_and(|v| v != &rid)
            || draft
                .get("accountId")
                .is_some_and(|v| v != &account.account_id)
            || draft.get("baseRevision").is_some_and(|v| v != base)
        {
            return Err(INVALID);
        }
        let current = read(conn, account, &rid, base)?;
        let conflict = current["draftVersion"] != edit.expected_version;
        let branch = if conflict {
            id("conflict")?
        } else {
            "main".into()
        };
        let version: i64 = conn.query_row(
            "INSERT INTO drafts VALUES (?,?,?,?,1,?)
            ON CONFLICT(account_id,request_id,base_revision,branch_id)
            DO UPDATE SET
            draft_json=excluded.draft_json,draft_version=draft_version+1 RETURNING
            draft_version",
            params![account.account_id, rid, base, branch, draft.to_string()],
            |r| r.get(0),
        )?;
        log(
            conn,
            &account.account_id,
            json!({"drafts":[{"requestId":rid,"baseRevision":base,
            "branchId":branch,"draftVersion":version,"draft":draft}]}),
        )?;
        let result = read(conn, account, &rid, base)?;
        if conflict {
            return Ok((
                StatusCode::CONFLICT,
                Json(json!({"code":"draft_conflict",
                "currentVersion":current["draftVersion"],
                "currentDraft":current["draft"],"savedConflictBranchId":branch,
                "conflictBranches":result["conflictBranches"]})),
            )
                .into_response());
        }
        Ok(Json(result).into_response())
    })
    .await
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
        if conn.execute(
            "DELETE FROM drafts WHERE account_id=? AND request_id=? AND
            base_revision=? AND branch_id=?",
            params![account.account_id, rid, base.base_revision, branch],
        )? != 0
        {
            log(
                conn,
                &account.account_id,
                json!({"drafts":[{"requestId":rid,
                "baseRevision":base.base_revision,
                "branchId":branch,"deleted":true}]}),
            )?;
        }
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}
