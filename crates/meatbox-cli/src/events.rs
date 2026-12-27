use super::*;
use meatbox_core::{EventEnvelope, EventPayload};
use meatbox_harness::{
    AccountEvent, AckEligibility, HarnessAdapter, RouteRecord, StandaloneHarnessAdapter,
    T3WorkflowHarnessAdapter, WakeEnvelope,
};
use std::{
    process::Command as Process,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

#[derive(Subcommand)]
pub enum Command {
    #[command(
        about = "Wait for a pending event",
        after_help = "meatbox wait req_id --timeout 60 --ack"
    )]
    Wait {
        #[arg(help = "Request ID")]
        request_id: RequestId,
        #[arg(long, help = "Stop after this many seconds")]
        timeout: Option<u64>,
        #[arg(long, help = "Acknowledge the event before returning")]
        ack: bool,
    },
    #[command(
        about = "Pull leased events and acknowledge successful delivery",
        after_help = concat!(
            "meatbox listen --once --exec ./hook -- --verbose\n",
            "The hook reads a JSON wake from stdin. Without a hook, wakes stream as JSON lines. ",
            "With --jsonl, every line is a wake.",
        )
    )]
    Listen(Listen),
    #[command(
        about = "List this T3 thread's updates that wait for acknowledgement, oldest first",
        after_help = "meatbox updates"
    )]
    Updates,
    #[command(about = "Acknowledge an event", after_help = "meatbox ack evt_id")]
    Ack {
        #[arg(help = "Event ID")]
        event_id: EventId,
    },
}

#[derive(Args)]
pub struct Listen {
    #[arg(long,conflicts_with_all=["exec","jsonl"])]
    t3_workflow: bool,
    #[arg(long, requires = "t3_workflow")]
    t3_mcp_grant: Option<PathBuf>,
    #[arg(long, help = "Use this conversation ID")]
    conversation: Option<ConversationId>,
    #[arg(long, help = "Use this consumer ID")]
    owner: Option<ConsumerId>,
    #[arg(short, long, help = "Select a project by slug, alias or ID")]
    project: Option<String>,
    #[arg(long,default_value_t=30,value_parser=clap::value_parser!(u64).range(1..))]
    #[arg(help = "Lease each event for this many seconds")]
    lease_seconds: u64,
    #[arg(long,num_args=1.., help = "Run a hook with the wake JSON on stdin")]
    exec: Vec<String>,
    #[arg(last = true, requires = "exec")]
    #[arg(help = "Pass remaining arguments to the hook")]
    args: Vec<String>,
    #[arg(long, help = "Poll once and exit")]
    once: bool,
    #[arg(long, conflicts_with = "exec")]
    #[arg(help = "Print only wakes, one per line, instead of running a hook")]
    jsonl: bool,
}

fn actor(
    client: &Client,
    store: &AccountStore,
    event: &EventEnvelope,
) -> Result<(RouteRecord, Box<dyn HarnessAdapter>)> {
    let record = store
        .route(&event.conversation_id)?
        .ok_or_else(|| Failure(5, json!({"code":"unknown_conversation"})))?;
    let adapter: Box<dyn HarnessAdapter> = if record.harness_kind == "t3" {
        Box::new(client.t3.clone())
    } else if let Some(workflow) = &record.t3_workflow {
        Box::new(T3WorkflowHarnessAdapter::new(workflow.clone()))
    } else {
        Box::new(StandaloneHarnessAdapter::new(
            Some(record.route.owner_consumer_id.clone()),
            Some(record.route.transport),
            record.webhook_url.clone(),
        ))
    };
    adapter.validate_consumer_ownership(&record, event)?;
    Ok((record, adapter))
}

fn verify_actor(client: &Client, store: &AccountStore, event: &EventEnvelope) -> Result<()> {
    if client.t3.detect() && store.route(&event.conversation_id)?.is_none() {
        let request = requests::get(client, request_of(event)?)?;
        let route = &request["request"]["returnRoute"];
        if request["request"]["identity"]["conversationId"] == json!(event.conversation_id)
            && route["ownerConsumerId"] == json!(event.owner_consumer_id)
            && client.t3.resolve_identity()? == event.owner_consumer_id
            && route["verifiedConversationLink"] == json!(client.t3.verify_deep_link())
        {
            return Ok(());
        }
        return Err(invalid("T3 conversation mismatch"));
    }
    actor(client, store, event).map(drop)
}

pub fn change(client: &Client, event: &EventEnvelope, action: &str, body: Value) -> Result<Value> {
    client.post(
        &format!("/v1/events/{}/{action}", segment(event.event_id.as_str())),
        body,
    )
}

