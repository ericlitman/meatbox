use super::*;
use std::io::{BufRead, BufReader};
use t3_credentials::Grant;
use ureq::{
    tls::{RootCerts, TlsConfig},
    Agent,
};

pub(super) const OFFLINE: Error = Error::new(StatusCode::SERVICE_UNAVAILABLE, "t3_offline");
pub(super) const RECONNECT: Error = Error::new(StatusCode::SERVICE_UNAVAILABLE, "t3_reconnect");
pub(super) const DEADLINE: i64 = 10;

pub(super) struct Client<'a> {
    pub grant: Grant,
    agent: Agent,
    session: Option<String>,
    sequence: u64,
    pub environment: String,
    lease: Option<&'a dyn Fn() -> Result<Duration>>,
}

impl<'a> Client<'a> {
    pub fn open(
        grant: Grant,
        environment: &str,
        lease: Option<&'a dyn Fn() -> Result<Duration>>,
    ) -> Result<Self> {
        let agent = Agent::config_builder()
            .proxy(None)
            .max_redirects(0)
            .tls_config(
                TlsConfig::builder()
                    .root_certs(RootCerts::PlatformVerifier)
                    .build(),
            )
            .http_status_as_error(false)
            .build()
            .into();
        let mut client = Self {
            grant,
            agent,
            environment: environment.into(),
            session: None,
            sequence: 0,
            lease,
        };
        let hello = client.rpc(
            "initialize",
            json!({"protocolVersion":"2025-06-18",
            "capabilities":{},"clientInfo":{"name":"Meatbox","version":env!("CARGO_PKG_VERSION")}}),
            None,
        )?;
        if hello["protocolVersion"] != "2025-06-18" || client.session.is_none() {
            return Err(OFFLINE);
        }
        client.rpc("notifications/initialized", json!({}), None)?;
        let local = client.call("t3_environment_read", json!({}), None)?;
        if local["environmentId"] != client.grant.environment_id {
            return Err(RECONNECT);
        }
        if client.grant.environment_id != environment {
            let remote = client.call(
                "t3_environment_read",
                json!({"environmentId":environment}),
                None,
            )?;
            if remote["environmentId"] != environment {
                return Err(RECONNECT);
            }
        }
        Ok(client)
    }

    fn timeout(&self) -> Result<Duration> {
        let mut remaining = Duration::from_secs(DEADLINE as u64);
        if let Some(lease) = self.lease {
            remaining = remaining.min(lease()?);
        }
        Ok(remaining.min(until(self.grant.expires_at).ok_or(RECONNECT)?))
    }

