use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeSet,
    io::Write,
    path::Path,
    process::{Command, Stdio},
};

pub const BACKEND: &str = "http://127.0.0.1:7420";
pub const RECEIPT: &str = "serve.json";

#[derive(Debug)]
struct Refused(String);

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Refused {}

enum Local {
    Socket(PathBuf),
    Mac(u16, String),
}

impl Local {
    fn discover() -> Result<Self> {
        if cfg!(target_os = "linux") {
            return Ok(Self::Socket("/var/run/tailscale/tailscaled.sock".into()));
        }
        let output = Command::new("tailscale")
            .args(["debug", "local-creds"])
            .output()?;
        if !output.status.success() {
            return Err("Tailscale LocalAPI unavailable".into());
        }
        let line = std::str::from_utf8(&output.stdout)?;
        match line.split_whitespace().collect::<Vec<_>>().as_slice() {
            ["curl", "--unix-socket", path, _] if path.starts_with('/') => {
                Ok(Self::Socket(path.into()))
            }
            ["curl", user, url] if user.starts_with("-u:") && user.len() > 3 => {
                let port = url
                    .strip_prefix("http://localhost:")
                    .and_then(|s| s.strip_suffix("/localapi/v0/status"))
                    .ok_or("unsupported LocalAPI")?
                    .parse()?;
                Ok(Self::Mac(port, STANDARD.encode(&user[2..])))
            }
            _ => Err("unsupported Tailscale LocalAPI".into()),
        }
    }

    fn call(&self, path: &str, write: Option<(&str, &Value)>) -> Result<(String, Value)> {
        let (status, tag, bytes) = match self {
            Self::Mac(port, auth) => {
                let agent: ureq::Agent = ureq::Agent::config_builder()
                    .proxy(None)
                    .timeout_global(Some(Duration::from_secs(10)))
                    .http_status_as_error(false)
                    .max_redirects(0)
                    .build()
                    .into();
                let url = format!("http://127.0.0.1:{port}/localapi/v0/{path}");
                let auth = format!("Basic {auth}");
                let mut response = if let Some((etag, config)) = write {
                    agent
                        .post(url)
                        .header("Authorization", &auth)
                        .header("If-Match", etag)
                        .send_json(config)?
                } else {
                    agent.get(url).header("Authorization", &auth).call()?
                };
                let tag = response
                    .headers()
                    .get("etag")
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("")
                    .to_owned();
                (
                    response.status().as_u16(),
                    tag,
                    response.body_mut().read_to_vec()?,
                )
            }
            Self::Socket(socket) => {
                let mut command = Command::new("curl");
                command
                    .args([
                        "-q",
                        "-si",
                        "--max-time",
                        "10",
                        "--noproxy",
                        "*",
                        "--unix-socket",
                    ])
                    .arg(socket)
                    .arg(format!("http://local-tailscaled.sock/localapi/v0/{path}"));
                if let Some((tag, _)) = write {
                    command
                        .args([
                            "-H",
                            &format!("If-Match: {tag}"),
                            "-H",
                            "Content-Type: application/json",
                            "--data-binary",
                            "@-",
                        ])
                        .stdin(Stdio::piped());
                }
                let mut child = command.stdout(Stdio::piped()).spawn()?;
                if let Some((_, body)) = write {
                    child
                        .stdin
                        .take()
                        .ok_or("missing stdin")?
                        .write_all(body.to_string().as_bytes())?;
                }
                let output = child.wait_with_output()?;
                if !output.status.success() {
                    return Err("Tailscale LocalAPI unavailable".into());
                }
                let (headers, body) = std::str::from_utf8(&output.stdout)?
                    .split_once("\r\n\r\n")
                    .ok_or("invalid LocalAPI response")?;
                let status = headers
                    .split_whitespace()
                    .nth(1)
                    .ok_or("missing status")?
                    .parse()?;
                let tag = headers
                    .lines()
                    .filter_map(|s| s.split_once(':'))
                    .find(|(k, _)| k.eq_ignore_ascii_case("etag"))
                    .map_or("", |(_, v)| v.trim());
                (status, tag.to_owned(), body.as_bytes().to_vec())
            }
        };
        let refusal = match status {
            200..=299 => None,
            412 => Some("Serve configuration changed. Rediscover before applying.".to_owned()),
            _ => Some(format!(
                "Tailscale LocalAPI denied ({status}). Rediscover before applying."
            )),
        };
        if let Some(message) = refusal {
            return Err(match write {
                Some(_) => Box::new(Refused(message)) as ServiceError,
                None => message.into(),
            });
        }
        if write.is_some() {
            return Ok((tag, Value::Null));
        }
        Ok((tag, serde_json::from_slice(&bytes)?))
    }