pub fn acknowledgement(event: &EventEnvelope) -> Value {
    json!({"eventId":event.event_id,"conversationId":event.conversation_id,
        "ownerConsumerId":event.owner_consumer_id})
}

fn retired(client: &Client, event: &EventEnvelope) -> Result<bool> {
    let current = client.get(&format!("/v1/events/{}", segment(event.event_id.as_str())))?;
    Ok(current["delivery"] == "retired")
}

pub fn request_of(event: &EventEnvelope) -> Result<&RequestId> {
    Ok(match &event.payload {
        EventPayload::Answer(v) => &v.submission.request_id,
        EventPayload::ClarificationQuestion(v) => &v.request_id,
        EventPayload::RevisionUpdate(v) => &v.request_id,
        EventPayload::Cancellation(v) => &v.request_id,
        EventPayload::ClarificationReply(_) => return Err("reply lacks request ID".into()),
    })
}

pub fn wait_for(client: &Client, id: &RequestId, timeout: Option<u64>, ack: bool) -> Result<Value> {
    let deadline = timeout
        .map(|seconds| {
            Instant::now()
                .checked_add(Duration::from_secs(seconds))
                .ok_or_else(|| invalid("timeout out of range"))
        })
        .transpose()?;
    client.set_deadline(deadline);
    let result = poll(client, id, deadline, ack);
    client.set_deadline(None);
    match result {
        Err(_) if deadline.is_some_and(|end| Instant::now() >= end) => {
            Err(Failure(4, json!({"code":"timeout","requestId":id})).into())
        }
        result => result,
    }
}

fn poll(client: &Client, id: &RequestId, deadline: Option<Instant>, ack: bool) -> Result<Value> {
    let store = client.store()?;
    let current = requests::get(client, id)?;
    let identity = &current["request"]["identity"];
    if identity["workspaceId"] != json!(client.account()?) || identity["requestId"] != json!(id) {
        return Err("request identity mismatch".into());
    }
    loop {
        let seconds = deadline.map_or(25, |end| {
            end.saturating_duration_since(Instant::now())
                .as_secs()
                .min(25)
        });
        let result = client.get(&format!(
            "/v1/events?requestId={}&state=pending&waitSeconds={seconds}",
            segment(id.as_str())
        ))?;
        if let Some(raw) = result["events"].get(0) {
            let event: EventEnvelope = serde_json::from_value(raw.clone())?;
            if identity["conversationId"] != json!(event.conversation_id) {
                return Err("conversation mismatch".into());
            }
            verify_actor(client, &store, &event)?;
            WakeEnvelope::new(&client.account()?, id, &event, None)?;
            return if ack {
                change(client, &event, "ack", acknowledgement(&event))
            } else {
                Ok(raw.clone())
            };
        }
        if deadline.is_some_and(|end| Instant::now() >= end) {
            return Err("deadline exceeded".into());
        }
    }
}

fn updates(client: &Client) -> Result<Value> {
    let link = client
        .t3
        .verify_deep_link()
        .ok_or_else(|| invalid("run meatbox updates in a T3 thread"))?;
    let owner = client.t3.resolve_identity()?;
    let pending = client.get(&format!(
        "/v1/events?state=pending&ownerConsumerId={}&limit={}",
        segment(owner.as_str()),
        u32::MAX
    ))?;
    let mut updates = vec![];
    for raw in pending["events"].as_array().ok_or("missing events")? {
        let event: EventEnvelope = serde_json::from_value(raw.clone())?;
        let mut update = client.get(&format!("/v1/events/{}", segment(event.event_id.as_str())))?;
        update["requestId"] = json!(request_of(&event)?);
        updates.push(update);
    }
    Ok(json!({"account":client.account()?,"threadLink":link,"updates":updates}))
}

