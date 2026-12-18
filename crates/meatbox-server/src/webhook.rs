use super::*;
use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use tokio::{sync::futures::Notified, task::JoinSet};
use ureq::{
    tls::{RootCerts, TlsConfig},
    unversioned::{
        resolver::{DefaultResolver, ResolvedSocketAddrs, Resolver},
        transport::{DefaultConnector, NextTimeout},
    },
    Agent,
};

const METADATA: [IpAddr; 2] = [
    IpAddr::V4(Ipv4Addr::new(169, 254, 169, 254)),
    IpAddr::V6(Ipv6Addr::new(0xfd00, 0xec2, 0, 0, 0, 0, 0, 0x254)),
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Webhooks {
    PublicOnly,
    AllowPrivate,
}

// https://www.iana.org/assignments/iana-ipv4-special-registry/
const NON_GLOBAL_V4: [(Ipv4Addr, u32); 15] = [
    (Ipv4Addr::new(0, 0, 0, 0), 8),
    (Ipv4Addr::new(10, 0, 0, 0), 8),
    (Ipv4Addr::new(100, 64, 0, 0), 10),
    (Ipv4Addr::new(127, 0, 0, 0), 8),
    (Ipv4Addr::new(169, 254, 0, 0), 16),
    (Ipv4Addr::new(172, 16, 0, 0), 12),
    (Ipv4Addr::new(192, 0, 0, 0), 24),
    (Ipv4Addr::new(192, 0, 2, 0), 24),
    (Ipv4Addr::new(192, 88, 99, 0), 24),
    (Ipv4Addr::new(192, 168, 0, 0), 16),
    (Ipv4Addr::new(198, 18, 0, 0), 15),
    (Ipv4Addr::new(198, 51, 100, 0), 24),
    (Ipv4Addr::new(203, 0, 113, 0), 24),
    (Ipv4Addr::new(224, 0, 0, 0), 4),
    (Ipv4Addr::new(240, 0, 0, 0), 4),
];

fn public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => !NON_GLOBAL_V4.iter().any(|&(network, length)| {
            let mask = u32::MAX << (32 - length);
            u32::from(ip) & mask == u32::from(network)
        }),
        IpAddr::V6(ip) => {
            let [first, second, ..] = ip.segments();
            let global_unicast = first & 0xe000 == 0x2000;
            let ietf_or_documentation = first == 0x2001 && (second < 0x0200 || second == 0x0db8);
            let six_to_four = first == 0x2002;
            let documentation = first == 0x3fff && second < 0x1000;
            global_unicast && !(ietf_or_documentation || six_to_four || documentation)
        }
    }
}

impl Webhooks {
    fn permits(self, ip: IpAddr) -> bool {
        let ip = ip.to_canonical();
        !METADATA.contains(&ip) && (self == Self::AllowPrivate || public(ip))
    }

    fn permits_host(self, host: url::Host<&str>) -> bool {
        match host {
            url::Host::Ipv4(ip) => self.permits(ip.into()),
            url::Host::Ipv6(ip) => self.permits(ip.into()),
            url::Host::Domain(name) => {
                let name = name.trim_end_matches('.').to_ascii_lowercase();
                self == Self::AllowPrivate || !(name == "localhost" || name.ends_with(".localhost"))
            }
        }
    }
}

pub(super) fn validate(target: &str, policy: Webhooks) -> Result<String> {
    let url = url::Url::parse(target).map_err(|_| INVALID)?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.host().is_some_and(|host| policy.permits_host(host))
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || url.as_str().parse::<ureq::http::Uri>().is_err()
    {
        return Err(Error::new(StatusCode::BAD_REQUEST, "invalid_webhook_url"));
    }
    Ok(url.into())
}

