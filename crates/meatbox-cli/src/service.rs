use super::*;
use std::{
    fs,
    os::unix::fs::MetadataExt,
    path::Path,
    process::{Command, Stdio},
};

pub struct Unit {
    path: PathBuf,
    content: String,
    uid: u32,
}

pub enum Ownership {
    Ours {
        unit: Unit,
        account_id: String,
        key: String,
    },
    NotOurs,
    None,
}

fn unit_path(home: &Path) -> PathBuf {
    home.join(if cfg!(target_os = "macos") {
        "Library/LaunchAgents/org.meatbox.server.plist"
    } else {
        ".config/systemd/user/meatbox.service"
    })
}

fn run(program: &str, args: &[&str]) -> Result<()> {
    let output = Command::new(program).args(args).output()?;
    if !output.status.success() {
        return Err(format!("{program} could not control the Meatbox user service").into());
    }
    Ok(())
}

pub fn pipe(command: &mut Command, input: &str) -> Result<()> {
    use io::Write;
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    child
        .stdin
        .take()
        .ok_or("missing stdin")?
        .write_all(input.as_bytes())?;
    if !child.wait()?.success() {
        return Err("could not save the T3 grant in this host's secret store".into());
    }
    Ok(())
}

impl Unit {
    pub fn prepare(state: &Path) -> Result<Self> {
        let home = PathBuf::from(env::var_os("HOME").ok_or("missing HOME")?);
        let binary = env::current_exe()?.canonicalize()?;
        let uid = home.metadata()?.uid();
        if !home.is_absolute()
            || binary.metadata()?.uid() != uid
            || binary.metadata()?.mode() & 0o022 != 0
            || state.metadata()?.uid() != uid
            || state.metadata()?.mode() & 0o077 != 0
        {
            return Err("use a private state directory and an owned executable".into());
        }
        let exe = binary.to_str().ok_or("invalid executable")?;
        let dir = state.to_str().ok_or("invalid state path")?;
        for path in [exe, dir] {
            if path.contains(['\n', '\r', '"', '\\', '%', '$', '<', '>', '&']) {
                return Err("unsupported service path".into());
            }
        }
        let path = unit_path(&home);
        let content = if cfg!(target_os = "macos") {
            format!(
                r#"<plist version="1.0"><dict>
<key>Label</key><string>org.meatbox.server</string>
<key>ProgramArguments</key><array><string>{exe}</string><string>--state-dir</string>
<string>{dir}</string><string>serve</string><string>--bind</string><string>{DEFAULT_BIND_ADDR}</string></array>
<key>KeepAlive</key><true/></dict></plist>"#
            )
        } else {
            format!(
                r#"[Unit]
Description=Meatbox
[Service]
ExecStart="{exe}" --state-dir "{dir}" serve --bind {DEFAULT_BIND_ADDR}
Restart=on-failure
[Install]
WantedBy=default.target
"#
            )
        };
        if let Ok(meta) = path.symlink_metadata() {
            if !meta.is_file()
                || meta.uid() != uid
                || fs::read_to_string(&path)? != content
                || fs::read_to_string(state.join("service-receipt"))? != content
            {
                return Err("existing service is not owned by this installation".into());
            }
        }
        Ok(Self { path, content, uid })
    }

