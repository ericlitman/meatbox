use super::*;
use meatbox_core::Transport;
use meatbox_harness::{
    HarnessAdapter, HarnessContext, RouteRecord, StandaloneHarnessAdapter, T3HarnessAdapter,
    T3WorkflowChannel, T3WorkflowHarnessAdapter, T3WorkflowRoute,
};
use sha2::{Digest, Sha256};
use std::{fs, io::Write};

pub const WEBHOOK_HINT: &str = concat!(
    "In T3, use setup.schedule_task and pass --scheduled-task-id and --webhook-url. ",
    "With Connect off use --challenge. For standalone polling use --poll on ask."
);

#[derive(Subcommand)]
pub enum Command {
    #[command(
        about = "Show account, project, git and return route",
        after_help = "meatbox context --harness standalone -p demo"
    )]
    Context {
        #[arg(short, long, help = "Select a project by slug, alias or ID")]
        project: Option<String>,
        #[command(flatten)]
        routing: Routing,
    },
    #[command(subcommand, about = "Register a webhook for this conversation")]
    Connect(Connect),
    #[command(
        about = "Transfer a conversation and its pending events",
        after_help = "meatbox handoff session --to-owner worker"
    )]
    Handoff {
        #[arg(help = "Conversation ID to transfer")]
        conversation_id: ConversationId,
        #[arg(long, help = "Consumer ID taking ownership")]
        to_owner: ConsumerId,
        #[arg(long, value_parser=["standalone","t3"],default_value="standalone")]
        #[arg(help = "Select T3 or standalone delivery")]
        harness: String,
        #[arg(long, help = "Register a private webhook URL for this conversation")]
        webhook_url: Option<String>,
    },
    #[command(
        about = "Publish the exact staged revision",
        after_help = "meatbox publish req_id --revision 1"
    )]
    Publish {
        #[arg(help = "Request ID")]
        request_id: RequestId,
        #[arg(long, help = "Publish only this staged revision")]
        revision: u32,
        #[arg(long, help = "Register a private webhook URL for this conversation")]
        webhook_url: Option<String>,
    },
}

#[derive(Subcommand)]
pub enum Connect {
    #[command(
        about = "Register this T3 thread webhook before publishing",
        after_help = "meatbox connect t3 --publish req --revision 1 --challenge"
    )]
    T3 {
        #[arg(long, help = "Register a private webhook URL for this conversation")]
        webhook_url: Option<String>,
        #[arg(long, conflicts_with = "handoff", help = "Use this conversation ID")]
        conversation: Option<ConversationId>,
        #[arg(long, help = "Transfer this conversation to the current thread")]
        handoff: Option<ConversationId>,
        #[arg(long, requires = "revision")]
        #[arg(help = "Bind a staged request and publish only if you created it")]
        publish: Option<RequestId>,
        #[arg(long, requires = "publish", help = "Publish only this staged revision")]
        revision: Option<u32>,
        #[arg(long, requires = "publish")]
        #[arg(conflicts_with_all=["scheduled_task_id","handoff","webhook_url"])]
        challenge: bool,
        #[arg(long, requires = "publish", conflicts_with = "handoff")]
        scheduled_task_id: Option<String>,
        #[arg(long, requires = "scheduled_task_id", conflicts_with = "webhook_url")]
        nonce: Option<String>,
    },
}

#[derive(Args, Default)]
pub struct Routing {
    #[arg(long,value_parser=["t3","t3-workflow","standalone"])]
    #[arg(help = "Select a thread, workflow or standalone delivery")]
    pub harness: Option<String>,
    #[arg(long, requires = "harness", help = "T3 workflow run ID")]
    run_id: Option<String>,
    #[arg(long,requires="harness",value_parser=["requestId,eventId"])]
    wait_schema: Option<String>,
    #[arg(long, requires = "harness", help = "T3 workflow wait name")]
    wait_name: Option<String>,
    #[arg(long, requires = "harness", help = "T3 workflow environment ID")]
    environment_id: Option<String>,
    #[arg(long, help = "Use this standalone consumer ID")]
    pub owner: Option<ConsumerId>,
    #[arg(long, help = "Use this conversation ID")]
    pub conversation: Option<ConversationId>,
    #[arg(long,conflicts_with_all=["wait","webhook_url"])]
    #[arg(help = "Use standalone polling and return immediately")]
    poll: bool,
    #[arg(long, conflicts_with = "webhook_url")]
    #[arg(help = "Use standalone polling and wait for the first event")]
    pub wait: bool,
    #[arg(long, help = "Register a private webhook URL for this conversation")]
    webhook_url: Option<String>,
    #[arg(long, conflicts_with_all = ["webhook_url", "wait", "poll", "owner"])]
    #[arg(help = "Deliver to the webhook bound to this T3 thread")]
    t3_webhook_url: Option<String>,
}

