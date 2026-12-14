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

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RouteRecord {
    pub harness_kind: String,
    pub account_scope: AccountId,
    pub conversation_id: ConversationId,
    pub route: ReturnRoute,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub webhook_url: Option<String>,
}

impl RouteRecord {
    pub fn route_version(&self) -> u32 {
        self.route.route_revision
    }

    pub fn validate(&self) -> io::Result<()> {
        if self.route_version() == 0 || self.harness_kind.is_empty() {
            return Err(invalid("invalid route"));
        }
        let requires_webhook = !matches!(
            self.route.transport,
            Transport::PollOnly | Transport::OutboundConsumer
        );
        if requires_webhook != self.webhook_url.is_some() {
            return Err(invalid("webhook target does not match transport"));
        }
        if self.route.transport == Transport::T3Thread
            && self.route.verified_conversation_link.is_none()
        {
            return Err(invalid("T3 route requires a verified thread link"));
        }
        self.webhook().map(drop)
    }

    pub(crate) fn webhook(&self) -> io::Result<Option<Url>> {
        let Some(raw) = &self.webhook_url else {
            return Ok(None);
        };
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
        Ok(Some(url))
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

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HarnessContext {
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
    #[serde(skip)]
    pub webhook_url: Option<String>,
}

fn repository(path: &Path) -> (Option<String>, Option<String>) {
    use std::fs::read_to_string;
    let Some(dot_git) = path
        .ancestors()
        .map(|p| p.join(".git"))
        .find(|p| p.exists())
    else {
        return (None, None);
    };
    let git = if dot_git.is_file() {
        let Ok(pointer) = read_to_string(&dot_git) else {
            return (None, None);
        };
        let Some(dir) = pointer.trim().strip_prefix("gitdir: ") else {
            return (None, None);
        };
        dot_git.parent().unwrap().join(dir)
    } else {
        dot_git
    };
    let branch = read_to_string(git.join("HEAD")).ok().and_then(|head| {
        head.trim()
            .strip_prefix("ref: refs/heads/")
            .map(str::to_owned)
    });
    let common = read_to_string(git.join("commondir"))
        .map(|dir| git.join(dir.trim()))
        .unwrap_or(git);
    let config = read_to_string(common.join("config")).unwrap_or_default();
    let remote = config
        .lines()
        .map(str::trim)
        .skip_while(|line| *line != r#"[remote "origin"]"#)
        .skip(1)
        .take_while(|line| !line.starts_with('['))
        .filter_map(|line| line.split_once('='))
        .find(|(key, _)| key.trim() == "url")
        .and_then(|(_, value)| config_value(value))
        .filter(|url| !url.contains("://") || !url.contains('@'));
    (branch, remote)
}

fn config_value(raw: &str) -> Option<String> {
    let mut value = String::new();
    let mut kept = 0;
    let mut quoted = false;
    let mut chars = raw.chars();
    while let Some(c) = chars.next() {
        let literal = match c {
            '"' => {
                quoted = !quoted;
                continue;
            }
            '#' | ';' if !quoted => break,
            '\\' => match chars.next()? {
                '\\' => '\\',
                '"' => '"',
                'n' => '\n',
                't' => '\t',
                'b' => '\u{8}',
                _ => return None,
            },
            c if c.is_whitespace() && !quoted => {
                if !value.is_empty() {
                    value.push(c);
                }
                continue;
            }
            c => c,
        };
        value.push(literal);
        kept = value.len();
    }
    value.truncate(kept);
    (!quoted).then_some(value)
}

impl HarnessContext {
    pub fn into_record(self) -> RouteRecord {
        RouteRecord {
            harness_kind: self.harness_kind,
            account_scope: self.account_scope,
            conversation_id: self.conversation_id,
            route: self.route,
            webhook_url: self.webhook_url,
        }
    }
}

pub trait HarnessAdapter {
    fn kind(&self) -> &str;
    fn detect(&self) -> bool;
    fn resolve_identity(&self) -> io::Result<ConsumerId>;
    fn resolve_return_route(&self, owner: ConsumerId) -> io::Result<ReturnRoute>;
    fn webhook_url(&self) -> Option<&str>;
    fn setup(
        &self,
        _request: &meatbox_core::RequestId,
        _revision: u32,
    ) -> Option<serde_json::Value> {
        None
    }
    fn verify_deep_link(&self) -> Option<String> {
        None
    }
    fn project_hints(&self) -> Vec<String> {
        vec![]
    }

    fn discover(
        &self,
        account_scope: AccountId,
        conversation: Option<ConversationId>,
    ) -> io::Result<HarnessContext> {
        let owner = self.resolve_identity()?;
        let route = self.resolve_return_route(owner)?;
        let workspace_path = std::env::current_dir()?;
        let (branch, repo_remote) = repository(&workspace_path);
        Ok(HarnessContext {
            harness_kind: self.kind().into(),
            account_scope,
            conversation_id: conversation
                .unwrap_or_else(|| route.owner_consumer_id.as_str().parse().unwrap()),
            owner_consumer_id: route.owner_consumer_id.clone(),
            thread_link: route.verified_conversation_link.clone(),
            route,
            workspace_path,
            repo_remote,
            branch,
            project_hints: self.project_hints(),
            webhook_url: self.webhook_url().map(str::to_owned),
        })
    }

    fn validate_consumer_ownership(
        &self,
        record: &RouteRecord,
        event: &EventEnvelope,
    ) -> io::Result<()> {
        if record.harness_kind != self.kind()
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
        request_id: &meatbox_core::RequestId,
        event: &EventEnvelope,
        question: Option<&EventEnvelope>,
    ) -> io::Result<WakeEnvelope> {
        WakeEnvelope::new(request_id, event, question)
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