#[derive(Debug)]
struct WebhookResolver(Webhooks);
impl Resolver for WebhookResolver {
    fn resolve(
        &self,
        uri: &ureq::http::Uri,
        config: &ureq::config::Config,
        timeout: NextTimeout,
    ) -> std::result::Result<ResolvedSocketAddrs, ureq::Error> {
        let addresses = DefaultResolver::default().resolve(uri, config, timeout)?;
        if !addresses.iter().all(|a| self.0.permits(a.ip())) {
            return Err(ureq::Error::HostNotFound);
        }
        Ok(addresses)
    }
}

struct Job {
    event_id: String,
    event: String,
    url: String,
    version: u32,
    due: i64,
    delivery: String,
    expires_at: Option<i64>,
    owner: String,
    request: String,
    link: Option<String>,
    task: Option<String>,
    age: Option<i64>,
    installation: bool,
    bound: Option<String>,
}

fn select(
    conn: &Connection,
    account: &Account,
    current: Option<&Job>,
    in_flight: &str,
) -> Result<Option<Job>> {
    Ok(conn
        .query_row(
            "SELECT e.event_id,CASE WHEN v.request_json->>'$.presentation.threadUrl' IS NULL
            THEN event_json ELSE json_patch(event_json,json_object(
                'account',e.account_id,'requestId',e.request_id,
                'choice',payload_json->>'$.submission.answer.selectedChoiceId',
                'threadUrl',v.request_json->>'$.presentation.threadUrl'
            )) END,webhook_url,route_version,next_retry_at,
            delivery,a.expires_at,e.owner_consumer_id,e.request_id,c.verified_conversation_link,
            b.task_id,b.max_delivery_age_minutes, EXISTS(SELECT 1 FROM t3_installation_requests
            WHERE request_id=e.request_id),b.installation_id
            FROM envelopes e JOIN conversation_routes c USING(account_id,conversation_id)
            LEFT JOIN t3_return_bindings b USING(account_id,conversation_id,route_version)
            LEFT JOIN request_revisions v ON v.request_id=e.request_id
            AND v.revision=coalesce(payload_json->>'$.baseRevision',
                payload_json->>'$.submission.baseRevision')
            JOIN credentials a ON a.account_id=e.account_id
            AND a.credential_id=e.credential_id
            WHERE e.account_id=?1 AND delivery IN ('saved','transportAccepted')
            AND c.transport='webhook' AND webhook_url IS NOT NULL
            AND c.credential_id=e.credential_id AND c.owner_consumer_id=e.owner_consumer_id
            AND e.last_error IS NOT 't3_setup_required'
            AND NOT (delivery='transportAccepted' AND b.dedupe_verified IS 0)
            AND NOT EXISTS(SELECT 1 FROM t3_delivery_attempts d
                WHERE d.event_id=e.event_id AND d.hold_reason IS NOT NULL)
            AND a.revoked_at IS NULL AND (a.expires_at IS NULL OR a.expires_at>?2)
            AND (a.allow_all_projects OR EXISTS(SELECT 1 FROM
            credential_project_grants g
            WHERE g.credential_id=a.credential_id AND g.project_id=e.project_id))
            AND NOT EXISTS(SELECT 1 FROM t3_installation_requests q
            WHERE q.request_id=e.request_id AND q.t3_project_id IS NOT NULL
            AND NOT EXISTS(SELECT 1 FROM t3_installation_projects p
            WHERE p.installation_id=q.installation_id AND p.t3_project_id=q.t3_project_id
            AND p.project_id=e.project_id))
            AND (?3 IS NULL OR (e.event_id=?3 AND route_version=?4 AND webhook_url=?5))
            AND NOT EXISTS(SELECT 1 FROM json_each(?6) f
            WHERE f.value->>0=e.event_id AND f.value->>1=c.route_version)
            ORDER BY next_retry_at,e.seq LIMIT 1",
            params![
                account.account_id,
                now(),
                current.map(|job| &job.event_id),
                current.map(|job| job.version),
                current.map(|job| &job.url),
                in_flight
            ],
            |r| {
                Ok(Job {
                    event_id: r.get(0)?,
                    event: r.get(1)?,
                    url: r.get(2)?,
                    version: r.get(3)?,
                    due: r.get(4)?,
                    delivery: r.get(5)?,
                    expires_at: r.get(6)?,
                    owner: r.get(7)?,
                    request: r.get(8)?,
                    link: r.get(9)?,
                    task: r.get(10)?,
                    age: r.get(11)?,
                    installation: r.get(12)?,
                    bound: r.get(13)?,
                })
            },
        )
        .optional()?)
}

