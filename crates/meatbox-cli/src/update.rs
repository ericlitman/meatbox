use super::*;
use meatbox_core::RELEASE;
use meatbox_harness::T3HarnessAdapter;
use rusqlite::{Connection, OpenFlags};
use semver::Version;
use service::{used_by_foreign_server, ManagedUnit, Unit};
use std::{
    cmp::Ordering,
    fs,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::Path,
    process::Command,
    time::Instant,
};
use tempfile::{NamedTempFile, TempPath};

const SERVER: &str = "server";
const DATABASE: &str = "meatbox.sqlite3";
const SAVED: &str = "server-update";
const SAVED_PARTIAL: &str = "server-update.partial";
const SAVED_BINARY: &str = "meatbox";
const RESTORED: &str = "server-restored";
const BACKUP: &str = "server-backup";
const FAILED: &str = "server-failed";
const HEALTH_PERIOD: Duration = Duration::from_secs(60);

#[derive(Debug, PartialEq)]
enum Plan {
    Install,
    Current,
    Newer,
}

fn plan(installed: Option<&Version>, release: &Version) -> Plan {
    const REPORTED_BY_EVERY_OLD_RELEASE: Version = Version::new(0, 1, 0);
    let Some(installed) = installed else {
        return Plan::Install;
    };
    match installed.cmp_precedence(release) {
        Ordering::Equal => Plan::Current,
        _ if installed == &REPORTED_BY_EVERY_OLD_RELEASE => Plan::Install,
        Ordering::Less => Plan::Install,
        Ordering::Greater => Plan::Newer,
    }
}

trait ServiceControl {
    fn stop(&self) -> Result<()>;
    fn start(&self) -> Result<()>;
    fn healthy(&self) -> Result<()>;
}

struct Managed<'a> {
    client: &'a Client,
    unit: Unit,
    account_id: String,
    key: String,
    public_url: String,
}

impl ServiceControl for Managed<'_> {
    fn stop(&self) -> Result<()> {
        self.unit.stop()
    }

    fn start(&self) -> Result<()> {
        self.unit.start_service()
    }

    fn healthy(&self) -> Result<()> {
        let deadline = Instant::now() + HEALTH_PERIOD;
        loop {
            let identity =
                self.client
                    .verify_backend(&self.account_id, &self.key, &self.public_url);
            if identity.is_ok() || Instant::now() >= deadline {
                return identity;
            }
            thread::sleep(Duration::from_millis(500));
        }
    }
}

fn public_url(state: &Path) -> Result<String> {
    let live = state.join(SERVER).join(DATABASE);
    let database = if live.exists() {
        live
    } else {
        state.join(SAVED).join(DATABASE)
    };
    Ok(
        Connection::open_with_flags(database, OpenFlags::SQLITE_OPEN_READ_ONLY)?.query_row(
            "SELECT public_url FROM accounts",
            [],
            |row| row.get(0),
        )?,
    )
}

fn installed(binary: &Path) -> Result<Option<Version>> {
    if !binary.try_exists()? {
        return Ok(None);
    }
    let output = Command::new(binary).arg("--version").output()?;
    let version = std::str::from_utf8(&output.stdout)?
        .trim()
        .strip_prefix("meatbox ")
        .filter(|_| output.status.success())
        .ok_or("the installed Meatbox does not report its version")?;
    Ok(Some(Version::parse(version)?))
}

fn stage(source: &Path, binary: &Path) -> Result<TempPath> {
    let parent = binary.parent().ok_or("invalid executable path")?;
    let mut staged = NamedTempFile::new_in(parent)?;
    io::copy(&mut fs::File::open(source)?, &mut staged)?;
    staged
        .as_file()
        .set_permissions(fs::Permissions::from_mode(0o755))?;
    staged.as_file().sync_all()?;
    Ok(staged.into_temp_path())
}

fn sync_dir(dir: &Path) -> io::Result<()> {
    fs::File::open(dir)?.sync_all()
}

fn install(staged: TempPath, binary: &Path) -> Result<()> {
    staged.persist(binary)?;
    Ok(sync_dir(binary.parent().ok_or("invalid executable path")?)?)
}

fn clear(dir: &Path) -> io::Result<()> {
    match fs::remove_dir_all(dir) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

fn copy(from: &Path, to: &Path) -> io::Result<()> {
    fs::copy(from, to)?;
    fs::File::open(to)?.sync_all()
}

fn link_tree(from: &Path, to: &Path) -> io::Result<()> {
    fs::DirBuilder::new().mode(0o700).create(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let target = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            link_tree(&entry.path(), &target)?;
        } else {
            fs::hard_link(entry.path(), target)?;
        }
    }
    sync_dir(to)
}

