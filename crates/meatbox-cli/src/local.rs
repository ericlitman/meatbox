use super::*;
use meatbox_server::bootstrap::{conflict, Bootstrap};
use std::{io::Write, net::TcpListener, os::unix::fs::OpenOptionsExt, path::Path};

#[derive(Subcommand)]
pub enum Local {
    Initialize {
        #[arg(long, default_value=DEFAULT_BIND_ADDR,value_parser=parse_bind_addr)]
        bind: SocketAddr,
        #[arg(long)]
        data_dir: Option<PathBuf>,
        #[arg(long)]
        public_url: Option<String>,
    },
}

fn stage(path: &Path, data: &[u8]) -> io::Result<()> {
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(data)?;
    file.sync_all()
}

fn promote(staged: &Path, path: &Path) -> io::Result<bool> {
    match std::fs::hard_link(staged, path) {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
            Ok(std::fs::read(path)? == std::fs::read(staged)?)
        }
        Err(e) => Err(e),
    }
}

fn finish(dir: &Path, state: &Path) -> io::Result<Option<bool>> {
    let profile = dir.join("profile.json.pending");
    let active = dir.join("active.pending");
    if !profile.exists() {
        return Ok(None);
    }
    let written = promote(&profile, &dir.join("profile.json"))?;
    if written && active.exists() {
        promote(&active, &state.join("active"))?;
    }
    if active.exists() {
        std::fs::remove_file(active)?;
    }
    std::fs::remove_file(profile)?;
    Ok(Some(written))
}

impl Local {
    pub fn initialize(self, state: PathBuf) -> Result<Value> {
        let Self::Initialize {
            bind,
            data_dir,
            public_url,
        } = self;
        let external = json!({"status":"external_listener"});
        let listener = match TcpListener::bind(bind) {
            Ok(listener) => listener,
            Err(e) if e.kind() == io::ErrorKind::AddrInUse => return Ok(external),
            Err(e) => return Err(e.into()),
        };
        let dir = data_dir.unwrap_or_else(|| state.join("server"));
        let addr = listener.local_addr()?;
        let (mut data, pending) = match Bootstrap::prepare(dir, public_url, addr) {
            Err(e) if conflict(&e) => return Ok(external),
            result => result?,
        };
        let (hash, dir) = client::account_dir(&state, field(&data, "accountId")?)?;
        let Some(pending) = pending else {
            if let Some(written) = finish(&dir, &state)? {
                data["cliProfileWritten"] = json!(written);
            }
            return Ok(data);
        };
        println!("{data}");
        io::stdout().flush()?;
        let mut line = String::new();
        io::stdin().read_line(&mut line)?;
        let reply = serde_json::from_str(&line)?;
        let confirmation = field(&reply, "confirmProposalId")?;
        let (mut receipt, ()) = pending.commit(confirmation, |profile| {
            let profile = serde_json::to_vec(&profile)?;
            stage(&dir.join("profile.json.pending"), &profile)?;
            stage(&dir.join("active.pending"), hash.as_bytes())
        })?;
        receipt["cliProfileWritten"] = json!(finish(&dir, &state)? == Some(true));
        Ok(receipt)
    }
}

pub struct Advertisement(std::process::Child);

impl Advertisement {
    pub fn start(endpoint: &str) -> Option<Self> {
        let url = url::Url::parse(endpoint).ok()?;
        let host = url.host_str()?.trim_end_matches('.');
        let invalid = match url.host()? {
            url::Host::Domain(_) => host == "localhost" || host.ends_with(".localhost"),
            url::Host::Ipv4(ip) => {
                ip.is_loopback() || ip.is_unspecified() || ip.is_multicast() || ip.is_broadcast()
            }
            url::Host::Ipv6(ip) => {
                ip.is_loopback()
                    || ip.is_unspecified()
                    || ip.is_multicast()
                    || ip
                        .to_ipv4_mapped()
                        .is_some_and(|v| v.is_loopback() || v.is_unspecified())
            }
        };
        let port = url.port_or_known_default()?;
        if invalid || port == 0 || url.scheme() != "https" {
            return None;
        }
        std::process::Command::new("/usr/bin/dns-sd")
            .args([
                "-R",
                "Meatbox",
                "_meatbox._tcp",
                "local.",
                &port.to_string(),
                &format!("url={endpoint}"),
            ])
            .stdout(std::process::Stdio::null())
            .spawn()
            .ok()
            .map(Self)
    }
}

impl Drop for Advertisement {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