    fn config(&self) -> Result<(String, Value)> {
        let (tag, config) = self.call("serve-config", None)?;
        if tag.trim().is_empty() || tag == "*" {
            return Err("conditional Serve writes unavailable".into());
        }
        Ok((tag, if config.is_null() { json!({}) } else { config }))
    }
}

#[derive(Clone, Serialize, Deserialize, PartialEq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Mapping {
    pub host: String,
    pub port: u16,
    backend: String,
    tcp: Value,
    web: Value,
}

fn entries<'a>(
    config: &'a Value,
    key: &str,
) -> Result<impl Iterator<Item = (&'a String, &'a Value)>> {
    let map = &config[key];
    if !map.is_null() && !map.is_object() {
        return Err("ambiguous Serve configuration".into());
    }
    Ok(map.as_object().into_iter().flatten())
}

fn occupied(config: &Value, ports: &mut BTreeSet<u16>) -> Result<()> {
    let keys = config
        .as_object()
        .ok_or("invalid Serve configuration")?
        .keys();
    for key in keys {
        match key.as_str() {
            "TCP" | "Web" | "AllowFunnel" => {
                for (address, value) in entries(config, key)? {
                    let port = if key == "TCP" {
                        address.as_str()
                    } else {
                        address.rsplit_once(':').ok_or("invalid Serve host")?.1
                    };
                    if key == "AllowFunnel" && !value.is_boolean() {
                        return Err("unknown Funnel state".into());
                    }
                    ports.insert(port.parse()?);
                }
            }
            "Foreground" | "Services" => {
                for (_, nested) in entries(config, key)? {
                    occupied(nested, ports)?;
                }
            }
            _ => return Err("unrecognized Serve configuration, inspect manually".into()),
        }
    }
    Ok(())
}

impl Mapping {
    fn new(host: &str, port: u16) -> Self {
        Self {
            host: host.into(),
            port,
            backend: BACKEND.into(),
            tcp: json!({"HTTPS":true}),
            web: json!({"Handlers":{"/":{"Proxy":BACKEND}}}),
        }
    }
    pub fn url(&self) -> String {
        if self.port == 443 {
            format!("https://{}", self.host)
        } else {
            format!("https://{}:{}", self.host, self.port)
        }
    }
    fn address(&self) -> String {
        format!("{}:{}", self.host, self.port)
    }
    fn remove(&self, config: &mut Value) -> Result<()> {
        if self != &Self::new(&self.host, self.port)
            || config["TCP"][self.port.to_string()] != self.tcp
            || config["Web"][self.address()] != self.web
        {
            return Err("Serve mapping changed".into());
        }
        for (key, id) in [("TCP", self.port.to_string()), ("Web", self.address())] {
            let map = config[key]
                .as_object_mut()
                .ok_or("invalid Serve configuration")?;
            map.remove(&id);
            if map.is_empty() {
                config.as_object_mut().unwrap().remove(key);
            }
        }
        let mut used = BTreeSet::new();
        occupied(config, &mut used)?;
        if used.contains(&self.port) {
            return Err("conflicting Serve mapping or Funnel".into());
        }
        Ok(())
    }
    fn choose(host: &str, config: &Value) -> Result<(Self, bool)> {
        let mut used = BTreeSet::new();
        occupied(config, &mut used)?;
        let mut matched = None;
        for (address, web) in entries(config, "Web")? {
            if web["Handlers"]["/"]["Proxy"] == BACKEND {
                let port = address
                    .rsplit_once(':')
                    .ok_or("invalid Serve host")?
                    .1
                    .parse()?;
                let mapping = Self::new(host, port);
                mapping.remove(&mut config.clone())?;
                if matched.replace(mapping).is_some() {
                    return Err("ambiguous Meatbox mappings".into());
                }
            }
        }
        if let Some(mapping) = matched {
            return Ok((mapping, true));
        }
        let port = (7443..=u16::MAX)
            .find(|p| !used.contains(p))
            .ok_or("no available Serve port")?;
        Ok((Self::new(host, port), false))
    }
}