fn copy_data(from: &Path, to: &Path) -> Result<()> {
    clear(to)?;
    fs::DirBuilder::new().mode(0o700).create(to)?;
    copy(&from.join(DATABASE), &to.join(DATABASE))?;
    for suffix in ["-wal", "-shm"] {
        let name = format!("{DATABASE}{suffix}");
        if from.join(&name).try_exists()? {
            copy(&from.join(&name), &to.join(&name))?;
        }
    }
    link_tree(&from.join("blobs"), &to.join("blobs"))?;
    Ok(sync_dir(to)?)
}

struct ServerUpdate<'a, S> {
    service: &'a S,
    state: &'a Path,
    binary: &'a Path,
}

impl<S: ServiceControl> ServerUpdate<'_, S> {
    fn lock(&self) -> Result<fs::File> {
        let lock = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(self.state.join(SERVER).join("meatbox.lock"))?;
        lock.lock()?;
        Ok(lock)
    }

    fn run(&self) -> Result<()> {
        self.service.start()?;
        self.service.healthy()
    }

    fn save(&self) -> Result<()> {
        self.service.stop()?;
        let _exited = self.lock()?;
        let partial = self.state.join(SAVED_PARTIAL);
        copy_data(&self.state.join(SERVER), &partial)?;
        copy(self.binary, &partial.join(SAVED_BINARY))?;
        sync_dir(&partial)?;
        fs::rename(partial, self.state.join(SAVED))?;
        Ok(sync_dir(self.state)?)
    }

    fn finalize(&self) -> Result<()> {
        clear(&self.state.join(BACKUP))?;
        fs::rename(self.state.join(SAVED), self.state.join(BACKUP))?;
        Ok(sync_dir(self.state)?)
    }

    fn restore(&self) -> Result<()> {
        let saved = self.state.join(SAVED);
        let server = self.state.join(SERVER);
        let restored = self.state.join(RESTORED);
        let failed = self.state.join(FAILED);
        self.service.stop()?;
        copy_data(&saved, &restored)?;
        if server.try_exists()? {
            let _exited = self.lock()?;
            clear(&failed)?;
            fs::rename(&server, failed)?;
        }
        fs::rename(restored, server)?;
        sync_dir(self.state)?;
        install(stage(&saved.join(SAVED_BINARY), self.binary)?, self.binary)?;
        self.run()?;
        Ok(clear(&saved)?)
    }

    fn roll_back(&self, cause: ServiceError) -> ServiceError {
        match self.restore() {
            Ok(()) => format!(
                "Meatbox {RELEASE} did not start ({cause}); the previous version is running again"
            )
            .into(),
            Err(error) => format!(
                "Meatbox {RELEASE} did not start ({cause}); restoring the previous version failed: {error}"
            )
            .into(),
        }
    }

    fn recover(&self) -> Result<()> {
        if !self.state.join(SAVED).try_exists()? {
            return Ok(());
        }
        let running = if self.state.join(SERVER).try_exists()? {
            self.run()
        } else {
            Err("its data was not restored".into())
        };
        match running {
            Ok(()) => self.finalize(),
            Err(cause) => Err(self.roll_back(cause)),
        }
    }

    fn switch(&self, staged: TempPath, in_use: impl FnOnce() -> Result<bool>) -> Result<bool> {
        clear(&self.state.join(FAILED))?;
        clear(&self.state.join(SAVED_PARTIAL))?;
        if let Err(error) = self.save() {
            clear(&self.state.join(SAVED_PARTIAL))?;
            self.service.start()?;
            return Err(error);
        }
        match in_use() {
            Ok(false) => {}
            kept => {
                self.service.start()?;
                clear(&self.state.join(SAVED))?;
                sync_dir(self.state)?;
                self.service.healthy()?;
                return kept.map(|_| false);
            }
        }
        match install(staged, self.binary).and_then(|()| self.run()) {
            Ok(()) => self.finalize().map(|()| true),
            Err(cause) => Err(self.roll_back(cause)),
        }
    }
}

fn refresh_skill(binary: &Path) -> Result<()> {
    if !T3HarnessAdapter::installation().is_some_and(|path| path.exists()) {
        return Ok(());
    }
    if !Command::new(binary)
        .arg("install")
        .output()?
        .status
        .success()
    {
        return Err("the Meatbox skill could not be updated".into());
    }
    Ok(())
}