impl Listen {
    fn deliver(
        &self,
        client: &Client,
        store: &AccountStore,
        fetched: &mut AccountEvent,
        lease: &Value,
    ) -> Result<()> {
        let event = &fetched.event;
        let (record, adapter) = actor(client, store, event)?;
        if self.t3_workflow && record.t3_workflow.is_none() {
            return Err(invalid("use --t3-workflow only for workflow routes"));
        }
        let request = request_of(event)?;
        let receipt = thread::scope(|scope| -> Result<_> {
            let (done, rx) = mpsc::channel::<()>();
            let heartbeat = scope.spawn(move || -> Result<()> {
                let interval = Duration::from_secs(self.lease_seconds) / 3;
                while let Err(mpsc::RecvTimeoutError::Timeout) = rx.recv_timeout(interval) {
                    change(
                        client,
                        event,
                        "renew",
                        json!({"leaseId":lease,"leaseSeconds":self.lease_seconds}),
                    )?;
                }
                Ok(())
            });
            if self.t3_workflow {
                let delivery = workflow_signal::deliver(
                    client,
                    store,
                    &record,
                    event,
                    self.t3_mcp_grant.as_deref(),
                    lease,
                    self.lease_seconds,
                );
                drop(done);
                heartbeat.join().unwrap()?;
                if let Some(delivery) = delivery? {
                    let result = workflow_signal::finish(client, &record, event, lease, delivery)?;
                    println!("{result}");
                }
                return Ok(None);
            }
            let receipt =
                store.deliver(adapter.as_ref(), &record, request, fetched, None, |wake| {
                    if let Some(cmd) = self.exec.first() {
                        wake.exec(Process::new(cmd).args(&self.exec[1..]).args(&self.args))
                    } else {
                        wake.write_jsonl(std::io::stdout().lock())
                    }
                });
            drop(done);
            heartbeat.join().unwrap()?;
            Ok(Some(receipt?))
        })?;
        let Some(receipt) = receipt else {
            return Ok(());
        };
        let AckEligibility::Eligible(ack) = store.acknowledge(&receipt, fetched)? else {
            return Err(Failure(3, json!({"code":"stale_owner"})).into());
        };
        let result = change(client, &fetched.event, "ack", json!(ack))?;
        if !self.exec.is_empty() {
            println!("{result}");
        }
        Ok(())
    }

    fn run(self, client: &Client) -> Result<()> {
        let store = client.store()?;
        let account = client.account()?;
        let project = self
            .project
            .as_ref()
            .map(|p| project::resolve(&client.directory()?, p))
            .transpose()?;
        let mut owner = self.owner.clone();
        if let Some(cid) = &self.conversation {
            let record = store
                .route(cid)?
                .ok_or_else(|| invalid("Unknown conversation"))?;
            if owner
                .as_ref()
                .is_some_and(|v| v != &record.route.owner_consumer_id)
            {
                return Err(invalid("Owner mismatch"));
            }
            owner = Some(record.route.owner_consumer_id);
        }
        let session = client.get("/v1/session")?;
        let workflow = session["workflowEnvironmentId"].as_str();
        if workflow.is_some() != self.t3_workflow {
            return Err(invalid(
                "use --t3-workflow exactly for a workflow credential",
            ));
        }
        if let Some(env) = workflow {
            let expected: ConsumerId = format!("t3-workflow-{env}").parse()?;
            if owner.as_ref().is_some_and(|v| v != &expected) {
                return Err(invalid("workflow owner mismatch"));
            }
            owner = Some(expected);
        }
        if owner.is_none() {
            owner = Some(routes::default_owner(client, &account)?);
        }
        let filter = json!({"workflowAnswers":self.t3_workflow,"state":if self.t3_workflow{"saved"}else{"pending"},"conversationId":self.conversation,"ownerConsumerId":owner,
            "projectId":project,"leaseSeconds":self.lease_seconds,"limit":1,
            "waitSeconds":if self.once{0}else{25}});
        loop {
            let data = client.post("/v1/events/pull", filter.clone())?;
            if let Some(raw) = data["events"].get(0) {
                let mut fetched = AccountEvent {
                    account: account.clone(),
                    event: serde_json::from_value(raw.clone())?,
                };
                let lease = &raw["leaseId"];
                if let Err(error) = self.deliver(client, &store, &mut fetched, lease) {
                    let nack = change(client, &fetched.event, "nack", json!({"leaseId":lease}));
                    if nack.is_ok() || !self.t3_workflow || !retired(client, &fetched.event)? {
                        nack?;
                        return Err(error);
                    }
                }
            } else if self.once && !self.jsonl {
                println!("{data}");
            }
            if self.once {
                return Ok(());
            }
        }
    }
}

impl Command {
    pub fn execute(self, client: &Client) -> Result<()> {
        let value = match self {
            Self::Listen(settings) => return settings.run(client),
            Self::Wait {
                request_id,
                timeout,
                ack,
            } => wait_for(client, &request_id, timeout, ack)?,
            Self::Updates => updates(client)?,
            Self::Ack { event_id } => {
                let raw = client.get(&format!("/v1/events/{}", segment(event_id.as_str())))?;
                let event: EventEnvelope = serde_json::from_value(raw)?;
                let store = client.store()?;
                verify_actor(client, &store, &event)?;
                let workflow = client.get("/v1/session")?["workflowEnvironmentId"].is_string();
                if let Some(record) = store
                    .route(&event.conversation_id)?
                    .filter(|r| workflow && r.t3_workflow.is_some())
                {
                    workflow_signal::confirm(client, &record, &event)?
                } else {
                    change(client, &event, "ack", acknowledgement(&event))?
                }
            }
        };
        println!("{value}");
        Ok(())
    }
}
