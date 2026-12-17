use super::*;
use meatbox_server::bootstrap::{conflict, Bootstrap};
use std::{io::Write, net::TcpListener, path::Path};
use tempfile::NamedTempFile;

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

fn stage(dir: &Path, data: &[u8]) -> io::Result<NamedTempFile> {
    let mut file = NamedTempFile::new_in(dir)?;
    file.write_all(data)?;
    file.as_file().sync_all()?;
    Ok(file)
}

fn promote(file: NamedTempFile, path: PathBuf) -> io::Result<bool> {
    match file.persist_noclobber(path) {
        Ok(_) => Ok(true),
        Err(e) if e.error.kind() == io::ErrorKind::AlreadyExists => Ok(false),
        Err(e) => Err(e.error),
    }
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
        let (data, pending) = match Bootstrap::prepare(dir, public_url, listener.local_addr()?) {
            Err(e) if conflict(&e) => return Ok(external),
            result => result?,
        };
        let Some(pending) = pending else {
            return Ok(data);
        };
        println!("{data}");
        io::stdout().flush()?;
        let mut line = String::new();
        io::stdin().read_line(&mut line)?;
        let reply = serde_json::from_str(&line)?;
        let confirmation = field(&reply, "confirmProposalId")?;
        let (hash, dir) = client::account_dir(&state, field(&data, "accountId")?)?;
        let (mut receipt, (profile, active)) = pending.commit(confirmation, |profile| {
            Ok((
                stage(&dir, &serde_json::to_vec(&profile)?)?,
                stage(&state, hash.as_bytes())?,
            ))
        })?;
        let written = promote(profile, dir.join("profile.json"))?;
        if written {
            promote(active, state.join("active"))?;
        }
        receipt["cliProfileWritten"] = json!(written);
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
        if invalid || port == 0 {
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
