mod delivery;
mod state;
mod t3;

pub use delivery::*;
pub use state::*;
pub use t3::*;

use meatbox_core::{AccountId, ConsumerId, ConversationId, EventEnvelope, ReturnRoute, Transport};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io::{self, Error, ErrorKind, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use url::Url;

fn invalid(reason: &'static str) -> Error {
    Error::new(ErrorKind::InvalidInput, reason)
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut value = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        write!(value, "{byte:02x}").unwrap();
    }
    value
}

fn digest(input: &str) -> String {
    hex(&Sha256::digest(input))
}

fn random_id() -> io::Result<String> {
    let mut bytes = [0; 32];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(hex(&bytes))
}

pub fn webhook_target(raw: &str) -> io::Result<Url> {
    let url = Url::parse(raw).map_err(|_| invalid("invalid webhook target"))?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none_or(str::is_empty)
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || raw.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err(invalid("invalid webhook target"));
    }
    Ok(url)
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RouteRecord {
    pub harness_kind: String,
    pub account_scope: AccountId,
    pub conversation_id: ConversationId,
    pub route: ReturnRoute,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub webhook_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub t3_workflow: Option<T3WorkflowRoute>,
}

impl RouteRecord {
    pub fn route_version(&self) -> u32 {
        self.route.route_revision
    }

    pub fn validate(&self) -> io::Result<()> {
        if self.route_version() == 0 || self.harness_kind.is_empty() {
            return Err(invalid("invalid route"));
        }
        if self.route.transport == Transport::T3Thread
            || self.harness_kind == "t3"
                && !matches!(
                    self.route.transport,
                    Transport::Webhook | Transport::OutboundConsumer
                )
        {
            return Err(invalid("harness kind does not match transport"));
        }
        if (self.harness_kind == "t3-workflow") != self.t3_workflow.is_some() {
            return Err(invalid(
                "T3 workflow route metadata does not match harness kind",
            ));
        }
        if let Some(workflow) = &self.t3_workflow {
            workflow.validate()?;
            if self.route.owner_consumer_id != workflow.owner()
                || self.conversation_id != workflow.conversation()
                || self.route.verified_conversation_link.is_some()
                || self.route.transport != Transport::OutboundConsumer
            {
                return Err(invalid("invalid T3 workflow route"));
            }
        }
        if self.harness_kind == "standalone" && self.route.verified_conversation_link.is_some() {
            return Err(invalid("standalone route cannot carry a thread link"));
        }
        let requires_webhook = !matches!(
            self.route.transport,
            Transport::PollOnly | Transport::OutboundConsumer
        );
        if requires_webhook != self.webhook_url.is_some() {
            return Err(invalid("webhook target does not match transport"));
        }
        if self.harness_kind == "t3" {
            let Some(link) = self
                .route
                .verified_conversation_link
                .as_deref()
                .filter(|link| meatbox_core::ThreadUrl::is_t3(link))
            else {
                return Err(invalid("T3 route requires a verified thread link"));
            };
            if self.route.owner_consumer_id != t3::owner_for(link) {
                return Err(invalid("T3 route owner does not match its thread link"));
            }
        }
        self.webhook().map(drop)
    }

    pub(crate) fn webhook(&self) -> io::Result<Option<Url>> {
        self.webhook_url.as_deref().map(webhook_target).transpose()
    }

    pub fn validate_consumer_ownership(&self, event: &EventEnvelope) -> io::Result<()> {
        if self.conversation_id != event.conversation_id
            || self.route.owner_consumer_id != event.owner_consumer_id
        {
            return Err(Error::new(
                ErrorKind::PermissionDenied,
                "consumer ownership mismatch",
            ));
        }
        Ok(())
    }
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessContext {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub environment_id: Option<String>,
    pub harness_kind: String,
    pub account_scope: AccountId,
    pub conversation_id: ConversationId,
    pub owner_consumer_id: ConsumerId,
    pub route: ReturnRoute,
    pub workspace_path: PathBuf,
    pub repo_remote: Option<String>,
    pub branch: Option<String>,
    pub project_hints: Vec<String>,
    pub thread_link: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub t3_workflow: Option<T3WorkflowRoute>,
    #[serde(skip)]
    pub webhook_url: Option<String>,
}

fn git(dir: &Path, args: &[&str]) -> Option<String> {
    let output = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_COMMON_DIR")
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let value = String::from_utf8(output.stdout).ok()?;
    let value = value.trim();
    (output.status.success() && !value.is_empty()).then(|| value.to_owned())
}

fn public_url(remote: &str) -> bool {
    remote
        .split_once("://")
        .is_some_and(|(scheme, _)| !scheme.contains("::"))
        && Url::parse(remote).is_ok_and(|url| {
            matches!(url.scheme(), "https" | "http" | "ssh" | "git")
                && url.host().is_some()
                && url.password().is_none()
                && url.query().is_none()
                && url.fragment().is_none()
                && (url.username().is_empty() || !matches!(url.scheme(), "https" | "http"))
        })
}

fn public_scp(remote: &str) -> bool {
    let Some((authority, path)) = remote.split_once(':') else {
        return false;
    };
    let host = match authority.split_once('@') {
        Some((user, host)) if !user.is_empty() && !host.contains('@') => host,
        Some(_) => return false,
        None => authority,
    };
    !host.is_empty()
        && !authority.contains('/')
        && !path.is_empty()
        && path
            .split_once(':')
            .is_none_or(|(head, _)| !head.is_empty() && !head.contains('@'))
}

fn public_remote(remote: String) -> Option<String> {
    if remote.is_empty() || remote.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let public = if remote.contains("://") {
        public_url(&remote)
    } else {
        public_scp(&remote)
    };
    public.then_some(remote)
}

impl HarnessContext {
    pub fn into_record(self) -> RouteRecord {
        RouteRecord {
            harness_kind: self.harness_kind,
            account_scope: self.account_scope,
            conversation_id: self.conversation_id,
            route: self.route,
            webhook_url: self.webhook_url,
            t3_workflow: self.t3_workflow,
        }
    }
}

pub trait HarnessAdapter {
    fn kind(&self) -> &str;
    fn detect(&self) -> bool;
    fn resolve_identity(&self) -> io::Result<ConsumerId>;
    fn resolve_return_route(&self, owner: ConsumerId) -> io::Result<ReturnRoute>;
    fn webhook_url(&self) -> Option<&str>;
    fn verify_deep_link(&self) -> Option<String> {
        None
    }
    fn environment_id(&self) -> Option<String> {
        self.workflow_route().map(|r| r.environment_id.clone())
    }
    fn project_hints(&self) -> Vec<String> {
        vec![]
    }
    fn workflow_route(&self) -> Option<&T3WorkflowRoute> {
        None
    }

