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

pub struct ManagedUnit {
    pub unit: Unit,
    pub account_id: String,
    pub key: String,
}

#[cfg(target_os = "macos")]
const HOME_SERVICE_DIRS: &[&str] = &["Library/LaunchAgents"];
#[cfg(target_os = "macos")]
const HOST_SERVICE_DIRS: &[&str] = &["Library/LaunchAgents", "Library/LaunchDaemons"];
#[cfg(not(target_os = "macos"))]
const HOME_SERVICE_DIRS: &[&str] = &[".config/systemd/user", ".local/share/systemd/user"];
#[cfg(not(target_os = "macos"))]
const HOST_SERVICE_DIRS: &[&str] = &[
    "etc/systemd/user",
    "etc/systemd/system",
    "usr/local/lib/systemd/user",
    "usr/local/lib/systemd/system",
    "usr/lib/systemd/user",
    "usr/lib/systemd/system",
    "lib/systemd/user",
    "lib/systemd/system",
    "run/systemd/user",
    "run/systemd/system",
];

type FileId = (u64, u64);

fn file_id(meta: &fs::Metadata) -> FileId {
    (meta.dev(), meta.ino())
}

fn names_program(text: &str, exe: &Path) -> bool {
    let (Some(path), Ok(program)) = (exe.to_str(), exe.metadata()) else {
        return false;
    };
    let same_file = |word: &str| {
        let path = Path::new(word.trim_start_matches(['-', '@', ':', '+', '!', '|']));
        path.is_absolute()
            && path
                .metadata()
                .is_ok_and(|meta| file_id(&meta) == file_id(&program))
    };
    let quoted = ['"', '\'', '<', '>', '\n'];
    text.contains(path)
        || text.split(quoted).any(same_file)
        || text
            .split(|c: char| c.is_whitespace() || c == '=' || quoted.contains(&c))
            .any(same_file)
}

fn expand_home(text: &str, home: &str) -> String {
    text.replace("%h", home)
        .replace("${HOME}", home)
        .replace("$HOME", home)
        .split_inclusive(|c: char| c.is_whitespace() || "=\"'>-@:+!|".contains(c))
        .map(|word| match word.strip_prefix("~/") {
            Some(rest) => format!("{home}/{rest}"),
            None => word.to_owned(),
        })
        .collect()
}

fn service_text(path: &Path) -> Result<String> {
    let mut content = fs::read(path)?;
    if cfg!(target_os = "macos") && content.starts_with(b"bplist00") {
        let output = Command::new("/usr/bin/plutil")
            .args(["-convert", "xml1", "-o", "-"])
            .arg(path)
            .output()?;
        if !output.status.success() {
            return Err("plutil could not read it".into());
        }
        content = output.stdout;
    }
    Ok(String::from_utf8_lossy(&content).into_owned())
}

fn service_file_names(
    dir: &Path,
    named_meatbox: bool,
    ours: Option<FileId>,
    names: &dyn Fn(&str) -> bool,
) -> bool {
    let Ok(mut entries) = fs::read_dir(dir) else {
        return named_meatbox;
    };
    entries.any(|entry| {
        let Ok(entry) = entry else {
            return named_meatbox;
        };
        let path = entry.path();
        let file_name = entry.file_name().to_string_lossy().to_lowercase();
        let named = named_meatbox || file_name.contains("meatbox");
        if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            return service_file_names(&path, named, ours, names);
        }
        match path.metadata() {
            Err(e) => named && e.kind() != io::ErrorKind::NotFound,
            Ok(meta) if !meta.is_file() || ours == Some(file_id(&meta)) => false,
            Ok(_) => service_text(&path).map_or(named, |text| names(&text)),
        }
    })
}

fn any_service_names(
    home: &Path,
    root: &Path,
    ours: Option<FileId>,
    names: &dyn Fn(&str) -> bool,
) -> bool {
    let home_dirs = HOME_SERVICE_DIRS.iter().map(|dir| home.join(dir));
    let host_dirs = HOST_SERVICE_DIRS.iter().map(|dir| root.join(dir));
    home_dirs
        .chain(host_dirs)
        .any(|dir| service_file_names(&dir, false, ours, names))
}

struct Process {
    command: String,
    runs_program: Option<bool>,
}

impl Process {
    fn is_foreign_server(
        &self,
        own_command: Option<&str>,
        program: &str,
        names: &dyn Fn(&str) -> bool,
    ) -> bool {
        let mut words = self.command.split_whitespace();
        let hidden_program = self.runs_program.is_none()
            && words.clone().next().map(Path::new).is_some_and(|path| {
                !path.is_absolute() && path.file_name() == Some(program.as_ref())
            });
        words.any(|word| word == "serve")
            && own_command != Some(&self.command)
            && (self.runs_program == Some(true) || hidden_program || names(&self.command))
    }
}