    pub fn classify(state: &Path, exe: &Path) -> Result<Ownership> {
        let home = PathBuf::from(env::var_os("HOME").ok_or("missing HOME")?);
        let uid = home.metadata()?.uid();
        let path = unit_path(&home);
        let meta = match path.symlink_metadata() {
            Ok(meta) => meta,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                let data = state.join("server/meatbox.sqlite3");
                return Ok(if data.try_exists()? {
                    Ownership::NotOurs
                } else {
                    Ownership::None
                });
            }
            Err(e) => return Err(e.into()),
        };
        let owned = || -> Option<Ownership> {
            if !meta.is_file() || meta.uid() != uid {
                return None;
            }
            let content = fs::read_to_string(&path).ok()?;
            let names = |path: &Path| {
                path.to_str().is_some_and(|path| {
                    content.contains(&if cfg!(target_os = "macos") {
                        format!("<string>{path}</string>")
                    } else {
                        format!("\"{path}\"")
                    })
                })
            };
            if !names(exe)
                || !names(state)
                || fs::read_to_string(state.join("service-receipt")).ok()? != content
            {
                return None;
            }
            let saved: Value =
                serde_json::from_slice(&fs::read(state.join("remote.json")).ok()?).ok()?;
            Some(Ownership::Ours {
                account_id: saved["claim"]["accountId"].as_str()?.to_owned(),
                key: saved["claim"]["publicKeyEd25519"].as_str()?.to_owned(),
                unit: Self {
                    path: path.clone(),
                    content,
                    uid,
                },
            })
        };
        Ok(owned().unwrap_or(Ownership::NotOurs))
    }

    fn target(&self) -> String {
        format!("gui/{}/org.meatbox.server", self.uid)
    }

    fn loaded(&self) -> bool {
        run("launchctl", &["print", &self.target()]).is_ok()
    }

    pub fn stop(&self) -> Result<()> {
        if !cfg!(target_os = "macos") {
            return run("systemctl", &["--user", "stop", "meatbox.service"]);
        }
        while self.loaded() {
            let _ = run("launchctl", &["bootout", &self.target()]);
            thread::sleep(Duration::from_millis(100));
        }
        Ok(())
    }

    pub fn start_service(&self) -> Result<()> {
        if !cfg!(target_os = "macos") {
            let _ = run("systemctl", &["--user", "reset-failed", "meatbox.service"]);
            return run("systemctl", &["--user", "start", "meatbox.service"]);
        }
        if self.loaded() {
            return Ok(());
        }
        self.bootstrap()
    }

    fn bootstrap(&self) -> Result<()> {
        run(
            "launchctl",
            &[
                "bootstrap",
                &format!("gui/{}", self.uid),
                self.path.to_str().ok_or("invalid path")?,
            ],
        )
    }

    pub fn start(&self, state: &Path) -> Result<&'static str> {
        let parent = self.path.parent().ok_or("invalid service path")?;
        fs::create_dir_all(parent)?;
        if !self.path.exists() {
            client::save_file(state, "service-receipt", self.content.as_bytes())?;
            let mut file = tempfile::NamedTempFile::new_in(parent)?;
            use io::Write;
            file.write_all(self.content.as_bytes())?;
            file.as_file().sync_all()?;
            file.persist_noclobber(&self.path)?;
        }
        if cfg!(target_os = "macos") {
            self.bootstrap()?;
        } else {
            run("systemctl", &["--user", "daemon-reload"])?;
            run(
                "systemctl",
                &["--user", "enable", "--now", "meatbox.service"],
            )?;
        }
        self.status()
    }

    pub fn store_t3_grant(&self, state: &Path, grant: &str) -> Result<()> {
        if !self.path.exists() {
            return Err("no Meatbox service here; pipe `meatbox setup t3 --stdout` instead".into());
        }
        let file = tempfile::NamedTempFile::new_in(state)?;
        pipe(
            Command::new("systemd-creds")
                .args(["encrypt", "--user", "--name=meatbox-t3", "-"])
                .arg(file.path()),
            grant,
        )?;
        let load = |path: &Path| format!("LoadCredentialEncrypted=meatbox-t3:{}", path.display());
        run(
            "systemd-run",
            &[
                "--user",
                "--wait",
                "--collect",
                "--quiet",
                "--expand-environment=no",
                "-p",
                &load(file.path()),
                "/bin/sh",
                "-c",
                r#"test -s "$CREDENTIALS_DIRECTORY/meatbox-t3""#,
            ],
        )
        .map_err(|_| "a systemd 258 user service is required; use `meatbox setup t3 --stdout`")?;
        let credential = state.join("t3-grant.cred");
        file.persist(&credential)?;
        let drop_in = self.path.with_extension("service.d");
        fs::create_dir_all(&drop_in)?;
        let content = format!("[Service]\n{}\n", load(&credential));
        client::save_file(&drop_in, "t3-grant.conf", content.as_bytes())?;
        run("systemctl", &["--user", "daemon-reload"])?;
        run("systemctl", &["--user", "restart", "meatbox.service"])?;
        while std::net::TcpStream::connect(DEFAULT_BIND_ADDR).is_err() {
            self.status()?;
            thread::sleep(Duration::from_millis(100));
        }
        Ok(())
    }

    pub fn status(&self) -> Result<&'static str> {
        if cfg!(target_os = "macos") {
            run("launchctl", &["print", &self.target()])?;
            Ok("LaunchAgent loaded. Requires login and an awake Mac.")
        } else {
            run("systemctl", &["--user", "is-active", "meatbox.service"])?;
            Ok("User service active. Requires an awake host and login unless lingering is enabled.")
        }
    }
}