pub fn default_owner(client: &Client, account: &AccountId) -> Result<ConsumerId> {
    let dir = client
        .state
        .join("accounts")
        .join(hex::encode(Sha256::digest(account.as_str())));
    fs::create_dir_all(&dir)?;
    let credential = hex::encode(Sha256::digest(client.credential_id()?));
    let path = dir.join(format!("standalone-owner-{credential}"));
    if !path.exists() {
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        tmp.write_all(
            StandaloneHarnessAdapter::default()
                .resolve_identity()?
                .as_str()
                .as_bytes(),
        )?;
        if let Err(e) = tmp.persist_noclobber(&path) {
            if e.error.kind() != std::io::ErrorKind::AlreadyExists {
                return Err(e.into());
            }
        }
    }
    Ok(fs::read_to_string(path)?.parse()?)
}

impl Routing {
    pub fn workflow(&self, data: &Value) -> Result<Option<T3WorkflowRoute>> {
        let manifest_workflow = data.get("t3Workflow").is_some_and(|value| !value.is_null());
        let workflow = match self.harness.as_deref() {
            Some(kind) if kind != "t3-workflow" && manifest_workflow => {
                return Err(invalid(
                    "Manifest t3Workflow requires --harness t3-workflow",
                ));
            }
            Some(kind) => kind == "t3-workflow",
            None => manifest_workflow,
        };
        if !workflow {
            if self.run_id.is_some()
                || self.wait_name.is_some()
                || self.environment_id.is_some()
                || self.wait_schema.is_some()
            {
                return Err(invalid(
                    "--run-id, --wait-name and --environment-id require --harness t3-workflow",
                ));
            }
            return Ok(None);
        }
        if self.owner.is_some()
            || self.conversation.is_some()
            || self.explicit_transport()
            || data
                .get("conversationId")
                .is_some_and(|value| !value.is_null())
            || data
                .get("standaloneOwnerId")
                .is_some_and(|value| !value.is_null())
        {
            return Err(invalid(
                "T3 workflows cannot use an owner, conversation, --poll, --wait or webhook",
            ));
        }
        let value = |flag: &Option<String>, name: &str, option: &str| {
            flag.clone()
                .or_else(|| data["t3Workflow"][name].as_str().map(String::from))
                .ok_or_else(|| {
                    invalid(format!(
                        "T3 workflow requires {option} or t3Workflow.{name}"
                    ))
                })
        };
        if data["t3Workflow"]
            .get("waitSchema")
            .is_some_and(|v| v != &json!(["requestId", "eventId"]))
            || (self.wait_schema.is_none()
                && data["t3Workflow"]["waitSchema"] != json!(["requestId", "eventId"]))
        {
            return Err(invalid(
                "declare --wait-schema requestId,eventId for a structured workflow wait",
            ));
        }
        let accepts_questions = match &data["t3Workflow"]["acceptsQuestions"] {
            Value::Null => false,
            Value::Bool(value) => *value,
            _ => return Err(invalid("t3Workflow.acceptsQuestions must be true or false")),
        };
        let channel = match &data["t3Workflow"]["channel"] {
            Value::Null => None,
            value => Some(
                serde_json::from_value::<T3WorkflowChannel>(value.clone())
                    .map_err(|error| invalid(format!("t3Workflow.channel: {error}")))?,
            ),
        };
        let route = T3WorkflowRoute {
            run_id: value(&self.run_id, "runId", "--run-id")?,
            wait_name: value(&self.wait_name, "waitName", "--wait-name")?,
            environment_id: value(&self.environment_id, "environmentId", "--environment-id")?,
            accepts_questions,
            channel,
        };
        route.validate().map_err(invalid)?;
        Ok(Some(route))
    }

    pub fn intent(&self, workflow: Option<&T3WorkflowRoute>) -> Value {
        let mut intent = json!({"harness":self.harness,"owner":self.owner,
            "conversation":self.conversation,
            "poll":self.poll,"wait":self.wait,"webhookUrl":self.webhook_flag()});
        if let Some(route) = workflow {
            intent["harness"] = json!("t3-workflow");
            intent["t3Workflow"] = json!(route);
        }
        intent
    }

