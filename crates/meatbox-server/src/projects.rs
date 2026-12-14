use super::*;
use axum::http::{
    header::{CACHE_CONTROL, ETAG, IF_NONE_MATCH, VARY},
    HeaderValue,
};
use meatbox_core::routing::{Alias, Binding, BindingKind, Directory, Project, Source};
use serde::Deserializer;

pub(super) fn exists(conn: &Connection, account: &Account, project: &str) -> Result<()> {
    conn.query_row(
        "SELECT 1 FROM projects WHERE account_id=? AND project_id=?",
        params![account.account_id, project],
        |_| Ok(()),
    )
    .optional()?
    .ok_or(MISSING)
}

fn project(r: &rusqlite::Row<'_>) -> rusqlite::Result<Project> {
    Ok(Project {
        project_id: r.get(0)?,
        slug: r.get(1)?,
        display_name: r.get(2)?,
        mark: r.get(3)?,
    })
}

pub(super) fn visible(
    conn: &Connection,
    account: &Account,
    grants: &Grants,
) -> Result<Vec<Project>> {
    let mut stmt = conn.prepare(
        "SELECT project_id,slug,display_name,mark FROM projects
         WHERE account_id=? AND (? OR project_id IN (SELECT value FROM json_each(?)))
         ORDER BY slug",
    )?;
    let rows = stmt.query_map(
        params![
            account.account_id,
            grants.allow_all_projects,
            serde_json::to_string(&grants.allowed_project_ids)?
        ],
        project,
    )?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

fn directory(conn: &Connection, account: &Account, grants: &Grants) -> Result<Directory> {
    let projects = visible(conn, account, grants)?;
    let ids = serde_json::to_string(&projects.iter().map(|p| &p.project_id).collect::<Vec<_>>())?;
    let aliases: Vec<Alias> = conn
        .prepare(
            "SELECT alias_id,project_id,alias FROM project_aliases
         WHERE project_id IN (SELECT value FROM json_each(?)) ORDER BY alias_id",
        )?
        .query_map([&ids], |r| {
            Ok(Alias {
                alias_id: r.get(0)?,
                project_id: r.get(1)?,
                alias: r.get(2)?,
            })
        })?
        .collect::<rusqlite::Result<_>>()?;
    let mut stmt = conn.prepare(
        "SELECT binding_id,project_id,kind,value,environment_id,subtree_rel_path
         FROM project_bindings
         WHERE project_id IN (SELECT value FROM json_each(?)) ORDER BY binding_id",
    )?;
    let mut rows = stmt.query([&ids])?;
    let mut bindings = Vec::new();
    while let Some(r) = rows.next()? {
        bindings.push(Binding {
            binding_id: r.get(0)?,
            project_id: r.get(1)?,
            source: Source {
                kind: serde_json::from_value(json!(r.get::<_, String>(2)?))?,
                value: r.get(3)?,
                environment_id: r.get(4)?,
                subtree_rel_path: r.get(5)?,
            },
        });
    }
    Ok(Directory {
        projects,
        aliases,
        bindings,
    })
}

pub(super) fn configuration(
    conn: &Connection,
    account: &Account,
    grants: &Grants,
) -> Result<Value> {
    let mut config = json!(directory(conn, account, grants)?);
    config["configVersion"] = json!(account.version(conn)?);
    config["accountId"] = json!(account.account_id);
    config["accountDisplayName"] = json!(account.account_display_name);
    config["publicUrl"] = json!(account.public_url);
    config["publicKeyEd25519"] = json!(account.public_key_ed25519);
    Ok(config)
}

fn matches(candidates: &[HeaderValue], etag: &str) -> bool {
    candidates
        .iter()
        .filter_map(|value| value.to_str().ok())
        .any(|list| {
            let mut quoted = false;
            list.split(|c| {
                quoted ^= c == '"';
                c == ',' && !quoted
            })
            .map(str::trim)
            .any(|tag| tag == "*" || tag.strip_prefix("W/").unwrap_or(tag) == etag)
        })
}

fn private(mut response: Response) -> Response {
    let headers = response.headers_mut();
    headers.insert(CACHE_CONTROL, HeaderValue::from_static("private, no-cache"));
    headers.insert(VARY, HeaderValue::from_static("Authorization"));
    response
}

pub(super) async fn config(auth: Auth) -> Result<Response> {
    let cached: Vec<_> = auth
        .headers
        .get_all(IF_NONE_MATCH)
        .iter()
        .cloned()
        .collect();
    auth.run(move |conn, account, credential| {
        let grants = B64.encode(Sha256::digest(serde_json::to_vec(&credential.grants)?));
        let etag = format!(
            "\"{}-{}-{}\"",
            credential.credential_id,
            grants,
            account.version(conn)?
        );
        let mut response = private(if matches(&cached, &etag) {
            StatusCode::NOT_MODIFIED.into_response()
        } else {
            Json(configuration(conn, account, &credential.grants)?).into_response()
        });
        response
            .headers_mut()
            .insert(ETAG, etag.parse().map_err(|_| INTERNAL)?);
        Ok(response)
    })
    .await
}

pub(super) async fn list(auth: Auth) -> Result<Response> {
    auth.run(|conn, account, credential| {
        Ok(private(
            Json(directory(conn, account, &credential.grants)?).into_response(),
        ))
    })
    .await
}

impl Auth {
    async fn change_project(
        self,
        project_id: Option<String>,
        action: impl FnOnce(&Connection, &Account) -> Result<Response> + Send + 'static,
    ) -> Result<Response> {
        self.run(move |conn, account, owner| {
            owner.require_owner()?;
            if let Some(id) = project_id {
                exists(conn, account, &id)?;
            }
            let response = action(conn, account)?;
            conn.execute(
                "UPDATE accounts SET config_version=config_version+1 WHERE account_id=?",
                [&account.account_id],
            )?;
            Ok(response)
        })
        .await
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Edit {
    slug: Option<String>,
    display_name: Option<String>,
    #[serde(default, deserialize_with = "present")]
    mark: Option<Option<String>>,
}

fn present<'de, D: Deserializer<'de>>(
    input: D,
) -> std::result::Result<Option<Option<String>>, D::Error> {
    Option::deserialize(input).map(Some)
}

impl Edit {
    fn validate(&self) -> Result<()> {
        if self.slug.as_ref().is_some_and(|s| {
            s.is_empty()
                || s.starts_with("prj_")
                || s.contains(char::is_whitespace)
                || s.split('/').any(str::is_empty)
        }) || self
            .display_name
            .as_ref()
            .is_some_and(|s| s.trim().is_empty())
        {
            return Err(INVALID);
        }
        Ok(())
    }
}

pub(super) async fn create(auth: Auth, Json(edit): Json<Edit>) -> Result<Response> {
    auth.change_project(None, move |conn, account| {
        edit.validate()?;
        let slug = edit.slug.ok_or(INVALID)?;
        let project = Project {
            project_id: id("prj")?,
            display_name: edit.display_name.unwrap_or_else(|| slug.clone()),
            slug,
            mark: edit.mark.flatten(),
        };
        conn.execute(
            "INSERT INTO projects(project_id,account_id,slug,display_name,mark)
                    VALUES (?,?,?,?,?)",
            params![
                project.project_id,
                account.account_id,
                project.slug,
                project.display_name,
                project.mark
            ],
        )?;
        Ok((StatusCode::CREATED, Json(project)).into_response())
    })
    .await
}

pub(super) async fn rename(
    auth: Auth,
    Path(pid): Path<String>,
    Json(edit): Json<Edit>,
) -> Result<Response> {
    auth.change_project(Some(pid.clone()), move |conn, _| {
        edit.validate()?;
        let updated = conn.query_row(
            "UPDATE projects SET slug=coalesce(?,slug), display_name=coalesce(?,display_name),
             mark=iif(?,?,mark) WHERE project_id=? RETURNING project_id,slug,display_name,mark",
            params![
                edit.slug,
                edit.display_name,
                edit.mark.is_some(),
                edit.mark.flatten(),
                pid
            ],
            project,
        )?;
        Ok(Json(updated).into_response())
    })
    .await
}

#[derive(Deserialize)]
pub(super) struct Name {
    alias: String,
}

pub(super) async fn alias(
    auth: Auth,
    Path(pid): Path<String>,
    Json(name): Json<Name>,
) -> Result<Response> {
    auth.change_project(Some(pid.clone()), move |conn, _| {
        if name.alias.trim().is_empty() {
            return Err(INVALID);
        }
        let alias = Alias {
            alias_id: id("alias")?,
            project_id: pid,
            alias: name.alias,
        };
        conn.execute(
            "INSERT INTO project_aliases VALUES (?,?,?)",
            params![alias.alias_id, alias.project_id, alias.alias],
        )?;
        Ok((StatusCode::CREATED, Json(alias)).into_response())
    })
    .await
}

pub(super) async fn bind(
    auth: Auth,
    Path(pid): Path<String>,
    Json(source): Json<Source>,
) -> Result<Response> {
    auth.change_project(Some(pid.clone()), move |conn, _| {
        if source.value.trim().is_empty()
            || source
                .environment_id
                .as_ref()
                .is_some_and(|s| s.trim().is_empty())
            || (source.kind == BindingKind::T3Project) != source.environment_id.is_some()
            || source
                .subtree_rel_path
                .as_ref()
                .is_some_and(|p| p.split('/').any(|part| matches!(part, "" | "." | "..")))
        {
            return Err(INVALID);
        }
        let binding_id = id("bind")?;
        conn.execute(
            "INSERT INTO project_bindings VALUES (?,?,?,?,?,?)",
            params![
                binding_id,
                pid,
                json!(source.kind).as_str(),
                source.value,
                source.environment_id,
                source.subtree_rel_path
            ],
        )?;
        Ok((
            StatusCode::CREATED,
            Json(Binding {
                binding_id,
                project_id: pid,
                source,
            }),
        )
            .into_response())
    })
    .await
}

pub(super) async fn delete_alias(
    auth: Auth,
    Path((pid, aid)): Path<(String, String)>,
) -> Result<Response> {
    auth.change_project(Some(pid.clone()), move |conn, _| {
        if conn.execute(
            "DELETE FROM project_aliases WHERE project_id=? AND alias_id=?",
            params![pid, aid],
        )? == 0
        {
            return Err(MISSING);
        }
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}

pub(super) async fn delete_binding(
    auth: Auth,
    Path((pid, bid)): Path<(String, String)>,
) -> Result<Response> {
    auth.change_project(Some(pid.clone()), move |conn, _| {
        if conn.execute(
            "DELETE FROM project_bindings WHERE project_id=? AND binding_id=?",
            params![pid, bid],
        )? == 0
        {
            return Err(MISSING);
        }
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}