type InFlight = HashMap<tokio::task::Id, (String, u32)>;

async fn next(db: &App, in_flight: &InFlight) -> Result<Option<Job>> {
    let skip = serde_json::to_string(&in_flight.values().collect::<Vec<_>>())?;
    db.clone()
        .transaction(Access::Read, move |conn, account| {
            Ok((select(conn, account, None, &skip)?, true))
        })
        .await
}

fn inside_window(first: i64, now: i64, age: Option<i64>) -> bool {
    now + t3_client::DEADLINE + 60 * age.unwrap_or(1440) < first + 7 * 86400
}

impl Job {
    fn prepare(&mut self, conn: &Connection, account: &Account) -> Result<bool> {
        let link = self.link.as_deref().unwrap_or_default();
        let canonical = meatbox_core::ThreadUrl::is_t3(link)
            && (meatbox_harness::owner_for(link).as_str() == self.owner
                || self
                    .bound
                    .as_ref()
                    .is_some_and(|i| t3_binding::mcp_owner(i, link) == self.owner));
        let historical = self.owner.starts_with("t3-mcp-")
            || self.owner.starts_with("t3-") && link.starts_with("t3-thread:");
        if !(canonical || historical || self.installation || self.task.is_some()) {
            return Ok(true);
        }
        if !canonical
            || self.task.is_none()
            || !t3_delivery::authorized(conn, &self.event_id, self.version)?
        {
            conn.execute(
                "UPDATE delivery_events SET last_error='t3_setup_required' WHERE event_id=?",
                [&self.event_id],
            )?;
            return Ok(false);
        }
        self.event =
            t3_delivery::wake(&account.account_id, &self.request, &self.event_id, link).to_string();
        let hash = t3_binding::digest(&self.event);
        let at = now();
        conn.execute(
            "INSERT INTO t3_delivery_attempts(account_id,event_id,conversation_id,
            route_version,first_possible_send_at,wake_digest)
            SELECT account_id,event_id,conversation_id,?,?,? FROM delivery_events
            WHERE event_id=? ON CONFLICT(account_id,event_id) DO NOTHING",
            params![self.version, at, hash, self.event_id],
        )?;
        let (first, task, original): (Option<i64>, String, Option<String>) = conn.query_row(
            "SELECT d.first_possible_send_at,b.task_id,d.wake_digest FROM t3_delivery_attempts d
            JOIN t3_return_bindings b USING(account_id,conversation_id,route_version)
            WHERE d.event_id=?",
            [&self.event_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )?;
        let reason = if Some(task) != self.task || Some(hash) != original {
            "task_changed"
        } else if !first.is_some_and(|first| inside_window(first, now(), self.age)) {
            "replay_window_elapsed"
        } else {
            return Ok(true);
        };
        conn.execute(
            "UPDATE t3_delivery_attempts SET hold_reason=? WHERE event_id=?",
            params![reason, self.event_id],
        )?;
        Ok(false)
    }
}