pub fn run(client: &Client, state: &Path, binary: &Path) -> Result<Value> {
    let parent = binary.parent().ok_or("invalid executable path")?;
    let name = binary.file_name().ok_or("invalid executable path")?;
    let exe = match binary.canonicalize() {
        Err(e) if e.kind() == io::ErrorKind::NotFound => parent.canonicalize()?.join(name),
        exe => exe?,
    };
    let managed = match Unit::managed(state, &exe)? {
        Some(ManagedUnit {
            unit,
            account_id,
            key,
        }) => Some(Managed {
            client,
            unit,
            account_id,
            key,
            public_url: public_url(state)?,
        }),
        None => None,
    };
    let server = managed.as_ref().map(|service| ServerUpdate {
        service,
        state,
        binary: &exe,
    });
    if let Some(server) = &server {
        server.recover()?;
    }
    let release = Version::parse(RELEASE)?;
    let installed = installed(binary)?;
    let report = |outcome: &str, release: &Version| {
        let mut report = json!({"outcome":outcome,"release":release.to_string()});
        if let Some(managed) = &managed {
            report["accountId"] = json!(managed.account_id);
        }
        report
    };
    let outcome = match (plan(installed.as_ref(), &release), &installed) {
        (Plan::Newer, Some(installed)) => return Ok(report("newer", installed)),
        (Plan::Install, None) if server.is_some() => {
            return Err("the executable of this host's Meatbox server is missing".into())
        }
        (Plan::Install, installed) => {
            let staged = stage(&env::current_exe()?, &exe)?;
            let unit = managed.as_ref().map(|managed| &managed.unit);
            let own_command = unit.map(|_| {
                format!(
                    "{} --state-dir {} serve --bind {DEFAULT_BIND_ADDR}",
                    exe.display(),
                    state.display()
                )
            });
            let in_use = || match installed {
                Some(_) => used_by_foreign_server(&exe, unit, own_command.as_deref()),
                None => Ok(false),
            };
            let replaced = !in_use()?
                && match &server {
                    Some(server) => server.switch(staged, in_use)?,
                    None => install(staged, &exe).map(|()| true)?,
                };
            if let (false, Some(installed)) = (replaced, installed) {
                eprintln!(
                    "Another Meatbox server on this host uses {}.",
                    exe.display()
                );
                return Ok(report("unmanaged", installed));
            }
            "updated"
        }
        _ => "current",
    };
    refresh_skill(binary)?;
    Ok(report(outcome, &release))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;

    #[test]
    fn plans_by_release_and_never_downgrades() {
        for (installed, release, expected) in [
            (None, "0.3.0", Plan::Install),
            (Some("0.1.0"), "0.3.0", Plan::Install),
            (Some("0.1.0"), "0.1.0-pre.1", Plan::Install),
            (Some("0.1.0"), "0.1.0", Plan::Current),
            (Some("0.3.0"), "0.3.0", Plan::Current),
            (Some("0.4.0"), "0.3.0", Plan::Newer),
            (Some("0.3.0-pre.1"), "0.3.0", Plan::Install),
            (Some("0.3.0"), "0.3.0-pre.2", Plan::Newer),
            (Some("0.3.0+abc"), "0.3.0+xyz", Plan::Current),
        ] {
            let version = installed.map(|v| Version::parse(v).unwrap());
            let outcome = plan(version.as_ref(), &Version::parse(release).unwrap());
            assert_eq!(outcome, expected, "{installed:?} {release}");
        }
    }

    struct Host {
        dir: tempfile::TempDir,
    }

    impl Host {
        fn new() -> Self {
            let host = Self {
                dir: tempfile::tempdir().unwrap(),
            };
            fs::create_dir_all(host.path("server/blobs/acct/ab")).unwrap();
            host.write("server/meatbox.sqlite3", "cards");
            host.write("server/blobs/acct/ab/abcd", "image");
            host.write("bin", "old");
            host
        }

        fn path(&self, name: &str) -> PathBuf {
            self.dir.path().join(name)
        }

        fn read(&self, name: &str) -> String {
            fs::read_to_string(self.path(name)).unwrap()
        }

        fn write(&self, name: &str, text: &str) {
            fs::write(self.path(name), text).unwrap();
        }

        fn update<T>(&self, action: impl FnOnce(&ServerUpdate<Self>) -> T) -> T {
            action(&ServerUpdate {
                service: self,
                state: self.dir.path(),
                binary: &self.path("bin"),
            })
        }

        fn switch(&self, program: &str) -> Result<bool> {
            self.switch_unless(program, || Ok(false))
        }

        fn switch_unless(
            &self,
            program: &str,
            in_use: impl FnOnce() -> Result<bool>,
        ) -> Result<bool> {
            self.write("release", program);
            let staged = stage(&self.path("release"), &self.path("bin")).unwrap();
            self.update(|update| update.switch(staged, in_use))
        }
    }

    impl ServiceControl for Host {
        fn stop(&self) -> Result<()> {
            Ok(())
        }

        fn start(&self) -> Result<()> {
            let program = self.read("bin");
            if program == "unstartable" {
                return Err("no start".into());
            }
            let data = self.read("server/meatbox.sqlite3");
            self.write("server/meatbox.sqlite3", &format!("{data}+{program}"));
            Ok(())
        }

        fn healthy(&self) -> Result<()> {
            if self.read("bin") == "broken" {
                return Err("no answer".into());
            }
            Ok(())
        }
    }

    #[test]
    fn a_healthy_switch_keeps_new_data_and_a_backup() {
        let host = Host::new();
        host.switch("new").unwrap();
        assert_eq!(host.read("bin"), "new");
        assert_eq!(host.read("server/meatbox.sqlite3"), "cards+new");
        assert_eq!(host.read("server-backup/meatbox.sqlite3"), "cards");
        assert_eq!(host.read("server-backup/meatbox"), "old");
        let inode = |name: &str| host.path(name).metadata().unwrap().ino();
        assert_eq!(
            inode("server-backup/blobs/acct/ab/abcd"),
            inode("server/blobs/acct/ab/abcd")
        );
        assert!(!host.path(SAVED).exists());
    }

    #[test]
    fn a_program_in_use_or_unknown_before_the_install_is_kept() {
        for (program, recheck, outcome) in [
            ("old", Ok(true), Ok(false)),
            ("old", Err("unknown"), Err("unknown".to_owned())),
            ("broken", Ok(true), Err("no answer".to_owned())),
        ] {
            let host = Host::new();
            host.write("bin", program);
            let inode = host.path("bin").metadata().unwrap().ino();
            let result = host.switch_unless("new", || {
                assert!(host.path(SAVED).exists());
                assert_eq!(host.read("bin"), program);
                recheck.map_err(Into::into)
            });
            assert_eq!(result.map_err(|e| e.to_string()), outcome);
            assert_eq!(host.read("bin"), program);
            assert_eq!(host.path("bin").metadata().unwrap().ino(), inode);
            assert_eq!(
                host.read("server/meatbox.sqlite3"),
                format!("cards+{program}")
            );
            assert!(!host.path(SAVED).exists());
            assert!(!host.path(BACKUP).exists());
        }
    }

    #[test]
    fn failed_starts_restore_the_previous_binary_and_data_each_time() {
        let host = Host::new();
        for (program, before, failed) in [
            ("broken", "cards", "cards+broken"),
            ("broken", "cards+old", "cards+old+broken"),
            ("unstartable", "cards+old+old", "cards+old+old"),
        ] {
            assert_eq!(host.read("server/meatbox.sqlite3"), before);
            let error = host.switch(program).unwrap_err().to_string();
            assert!(
                error.contains("previous version is running again"),
                "{error}"
            );
            assert_eq!(host.read("bin"), "old");
            assert_eq!(host.read("server/meatbox.sqlite3"), format!("{before}+old"));
            assert_eq!(host.read("server/blobs/acct/ab/abcd"), "image");
            assert_eq!(host.read("server-failed/meatbox.sqlite3"), failed);
            assert!(!host.path(SAVED).exists());
        }
    }

    #[test]
    fn an_interrupted_update_is_finished_unless_the_server_stays_unhealthy() {
        for (program, moved, healthy) in [
            ("new", false, true),
            ("broken", false, false),
            ("new", true, false),
        ] {
            let host = Host::new();
            host.update(|update| update.save()).unwrap();
            host.write("bin", program);
            host.write("server/meatbox.sqlite3", "cards+later");
            if moved {
                fs::rename(host.path(SERVER), host.path(FAILED)).unwrap();
            }
            assert_eq!(host.update(|update| update.recover()).is_ok(), healthy);
            let (binary, data) = if healthy {
                ("new", "cards+later+new")
            } else {
                ("old", "cards+old")
            };
            assert_eq!(host.read("bin"), binary);
            assert_eq!(host.read("server/meatbox.sqlite3"), data);
            assert_eq!(host.path(BACKUP).exists(), healthy);
            assert_eq!(host.path(FAILED).exists(), !healthy);
            assert!(!host.path(SAVED).exists());
        }
    }
}