pub struct Proposal {
    local: Local,
    tag: String,
    config: Value,
    pub mapping: Mapping,
    pub reuse: bool,
}

impl Proposal {
    pub fn discover() -> Result<Self> {
        let local = Local::discover()?;
        let (_, status) = local.call("status", None)?;
        let host = field(&status["Self"], "DNSName")?.trim_end_matches('.');
        if status["BackendState"] != "Running"
            || host.is_empty()
            || !host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-'))
            || !status["CertDomains"]
                .as_array()
                .is_some_and(|domains| domains.iter().any(|d| d == host))
        {
            return Err("Tailscale must be running with HTTPS certificates enabled".into());
        }
        let (tag, config) = local.config()?;
        let (mapping, reuse) = Mapping::choose(host, &config)?;
        Ok(Self {
            local,
            tag,
            config,
            mapping,
            reuse,
        })
    }
    pub fn apply(mut self, approved: &str, state: &Path) -> Result<Mapping> {
        if self.mapping.url() != approved {
            return Err("Serve proposal changed, review again".into());
        }
        if !self.reuse {
            client::save_file(state, RECEIPT, &serde_json::to_vec(&self.mapping)?)?;
            self.config["TCP"][self.mapping.port.to_string()] = self.mapping.tcp.clone();
            self.config["Web"][self.mapping.address()] = self.mapping.web.clone();
            if let Err(error) = commit(&self.local, &self.tag, &self.config) {
                if error.is::<Refused>() {
                    std::fs::remove_file(state.join(RECEIPT))?;
                }
                return Err(error);
            }
        }
        Ok(self.mapping)
    }
}

fn commit(local: &Local, tag: &str, config: &Value) -> Result<()> {
    local.call("serve-config", Some((tag, config)))?;
    if local.config()?.1 != *config {
        return Err("Serve readback differs, inspect before continuing".into());
    }
    Ok(())
}