fn attempt(
    worker: App,
    stopping: Arc<AtomicBool>,
    client: Agent,
    job: Job,
) -> Result<Option<(Job, Option<String>)>> {
    if stopping.load(Ordering::Acquire) {
        return Ok(None);
    }
    let current = worker.run(Access::Write, |conn, account| {
        let Some(mut current) = select(conn, account, Some(&job), "[]")? else {
            return Ok((None, false));
        };
        if stopping.load(Ordering::Acquire) || current.due > now() {
            return Ok((None, false));
        }
        Ok((current.prepare(conn, account)?.then_some(current), true))
    });
    drop(worker);
    let Some(job) = current? else {
        return Ok(None);
    };
    let budget = match job.expires_at.map(until) {
        Some(None) => return Ok(None),
        Some(left) => left,
        None => None,
    };
    if stopping.load(Ordering::Acquire) {
        return Ok(None);
    }
    let budget = if job.task.is_some() {
        Some(
            budget
                .unwrap_or(Duration::MAX)
                .min(Duration::from_secs(t3_client::DEADLINE as u64)),
        )
    } else {
        budget
    };
    let error = match client
        .post(&job.url)
        .header("content-type", "application/json")
        .config()
        .timeout_global(budget)
        .build()
        .send(job.event.as_bytes())
    {
        Ok(response) if response.status().is_success() => None,
        Ok(response) => Some(response.status().to_string()),
        Err(_) if job.task.is_some() => Some("webhook_failed".into()),
        Err(e) => Some(e.to_string()),
    };
    Ok(Some((job, error)))
}

async fn send(db: &App, agent: &Agent, job: Job) -> Result<()> {
    let worker = db.clone();
    let stopping = db.stopping.clone();
    let client = agent.clone();
    let (done, outcome) = tokio::sync::oneshot::channel();
    std::thread::Builder::new()
        .name("webhook".into())
        .spawn(move || {
            let _ = done.send(attempt(worker, stopping, client, job));
        })
        .map_err(|_| INTERNAL)?;
    let attempt = outcome.await.map_err(|_| INTERNAL)??;
    let Some((job, error)) = attempt else {
        return Ok(());
    };
    db.clone()
        .transaction(Access::Write, move |conn, account| {
            let accepted = error.is_none();
            let changed = conn.execute(
                "UPDATE delivery_events SET attempt_count=attempt_count+1,last_error=?1,
            delivery=CASE WHEN ?2 THEN 'transportAccepted' ELSE delivery END,
            transport_accepted_at=CASE WHEN ?2 THEN coalesce(transport_accepted_at,?3)
            ELSE transport_accepted_at END,
            next_retry_at=?3+attempt_count+1
            WHERE account_id=?4 AND event_id=?5 AND delivery IN ('saved','transportAccepted')
            AND EXISTS(SELECT 1 FROM conversation_routes c WHERE c.account_id=?4
            AND c.conversation_id=delivery_events.conversation_id AND c.route_version=?6
            AND c.owner_consumer_id=?7 AND delivery_events.owner_consumer_id=?7)",
                params![
                    error,
                    accepted,
                    now(),
                    account.account_id,
                    job.event_id,
                    job.version,
                    job.owner
                ],
            )?;
            if accepted && changed == 1 && job.delivery == "saved" {
                events::delta(conn, &job.event_id)?
            }
            Ok(((), true))
        })
        .await
}

fn agent(policy: Webhooks) -> Agent {
    let config = Agent::config_builder()
        .tls_config(
            TlsConfig::builder()
                .root_certs(RootCerts::PlatformVerifier)
                .build(),
        )
        .proxy(None)
        .http_status_as_error(false)
        .max_redirects(0)
        .build();
    Agent::with_parts(config, DefaultConnector::default(), WebhookResolver(policy))
}

async fn pause(delay: Option<Duration>, notified: Notified<'_>) {
    match delay {
        Some(delay) => {
            let _ = tokio::time::timeout(delay, notified).await;
        }
        None => notified.await,
    }
}