    pub fn webhook_flag(&self) -> Option<&String> {
        self.t3_webhook_url.as_ref().or(self.webhook_url.as_ref())
    }

    pub fn explicit_transport(&self) -> bool {
        self.poll || self.wait || self.webhook_flag().is_some()
    }

    pub fn discover(
        self,
        client: &Client,
        workflow: Option<T3WorkflowRoute>,
    ) -> Result<HarnessContext> {
        let account = client.account()?;
        let explicit_transport = self.explicit_transport();
        let mut t3 = if workflow.is_some() {
            T3HarnessAdapter::default()
        } else {
            client.t3.clone()
        };
        let use_t3 = self.harness.as_deref().map_or_else(
            || t3.detect() && self.owner.is_none() && !self.poll && !self.wait,
            |v| v == "t3",
        );
        let mut ctx = if let Some(route) = workflow {
            T3WorkflowHarnessAdapter::new(route).discover(account, None)?
        } else if use_t3 {
            if self.owner.is_some() || self.poll || self.wait {
                return Err(invalid(
                    "Use --harness standalone for --owner, --poll or --wait",
                ));
            }
            t3.webhook_url = self.t3_webhook_url.or(self.webhook_url).or(t3.webhook_url);
            t3.discover(account, self.conversation)?
        } else {
            if self.t3_webhook_url.is_some() {
                return Err(invalid("--t3-webhook-url requires a T3 thread"));
            }
            let owner = match self.owner {
                Some(v) => v,
                None => default_owner(client, &account)?,
            };
            let transport = if self.webhook_url.is_some() {
                Transport::Webhook
            } else if self.poll || self.wait {
                Transport::PollOnly
            } else {
                Transport::OutboundConsumer
            };
            StandaloneHarnessAdapter::new(Some(owner), Some(transport), self.webhook_url)
                .discover(account, self.conversation)?
        };
        if let Some(record) = client.store()?.route(&ctx.conversation_id)? {
            if record.route.owner_consumer_id != ctx.owner_consumer_id
                || record.harness_kind != ctx.harness_kind
                || record.t3_workflow != ctx.t3_workflow
            {
                return Err(Failure(3, json!({"code":"handoff_required"})).into());
            }
            if explicit_transport {
                ctx.route.route_revision = record.route.route_revision;
            } else {
                if ctx.webhook_url.is_none() {
                    ctx.webhook_url = record.webhook_url;
                    ctx.route = record.route;
                } else {
                    ctx.route.route_revision = record.route.route_revision;
                }
                ctx.t3_workflow = record.t3_workflow;
            }
        }
        Ok(ctx)
    }
}

pub fn registered_t3(client: &Client, ctx: &HarnessContext) -> Result<Option<RouteRecord>> {
    Ok(
        AccountStore::open(&client.state, ctx.account_scope.clone())?
            .route(&ctx.conversation_id)?
            .filter(|r| {
                r.harness_kind == ctx.harness_kind
                    && r.route.owner_consumer_id == ctx.owner_consumer_id
            }),
    )
}

pub fn wire(record: &RouteRecord) -> Value {
    let mut route = json!(record.route);
    if let Some(url) = &record.webhook_url {
        route["webhookUrl"] = json!(url);
    }
    route
}

pub fn remember(store: &AccountStore, mut record: RouteRecord, version: u32) -> Result<()> {
    let mut current = match store.route(&record.conversation_id)? {
        Some(old) => old,
        None => {
            record.route.route_revision = 1;
            store.register(&record)?;
            record.clone()
        }
    };
    while current.route_version() < version {
        current = store.handoff(&current, record.clone())?;
    }
    record.route.route_revision = version;
    if current != record {
        return Err(Failure(3, json!({"code":"route_conflict"})).into());
    }
    Ok(())
}

pub fn register(client: &Client, record: RouteRecord, handoff: bool) -> Result<Value> {
    record.validate()?;
    let store = client.store()?;
    let cid = &record.conversation_id;
    if !handoff
        && store
            .route(cid)?
            .is_some_and(|r| r.route.owner_consumer_id != record.route.owner_consumer_id)
    {
        return Err(invalid("Use --handoff to transfer ownership"));
    }
    store.reserve_t3_webhook(&record)?;
    let mut body = wire(&record);
    body["handoff"] = json!(handoff);
    let result = client.put(
        &format!("/v1/conversations/{}/route", segment(cid.as_str())),
        body,
    )?;
    if result["ownerConsumerId"] != json!(record.route.owner_consumer_id)
        || result["conversationId"] != json!(cid)
    {
        return Err("route mismatch".into());
    }
    let version = serde_json::from_value(result["routeVersion"].clone())?;
    remember(&store, record, version)?;
    Ok(result)
}