    fn rpc(&mut self, method: &str, params: Value, ceiling: Option<&str>) -> Result<Value> {
        self.sequence += 1;
        let notify = method == "notifications/initialized";
        let mut body = json!({"jsonrpc":"2.0","method":method,"params":params});
        if !notify {
            body["id"] = json!(self.sequence);
        }
        let mut request = self
            .agent
            .post(&self.grant.endpoint)
            .header("Authorization", format!("Bearer {}", self.grant.token))
            .header("MCP-Protocol-Version", "2025-06-18")
            .header("Accept", "application/json, text/event-stream");
        if let Some(session) = &self.session {
            request = request.header("Mcp-Session-Id", session);
        }
        if let Some(modes) = ceiling {
            request = request.header("T3-Mode-Limit", modes);
        }
        let mut response = request
            .config()
            .timeout_global(Some(self.timeout()?))
            .build()
            .send_json(&body)
            .map_err(|_| OFFLINE)?;
        if matches!(response.status().as_u16(), 401 | 403) {
            return Err(RECONNECT);
        }
        if !response.status().is_success() {
            return Err(OFFLINE);
        }
        if notify {
            return Ok(Value::Null);
        }
        if method == "initialize" {
            self.session = response
                .headers()
                .get("Mcp-Session-Id")
                .and_then(|v| v.to_str().ok())
                .filter(|s| !s.is_empty())
                .map(String::from);
        }
        let message: Value = if response
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.starts_with("text/event-stream"))
        {
            let mut data = String::new();
            let mut lines = BufReader::new(response.body_mut().as_reader()).lines();
            loop {
                let line = lines.next().ok_or(OFFLINE)?.map_err(|_| OFFLINE)?;
                if let Some(chunk) = line.strip_prefix("data:") {
                    data.push_str(chunk);
                    data.push('\n');
                }
                if line.is_empty() && !data.is_empty() {
                    let message: Value = serde_json::from_str(&data).map_err(|_| OFFLINE)?;
                    if message["id"] == self.sequence {
                        break message;
                    }
                    data.clear();
                }
            }
        } else {
            response.body_mut().read_json().map_err(|_| OFFLINE)?
        };
        if message["id"] != self.sequence || message.get("result").is_none() {
            return Err(OFFLINE);
        }
        Ok(message["result"].clone())
    }

    pub fn call(&mut self, name: &str, args: Value, ceiling: Option<&str>) -> Result<Value> {
        let result = self.rpc("tools/call", json!({"name":name,"arguments":args}), ceiling)?;
        let value = match result.get("structuredContent") {
            Some(v) => v.clone(),
            None => serde_json::from_str(result["content"][0]["text"].as_str().ok_or(OFFLINE)?)
                .map_err(|_| OFFLINE)?,
        };
        if value["code"] == "capability_denied" {
            return Err(RECONNECT);
        }
        if result["isError"] == true || !value.is_object() || value["code"].is_string() {
            return Err(OFFLINE);
        }
        Ok(value)
    }

    pub fn task(&mut self, id: &str) -> Result<Value> {
        let result = self.call(
            "list_scheduled_tasks",
            json!({"environmentId":self.environment,
            "scheduledTaskId":id}),
            None,
        )?;
        let [task] = result["tasks"].as_array().ok_or(INVALID)?.as_slice() else {
            return Err(INVALID);
        };
        if task["scheduledTaskId"] != id {
            return Err(INVALID);
        }
        Ok(task.clone())
    }

    pub fn modes(&mut self) -> Result<Value> {
        self.call(
            "orchestrator_capabilities",
            json!({"environmentId":self.environment}),
            None,
        )
    }

    pub fn read(&mut self, thread: &str) -> Result<Value> {
        let result = self.call(
            "t3_thread_read",
            json!({"environmentId":self.environment,
            "threadId":thread,"limit":1,"runLimit":1,"maxCharsPerItem":1}),
            None,
        )?;
        let t = &result["thread"];
        if t["threadId"] != thread
            || t.get("environmentId")
                .is_some_and(|v| v != &self.environment)
        {
            return Err(FORBIDDEN);
        }
        Ok(t.clone())
    }

    pub fn thread(&mut self, thread: &str, project: &str) -> Result<Value> {
        let modes = self.modes()?;
        let t = self.read(thread)?;
        if t["projectId"] != project || !writable(&t, &modes) {
            return Err(FORBIDDEN);
        }
        Ok(t)
    }
}

pub(super) fn verify(grant: Grant) -> Result<()> {
    let environment = grant.environment_id.clone();
    Client::open(grant, &environment, None).map(drop)
}

pub(super) fn writable(thread: &Value, limit: &Value) -> bool {
    thread["archived"] == false
        && thread["readOnly"] != true
        && thread["pendingRequestCount"].is_u64()
        && permitted(thread, limit)
}

pub(super) fn permitted(thread: &Value, limit: &Value) -> bool {
    let within = |key: &str, allowed: &[&str]| {
        let rank = |mode: &Value| allowed.iter().position(|s| mode == s);
        rank(&thread[key])
            .zip(rank(&limit[key]))
            .is_some_and(|(t, l)| t <= l)
    };
    within(
        "runtimeMode",
        &[
            "approval-required",
            "auto-accept-edits",
            "auto",
            "full-access",
        ],
    ) && within("interactionMode", &["plan", "default"])
}

impl Drop for Client<'_> {
    fn drop(&mut self) {
        if let (Some(session), Ok(remaining)) = (&self.session, self.timeout()) {
            let _ = self
                .agent
                .delete(&self.grant.endpoint)
                .header("Authorization", format!("Bearer {}", self.grant.token))
                .header("Mcp-Session-Id", session)
                .header("MCP-Protocol-Version", "2025-06-18")
                .config()
                .timeout_global(Some(remaining))
                .build()
                .call();
        }
    }
}