pub fn remove(mapping: &Mapping) -> Result<()> {
    let local = Local::discover()?;
    let (tag, mut config) = local.config()?;
    if config["TCP"][mapping.port.to_string()].is_null()
        && config["Web"][mapping.address()].is_null()
    {
        return Ok(());
    }
    mapping.remove(&mut config)?;
    commit(&local, &tag, &config)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proposal_preserves_existing_handlers_and_rejects_ambiguous_ownership() {
        let host = "node.example";
        let base = json!({"TCP":{"443":{"HTTPS":true},"8443":{"HTTPS":true}},
          "Web":{"node.example:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:9000"}}}},
          "Foreground":{"session":{"TCP":{"7444":{"HTTPS":true}}}},
          "Services":{"svc:test":{"Web":{"other.example:7445":{"Handlers":{}}}}}});
        let (mapping, reuse) = Mapping::choose(host, &base).unwrap();
        assert!(!reuse);
        assert_eq!(mapping.port, 7443);
        let mut config = base.clone();
        config["TCP"]["7443"] = mapping.tcp.clone();
        config["Web"][mapping.address()] = mapping.web.clone();
        assert!(Mapping::choose(host, &config).unwrap().1);
        let mut changed = config.clone();
        changed["Web"][mapping.address()]["Handlers"]["/"]["Proxy"] =
            json!("http://127.0.0.1:8080");
        assert!(mapping.remove(&mut changed).is_err());
        assert_eq!(Mapping::choose(host, &changed).unwrap().0.port, 7446);
        let mut funnel = config.clone();
        funnel["AllowFunnel"][mapping.address()] = json!(true);
        assert!(Mapping::choose(host, &funnel).is_err());
        assert!(mapping.remove(&mut funnel).is_err());
        mapping.remove(&mut config).unwrap();
        assert_eq!(config, base);
        assert!(Mapping::choose(host, &json!({"Unknown":{"7443":true}})).is_err());
    }

    #[test]
    fn serve_receipt_survives_every_write_tailscale_did_not_refuse() {
        use std::io::{BufRead, BufReader};
        use std::net::TcpListener;
        for (status, kept) in [(200, true), (412, false)] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let local = Local::Mac(listener.local_addr().unwrap().port(), "fixture".into());
            let replies = if status == 200 {
                vec![200, 200]
            } else {
                vec![status]
            };
            let server = thread::spawn(move || {
                for code in replies {
                    let (mut stream, _) = listener.accept().unwrap();
                    let mut reader = BufReader::new(&mut stream);
                    let mut length = 0;
                    loop {
                        let mut line = String::new();
                        reader.read_line(&mut line).unwrap();
                        if line == "\r\n" {
                            break;
                        }
                        if let Some((name, value)) = line.split_once(':') {
                            if name.eq_ignore_ascii_case("content-length") {
                                length = value.trim().parse().unwrap();
                            }
                        }
                    }
                    reader.read_exact(&mut vec![0; length]).unwrap();
                    write!(reader.into_inner(), "HTTP/1.1 {code} response\r\nETag: \"next\"\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}").unwrap();
                }
            });
            let state = tempfile::tempdir().unwrap();
            let proposal = Proposal {
                local,
                tag: "\"snapshot\"".into(),
                config: json!({}),
                mapping: Mapping::new("node.example", 7443),
                reuse: false,
            };
            let url = proposal.mapping.url();
            assert!(proposal.apply(&url, state.path()).is_err());
            server.join().unwrap();
            assert_eq!(state.path().join(RECEIPT).exists(), kept);
        }
    }

    #[test]
    fn local_api_requires_a_specific_etag_and_never_retries_a_failed_write() {
        use std::io::{BufRead, BufReader};
        use std::net::TcpListener;
        for (tag, status, failure) in [
            ("", 200, "conditional Serve writes unavailable"),
            ("*", 200, "conditional Serve writes unavailable"),
            ("\"snapshot\"", 412, "configuration changed"),
            ("\"snapshot\"", 403, "denied"),
            ("\"snapshot\"", 200, ""),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let api = Local::Mac(listener.local_addr().unwrap().port(), "fixture".into());
            let server = thread::spawn(move || {
                let requests = if tag != "\"snapshot\"" {
                    1
                } else if status == 200 {
                    3
                } else {
                    2
                };
                for step in 0..requests {
                    let (mut stream, _) = listener.accept().unwrap();
                    let mut reader = BufReader::new(&mut stream);
                    let mut line = String::new();
                    reader.read_line(&mut line).unwrap();
                    let method = if step == 1 { "POST" } else { "GET" };
                    assert!(line.starts_with(&format!("{method} /localapi/v0/serve-config ")));
                    let mut length = 0;
                    let mut conditional = false;
                    loop {
                        line.clear();
                        assert_ne!(reader.read_line(&mut line).unwrap(), 0);
                        if line == "\r\n" {
                            break;
                        }
                        let (name, value) = line.trim().split_once(':').unwrap();
                        if name.eq_ignore_ascii_case("if-match") {
                            assert_eq!(value.trim(), tag);
                            conditional = true;
                        }
                        if name.eq_ignore_ascii_case("content-length") {
                            length = value.trim().parse().unwrap();
                        }
                    }
                    assert_eq!(conditional, step == 1);
                    let mut body = vec![0; length];
                    reader.read_exact(&mut body).unwrap();
                    if step == 1 {
                        assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), json!({}));
                    }
                    let code = if step == 1 { status } else { 200 };
                    let header = if tag.is_empty() {
                        String::new()
                    } else {
                        format!("ETag: {tag}\r\n")
                    };
                    write!(stream, "HTTP/1.1 {code} response\r\n{header}Content-Length: 2\r\nConnection: close\r\n\r\n{{}}").unwrap();
                }
            });
            let result = api
                .config()
                .and_then(|(tag, config)| commit(&api, &tag, &config));
            if failure.is_empty() {
                result.unwrap();
            } else {
                assert!(result.unwrap_err().to_string().contains(failure));
            }
            server.join().unwrap();
        }
    }
}