#[cfg(target_os = "macos")]
fn processes(exe: &Path) -> Result<Vec<Process>> {
    let users = Command::new("/usr/sbin/lsof")
        .args(["-t", "-a", "-d", "txt", "--"])
        .arg(exe)
        .output()?;
    let none = users.status.code() == Some(1) && users.stdout.is_empty() && users.stderr.is_empty();
    let list = Command::new("/bin/ps")
        .args(["-axww", "-o", "pid=,uid=,args="])
        .output()?;
    if !users.status.success() && !none || !list.status.success() {
        return Err("could not list the programs that run on this Mac".into());
    }
    let users = String::from_utf8(users.stdout)?;
    let list = String::from_utf8_lossy(&list.stdout);
    let rows: Vec<_> = list
        .lines()
        .filter_map(|line| {
            let (pid, rest) = line.trim_start().split_once(' ')?;
            let (uid, command) = rest.trim_start().split_once(' ')?;
            Some((pid, uid, command.trim()))
        })
        .collect();
    let own_pid = std::process::id().to_string();
    let own_uid = rows
        .iter()
        .find(|(pid, ..)| *pid == own_pid)
        .map(|(_, uid, _)| *uid);
    Ok(rows
        .iter()
        .map(|(pid, uid, command)| {
            let runs = users.lines().any(|user| user == *pid);
            let readable = runs || own_uid == Some("0") || own_uid == Some(*uid);
            Process {
                command: (*command).to_owned(),
                runs_program: readable.then_some(runs),
            }
        })
        .collect())
}

#[cfg(not(target_os = "macos"))]
fn processes(exe: &Path) -> Result<Vec<Process>> {
    let program = file_id(&exe.metadata()?);
    let mut found = Vec::new();
    for entry in fs::read_dir("/proc")? {
        let dir = entry?.path();
        let Ok(command) = fs::read(dir.join("cmdline")) else {
            continue;
        };
        let command = String::from_utf8_lossy(&command).replace('\0', " ");
        let runs_program = match dir.join("exe").metadata() {
            Err(e) if e.kind() == io::ErrorKind::PermissionDenied => None,
            meta => Some(meta.is_ok_and(|meta| file_id(&meta) == program)),
        };
        found.push(Process {
            command: command.trim().to_owned(),
            runs_program,
        });
    }
    Ok(found)
}

pub fn used_by_foreign_server(
    exe: &Path,
    ours: Option<&Unit>,
    own_command: Option<&str>,
) -> Result<bool> {
    let home = PathBuf::from(env::var_os("HOME").ok_or("missing HOME")?).canonicalize()?;
    let home_text = home.to_str().ok_or("invalid HOME")?;
    let in_service = |text: &str| names_program(&expand_home(text, home_text), exe);
    let in_command = |text: &str| names_program(text, exe);
    let ours = match ours {
        Some(unit) => Some(file_id(&unit.path.metadata()?)),
        None => None,
    };
    if any_service_names(&home, Path::new("/"), ours, &in_service) {
        return Ok(true);
    }
    let program = exe
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or("invalid executable path")?;
    Ok(processes(exe)?
        .iter()
        .any(|process| process.is_foreign_server(own_command, program, &in_command)))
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

    pub fn managed(state: &Path, exe: &Path) -> Result<Option<ManagedUnit>> {
        use io::ErrorKind::{NotFound, PermissionDenied};
        let home = PathBuf::from(env::var_os("HOME").ok_or("missing HOME")?);
        let uid = home.metadata()?.uid();
        let path = unit_path(&home);
        let meta = match path.symlink_metadata() {
            Err(e) if [NotFound, PermissionDenied].contains(&e.kind()) => return Ok(None),
            meta => meta?,
        };
        let managed = || -> Option<ManagedUnit> {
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
            Some(ManagedUnit {
                account_id: saved["claim"]["accountId"].as_str()?.to_owned(),
                key: saved["claim"]["publicKeyEd25519"].as_str()?.to_owned(),
                unit: Self {
                    path: path.clone(),
                    content,
                    uid,
                },
            })
        };
        Ok(managed())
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_another_server_on_the_same_program_is_foreign() {
        let own = "/bin/meatbox --state-dir /state serve --bind 127.0.0.1:7420";
        for (command, runs_program, foreign) in [
            (own, Some(true), false),
            (
                "/bin/meatbox --state-dir /other serve --bind 127.0.0.1:7420",
                Some(true),
                true,
            ),
            ("./tool serve --data-dir /other", Some(true), true),
            ("/bin/sh /bin/meatbox serve", Some(false), true),
            ("/opt/meatbox serve", Some(false), false),
            ("/bin/meatbox wait req_1", Some(true), false),
            ("meatbox serve", None, true),
            ("./meatbox serve", None, true),
            ("./other serve", None, false),
            ("meatbox serve", Some(false), false),
            ("/opt/meatbox serve", None, false),
        ] {
            let process = Process {
                command: command.into(),
                runs_program,
            };
            let names = |text: &str| text.contains("/bin/meatbox");
            assert_eq!(
                process.is_foreign_server(Some(own), "meatbox", &names),
                foreign,
                "{command}"
            );
        }
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn a_unit_in_a_vendor_or_runtime_folder_protects_the_program_it_names() {
        for dir in [
            "usr/lib/systemd/user",
            "usr/lib/systemd/system",
            "lib/systemd/user",
            "lib/systemd/system",
            "run/systemd/user",
            "run/systemd/system",
        ] {
            let root = tempfile::tempdir().unwrap();
            let dir = root.path().join(dir);
            fs::create_dir_all(&dir).unwrap();
            for (program, named) in [("/opt/meatbox", true), ("/opt/unrelated", false)] {
                let unit = format!("[Service]\nExecStart={program} serve\n");
                fs::write(dir.join("other.service"), unit).unwrap();
                let names = |text: &str| text.contains("/opt/meatbox");
                assert_eq!(
                    any_service_names(&root.path().join("home"), root.path(), None, &names),
                    named,
                    "{} {program}",
                    dir.display()
                );
            }
        }
    }
}