fn publishable(client: &Client, request: &Value, revision: u32) -> Result<bool> {
    let current = &request["revision"];
    if current["state"] != "staged" || current["revision"] != revision {
        return Ok(false);
    }
    Ok(request["authority"]["publisherId"] == json!(client.credential_id()?))
}

fn publish(client: &Client, id: &RequestId, revision: u32) -> Result<Value> {
    client.post(
        &format!("/v1/requests/{}/publish", segment(id.as_str())),
        json!({"revision":revision}),
    )
}

impl Command {
    pub fn execute(self, client: &Client) -> Result<Value> {
        match self {
            Self::Context {
                project: explicit,
                routing,
            } => {
                let workflow = routing.workflow(&Value::Null)?;
                let ctx = routing.discover(client, workflow)?;
                let mut config = client.snapshot()?;
                let mut output = serde_json::to_value(&ctx)?;
                let select = |config: &Value| -> Result<_> {
                    let directory = serde_json::from_value(config.clone())?;
                    Ok(project::select(
                        &directory,
                        &ctx,
                        explicit.as_deref(),
                        None,
                        false,
                    ))
                };
                let mut selected = select(&config)?;
                let missed = matches!(&selected, Err(Failure(_, body))
                    if body["code"] == "project_unknown");
                if explicit.is_some() && missed {
                    if let Ok(fresh) = client.config() {
                        config = fresh;
                        selected = select(&config)?;
                    }
                }
                match selected {
                    Ok(project) => {
                        output["projectId"] = json!(project.project_id);
                        output["project"] = json!(project);
                    }
                    Err(Failure(_, body))
                        if explicit.is_none() && body["code"] == "project_ambiguous" =>
                    {
                        output["project"] = Value::Null;
                        output["projectAmbiguous"] = json!(true);
                        output["availableProjects"] = body["options"].clone();
                        output["hint"] =
                            json!("Pass -p <slug> on ask, ready, request-permission, or check.");
                    }
                    Err(error) => return Err(error.into()),
                }
                output["accountId"] = config["accountId"].clone();
                output["accountDisplayName"] = config["accountDisplayName"].clone();
                output["repo"] = json!(project::repo(&ctx.workspace_path));
                Ok(output)
            }
            Self::Handoff {
                conversation_id,
                to_owner,
                harness,
                webhook_url,
            } => {
                let ctx = if harness == "t3" {
                    let mut t3 = client.t3.clone();
                    t3.webhook_url = webhook_url.or(t3.webhook_url);
                    if t3.resolve_identity()? != to_owner {
                        return Err(invalid("T3 owner must match this thread"));
                    }
                    t3.discover(client.account()?, Some(conversation_id))?
                } else {
                    let transport = webhook_url.is_none().then_some(Transport::OutboundConsumer);
                    StandaloneHarnessAdapter::new(Some(to_owner), transport, webhook_url)
                        .discover(client.account()?, Some(conversation_id))?
                };
                register(client, ctx.into_record(), true)
            }
            Self::Connect(Connect::T3 {
                webhook_url,
                conversation,
                handoff,
                publish: id,
                revision,
                challenge,
                scheduled_task_id,
                nonce,
            }) => {
                let mut t3 = client.t3.clone();
                if challenge || scheduled_task_id.is_some() {
                    let mut args = json!({"requestId":id,"revision":revision,
                        "context":{"environmentId":t3.t3_environment_id,
                            "threadId":t3.t3_thread_id,"projectId":t3.t3_project_id}});
                    if challenge {
                        return client.post("/v1/t3/return-route/challenge", args);
                    }
                    args["scheduledTaskId"] = json!(scheduled_task_id);
                    let outbound = nonce.is_some();
                    if let Some(nonce) = nonce {
                        args["nonce"] = json!(nonce);
                        t3.webhook_url = None;
                    } else {
                        t3.webhook_url = webhook_url.or(t3.webhook_url);
                    }
                    let detail = requests::get(
                        client,
                        id.as_ref().ok_or_else(|| invalid("missing request"))?,
                    )?;
                    let actual: ConversationId =
                        field(&detail["request"]["identity"], "conversationId")?.parse()?;
                    if conversation.as_ref().is_some_and(|v| v != &actual) {
                        return Err(invalid("conversation mismatch"));
                    }
                    let mut ctx = t3.discover(client.account()?, Some(actual))?;
                    if !outbound {
                        if ctx.webhook_url.is_none() {
                            ctx.webhook_url =
                                registered_t3(client, &ctx)?.and_then(|r| r.webhook_url);
                        }
                        args["webhookUrl"] = json!(ctx.webhook_url);
                        ctx.route.transport = Transport::Webhook;
                    }
                    let mut record = ctx.into_record();
                    if outbound {
                        record.route.transport = Transport::OutboundConsumer;
                    }
                    record.validate()?;
                    let store = client.store()?;
                    store.reserve_t3_webhook(&record)?;
                    let result = client.post("/v1/t3/return-route", args)?;
                    let version: u32 = serde_json::from_value(result["routeRevision"].clone())?;
                    if result["replayed"] != true
                        || store
                            .route(&record.conversation_id)?
                            .is_none_or(|current| current.route_version() < version)
                    {
                        remember(&store, record, version)?;
                    }
                    return Ok(result);
                }
                t3.webhook_url = webhook_url.or(t3.webhook_url);
                let transfer = handoff.is_some();
                let mut cid = conversation.or(handoff);
                if let (Some(id), Some(revision)) = (&id, revision) {
                    let r = requests::get(client, id)?;
                    let request = &r["request"];
                    if !publishable(client, request, revision)? {
                        return publish(client, id, revision);
                    }
                    let actual: ConversationId =
                        field(&request["identity"], "conversationId")?.parse()?;
                    if cid.as_ref().is_some_and(|v| v != &actual)
                        || (!transfer
                            && request["returnRoute"]["ownerConsumerId"]
                                != json!(t3.resolve_identity()?))
                    {
                        return Err(invalid(
                            "Staged request belongs to another conversation or owner",
                        ));
                    }
                    cid = Some(actual);
                }
                let mut ctx = t3.discover(client.account()?, cid)?;
                if ctx.webhook_url.is_none() {
                    ctx.webhook_url = registered_t3(client, &ctx)?.and_then(|r| r.webhook_url);
                }
                if ctx.webhook_url.is_none() {
                    return Err(Failure(
                        2,
                        json!({"code":"invalid_args",
                        "message":"Supply --webhook-url or T3CODE_WEBHOOK_URL",
                        "hint":WEBHOOK_HINT}),
                    )
                    .into());
                }
                ctx.route.transport = Transport::Webhook;
                let result = register(client, ctx.into_record(), transfer)?;
                match (id, revision) {
                    (Some(id), Some(rev)) => publish(client, &id, rev),
                    _ => Ok(result),
                }
            }
            Self::Publish {
                request_id,
                revision,
                webhook_url,
            } => {
                let r = requests::get(client, &request_id)?;
                let request = &r["request"];
                if request["returnRoute"]["transport"] == "t3Thread"
                    || (request["returnRoute"]["transport"] == "pollOnly"
                        && request["returnRoute"]["verifiedConversationLink"]
                            .as_str()
                            .is_some_and(meatbox_core::ThreadUrl::is_t3))
                {
                    return Self::Connect(Connect::T3 {
                        webhook_url,
                        conversation: None,
                        handoff: None,
                        publish: Some(request_id),
                        challenge: false,
                        scheduled_task_id: None,
                        nonce: None,
                        revision: Some(revision),
                    })
                    .execute(client);
                }
                if let Some(url) = webhook_url {
                    if !publishable(client, request, revision)? {
                        return publish(client, &request_id, revision);
                    }
                    let cid = field(&request["identity"], "conversationId")?.parse()?;
                    let mut record = client
                        .store()?
                        .route(&cid)?
                        .ok_or_else(|| invalid("Unknown conversation"))?;
                    if record.harness_kind == "t3"
                        && client.t3.verify_deep_link() != record.route.verified_conversation_link
                    {
                        return Err(invalid(
                            "Run publish --webhook-url in the T3 thread that owns this \
                             conversation, or use meatbox handoff",
                        ));
                    }
                    if record.harness_kind == "t3" && record.webhook_url.as_ref() != Some(&url) {
                        return Err(invalid(
                            "Verify a replacement T3 webhook with meatbox connect t3 \
                             --scheduled-task-id <task> --webhook-url <url> --publish <id> \
                             --revision <revision>",
                        ));
                    }
                    if record.harness_kind != "t3" {
                        record.route.transport = Transport::Webhook;
                    }
                    record.webhook_url = Some(url);
                    register(client, record, false)?;
                }
                publish(client, &request_id, revision)
            }
        }
    }
}
