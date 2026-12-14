use super::*;
use std::{
    net::{IpAddr, Ipv4Addr},
    time::Duration,
};
use ureq::{
    tls::{RootCerts, TlsConfig},
    unversioned::{
        resolver::{DefaultResolver, ResolvedSocketAddrs, Resolver},
        transport::{DefaultConnector, NextTimeout},
    },
    Agent,
};

const METADATA: IpAddr = IpAddr::V4(Ipv4Addr::new(169, 254, 169, 254));

pub(super) fn validate(target: &str) -> Result<()> {
    let url = url::Url::parse(target).map_err(|_| INVALID)?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || url
            .host_str()
            .and_then(|s| s.trim_matches(['[', ']']).parse::<IpAddr>().ok())
            .is_some_and(|ip| ip.to_canonical() == METADATA)
    {
        return Err(Error::new(StatusCode::BAD_REQUEST, "invalid_webhook_url"));
    }
    Ok(())
}

#[derive(Debug)]
struct WebhookResolver;
impl Resolver for WebhookResolver {
    fn resolve(
        &self,
        uri: &ureq::http::Uri,
        config: &ureq::config::Config,
        timeout: NextTimeout,
    ) -> std::result::Result<ResolvedSocketAddrs, ureq::Error> {
        let addresses = DefaultResolver::default().resolve(uri, config, timeout)?;
        if addresses.iter().any(|a| a.ip().to_canonical() == METADATA) {
            return Err(ureq::Error::HostNotFound);
        }
        Ok(addresses)
    }
}

struct Job {
    event: String,
    url: String,
    version: u32,
    due: i64,
}

async fn deliver(db: &App, agent: &Agent) -> Result<Option<Duration>> {
    let Some(job) = db
        .clone()
        .transaction(false, |conn, account| {
            let job = conn
                .query_row(
                    "SELECT event_json,webhook_url,route_version,next_retry_at
            FROM envelopes e JOIN conversation_routes c
            USING(account_id,conversation_id)
            JOIN credentials a ON a.credential_id=e.credential_id
            WHERE e.account_id=? AND delivery='saved' AND webhook_url IS NOT NULL
            AND a.revoked_at IS NULL AND (a.expires_at IS NULL OR a.expires_at>?)
            AND (a.allow_all_projects OR EXISTS(SELECT 1 FROM
            credential_project_grants g
            WHERE g.credential_id=a.credential_id AND g.project_id=e.project_id))
            ORDER BY next_retry_at,e.seq LIMIT 1",
                    params![account.account_id, now()],
                    |r| {
                        Ok(Job {
                            event: r.get(0)?,
                            url: r.get(1)?,
                            version: r.get(2)?,
                            due: r.get(3)?,
                        })
                    },
                )
                .optional()?;
            Ok((job, true))
        })
        .await?
    else {
        return Ok(None);
    };
    let wait = job.due - now();
    if wait > 0 {
        return Ok(Some(Duration::from_secs(wait as u64)));
    }
    let event: Value = serde_json::from_str(&job.event)?;
    let client = agent.clone();
    let error = tokio::task::spawn_blocking(move || {
        match client
            .post(&job.url)
            .header("content-type", "application/json")
            .send(job.event.as_bytes())
        {
            Ok(response) if response.status().is_success() => None,
            Ok(response) => Some(response.status().to_string()),
            Err(e) => Some(e.to_string()),
        }
    })
    .await
    .map_err(|_| INTERNAL)?;
    db.clone()
        .transaction(true, move |conn, account| {
            let eid = event["eventId"].as_str().ok_or(INTERNAL)?;
            let success = error.is_none();
            let changed = conn.execute(
                "UPDATE delivery_events SET attempt_count=attempt_count+1,
            last_error=?1,delivery=CASE WHEN ?2 THEN 'transportAccepted' ELSE
            'saved' END,
            transport_accepted_at=CASE WHEN ?2 THEN ?3 END,
            next_retry_at=CASE WHEN ?2 THEN 0 ELSE ?3+(1 << min(attempt_count,8))
            END
            WHERE account_id=?4 AND event_id=?5 AND delivery='saved' AND EXISTS(
            SELECT 1 FROM conversation_routes c WHERE c.account_id=?4
            AND c.conversation_id=delivery_events.conversation_id AND
            c.route_version=?6)",
                params![error, success, now(), account.account_id, eid, job.version],
            )?;
            if success && changed == 1 {
                events::delta(conn, eid)?
            }
            Ok((Some(Duration::ZERO), true))
        })
        .await
}

pub(super) async fn dispatch(db: App) {
    let timeout = Some(Duration::from_secs(5));
    let config = Agent::config_builder()
        .tls_config(
            TlsConfig::builder()
                .root_certs(RootCerts::PlatformVerifier)
                .build(),
        )
        .proxy(None)
        .http_status_as_error(false)
        .max_redirects(0)
        .timeout_global(timeout)
        .timeout_connect(timeout)
        .timeout_recv_response(timeout)
        .timeout_recv_body(timeout)
        .build();
    let agent = Agent::with_parts(config, DefaultConnector::default(), WebhookResolver);
    loop {
        let notified = db.changed.notified();
        match deliver(&db, &agent).await {
            Ok(Some(Duration::ZERO)) => continue,
            Ok(Some(delay)) => {
                let _ = tokio::time::timeout(delay, notified).await;
            }
            Ok(None) => notified.await,
            Err(e) => {
                eprintln!("Webhook delivery: {e:?}");
                notified.await;
            }
        }
    }
}