    fn discover(
        &self,
        account_scope: AccountId,
        conversation: Option<ConversationId>,
    ) -> io::Result<HarnessContext> {
        let owner = self.resolve_identity()?;
        let route = self.resolve_return_route(owner)?;
        let workspace_path = std::env::current_dir()?;
        let repo_remote =
            git(&workspace_path, &["remote", "get-url", "origin"]).and_then(public_remote);
        let branch = git(&workspace_path, &["branch", "--show-current"]);
        Ok(HarnessContext {
            environment_id: self.environment_id(),
            harness_kind: self.kind().into(),
            account_scope,
            conversation_id: self
                .workflow_route()
                .map(T3WorkflowRoute::conversation)
                .or(conversation)
                .unwrap_or_else(|| route.owner_consumer_id.as_str().parse().unwrap()),
            owner_consumer_id: route.owner_consumer_id.clone(),
            thread_link: route.verified_conversation_link.clone(),
            route,
            workspace_path,
            repo_remote,
            branch,
            project_hints: self.project_hints(),
            webhook_url: self.webhook_url().map(str::to_owned),
            t3_workflow: self.workflow_route().cloned(),
        })
    }

    fn validate_consumer_ownership(
        &self,
        record: &RouteRecord,
        event: &EventEnvelope,
    ) -> io::Result<()> {
        record.validate()?;
        if record.harness_kind != self.kind()
            || self.workflow_route() != record.t3_workflow.as_ref()
            || self.resolve_identity()? != record.route.owner_consumer_id
            || self.verify_deep_link() != record.route.verified_conversation_link
        {
            return Err(Error::new(
                ErrorKind::PermissionDenied,
                "wrong harness or consumer",
            ));
        }
        record.validate_consumer_ownership(event)
    }

    fn format_wake(
        &self,
        account: &AccountId,
        request_id: &meatbox_core::RequestId,
        event: &EventEnvelope,
        question: Option<&EventEnvelope>,
    ) -> io::Result<WakeEnvelope> {
        WakeEnvelope::new(account, request_id, event, question)
    }
}

#[derive(Default)]
pub struct StandaloneHarnessAdapter {
    owner: std::cell::OnceCell<ConsumerId>,
    pub transport: Option<Transport>,
    pub webhook_url: Option<String>,
}

impl StandaloneHarnessAdapter {
    pub fn new(
        owner: Option<ConsumerId>,
        transport: Option<Transport>,
        webhook_url: Option<String>,
    ) -> Self {
        Self {
            owner: owner.map(Into::into).unwrap_or_default(),
            transport,
            webhook_url,
        }
    }
}

impl HarnessAdapter for StandaloneHarnessAdapter {
    fn kind(&self) -> &str {
        "standalone"
    }

    fn detect(&self) -> bool {
        true
    }

    fn resolve_identity(&self) -> io::Result<ConsumerId> {
        if let Some(owner) = self.owner.get() {
            return Ok(owner.clone());
        }
        let id = random_id()?.parse().unwrap();
        Ok(self.owner.get_or_init(|| id).clone())
    }

    fn webhook_url(&self) -> Option<&str> {
        self.webhook_url.as_deref()
    }

    fn resolve_return_route(&self, owner: ConsumerId) -> io::Result<ReturnRoute> {
        let transport = match (self.transport, &self.webhook_url) {
            (Some(t @ (Transport::OutboundConsumer | Transport::PollOnly)), None) => t,
            (None | Some(Transport::Webhook), Some(_)) => Transport::Webhook,
            _ => return Err(invalid("select polling, waiting, a listener or a webhook")),
        };
        Ok(ReturnRoute {
            route_revision: 1,
            owner_consumer_id: owner,
            verified_conversation_link: None,
            transport,
        })
    }
}