pub(super) async fn dispatch(db: App) {
    let agent = agent(db.account.webhooks);
    let mut sends = JoinSet::new();
    let mut in_flight = InFlight::new();
    let mut failures = 0;
    loop {
        let notified = db.changed.notified();
        let delay = match next(&db, &in_flight).await {
            Ok(Some(job)) if job.due <= now() => {
                failures = 0;
                let key = (job.event_id.clone(), job.version);
                let (db, agent) = (db.clone(), agent.clone());
                let task = sends.spawn(async move { send(&db, &agent, job).await });
                in_flight.insert(task.id(), key);
                continue;
            }
            Ok(job) => {
                failures = 0;
                job.map(|job| Duration::from_secs(u64::try_from(job.due - now()).unwrap_or(0)))
            }
            Err(e) => {
                eprintln!("Webhook delivery: {e:?}");
                failures += 1;
                Some(Duration::from_secs(failures))
            }
        };
        tokio::select! {
            Some(finished) = sends.join_next_with_id() => {
                let (id, outcome) = match finished {
                    Ok((id, outcome)) => (id, outcome),
                    Err(e) => (e.id(), Err(INTERNAL)),
                };
                in_flight.remove(&id);
                if let Err(e) = outcome {
                    eprintln!("Webhook delivery: {e:?}");
                    failures += 1;
                    tokio::time::sleep(Duration::from_secs(failures)).await;
                }
            }
            () = pause(delay, notified) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replay_deadline_includes_relay_and_request_time() {
        let first = 1_000_000;
        for (age, seconds) in [(None, 6 * 86400), (Some(60), 7 * 86400 - 3600)] {
            let end = first + seconds - t3_client::DEADLINE;
            assert!(inside_window(first, end - 1, age));
            assert!(!inside_window(first, end, age));
            assert!(!inside_window(first, first + 7 * 86400, age));
        }
    }

    #[test]
    fn destination_policy() {
        for (target, public, private) in [
            ("https://hooks.example/a", true, true),
            ("http://8.8.8.8/", true, true),
            ("http://127.0.0.1:9/", false, true),
            ("http://2130706433/", false, true),
            ("http://10.0.0.1/", false, true),
            ("http://172.16.0.1/", false, true),
            ("http://192.168.1.1/", false, true),
            ("http://100.64.0.1/", false, true),
            ("http://0.0.0.0/", false, true),
            ("http://224.0.0.1/", false, true),
            ("http://192.0.0.1/", false, true),
            ("http://192.0.0.170/", false, true),
            ("http://192.88.99.1/", false, true),
            ("http://192.0.1.1/", true, true),
            ("http://100.63.255.255/", true, true),
            ("http://100.128.0.0/", true, true),
            ("http://198.17.255.255/", true, true),
            ("http://198.20.0.0/", true, true),
            ("http://255.255.255.255/", false, true),
            ("http://[::1]/", false, true),
            ("http://[::]/", false, true),
            ("http://[fd12::1]/", false, true),
            ("http://[fe80::1]/", false, true),
            ("http://[::ffff:127.0.0.1]/", false, true),
            ("http://[fec0::1]/", false, true),
            ("http://[2001:db8::1]/", false, true),
            ("http://[2001:2::1]/", false, true),
            ("http://[2002:7f00:1::]/", false, true),
            ("http://[3fff::1]/", false, true),
            ("http://[::127.0.0.1]/", false, true),
            ("http://[::8.8.8.8]/", false, true),
            ("http://[64:ff9b::a00:1]/", false, true),
            ("http://[ff02::1]/", false, true),
            ("http://[2606:4700:4700::1111]/", true, true),
            ("http://localhost/", false, true),
            ("http://api.localhost./", false, true),
            ("http://169.254.169.254/", false, false),
            ("http://[::ffff:169.254.169.254]/", false, false),
            ("http://[fd00:ec2::254]/", false, false),
            ("file:///tmp/a", false, false),
        ] {
            assert_eq!(
                validate(target, Webhooks::PublicOnly).is_ok(),
                public,
                "{target}"
            );
            assert_eq!(
                validate(target, Webhooks::AllowPrivate).is_ok(),
                private,
                "{target}"
            );
        }
    }

    #[test]
    fn canonical_ascii_destination() {
        let stored = validate("https://münchen.example/hook", Webhooks::PublicOnly).unwrap();
        assert_eq!(stored, "https://xn--mnchen-3ya.example/hook");
        stored.parse::<ureq::http::Uri>().unwrap();
    }
}

#[cfg(test)]
#[path = "../tests/support/dispatch.rs"]
mod dispatch_races;
