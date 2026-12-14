use meatbox_core::Transport;
use meatbox_harness::{HarnessAdapter, StandaloneHarnessAdapter};
use std::path::Path;
use std::process::Command;
use std::{env, fs};

fn git(dir: &Path, args: &[&str]) {
    let status = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args([
            "-c",
            "user.name=Meatbox",
            "-c",
            "user.email=meatbox@example.invalid",
        ])
        .args(args)
        .status()
        .unwrap();
    assert!(status.success(), "git {args:?}");
}

fn discover() -> (Option<String>, Option<String>) {
    let context = StandaloneHarnessAdapter::new(
        Some("owner".parse().unwrap()),
        Some(Transport::OutboundConsumer),
        None,
    )
    .discover("acct".parse().unwrap(), None)
    .unwrap();
    (context.repo_remote, context.branch)
}

fn origin(value: &str) -> String {
    format!("[core]\n\trepositoryformatversion = 0\n[remote \"origin\"]\n\turl = {value}\n")
}

#[test]
fn origin_and_branch_come_from_git() {
    env::set_var("GIT_CONFIG_GLOBAL", "/dev/null");
    env::set_var("GIT_CONFIG_NOSYSTEM", "1");
    let nonce = StandaloneHarnessAdapter::default()
        .resolve_identity()
        .unwrap();
    let root = env::temp_dir().join(nonce.as_str());
    fs::create_dir(&root).unwrap();
    git(&root, &["init", "-q", "-b", "main", "repo"]);
    let repo = root.join("repo");
    env::set_current_dir(&repo).unwrap();
    let included = root.join("included.config");
    fs::write(
        &included,
        "[remote \"origin\"]\n\turl = https://example.invalid/included.git\n",
    )
    .unwrap();
    let cases = [
        (
            origin(r#""https://example.invalid/demo.git" # primary"#),
            Some("https://example.invalid/demo.git"),
        ),
        (
            origin("https://example.invalid/demo.git ; note"),
            Some("https://example.invalid/demo.git"),
        ),
        (
            origin(r#""example.invalid:team/a#b;c.git""#),
            Some("example.invalid:team/a#b;c.git"),
        ),
        (origin(r#""https://example.invalid/a#b;c.git""#), None),
        (
            origin("https://example.invalid/demo.git?token=secret"),
            None,
        ),
        (origin(r#""https://example.invalid/demo.git#token""#), None),
        (
            origin("helper::https://example.invalid/demo.git"),
            None,
        ),
        (origin("ext::git-upload-pack"), None),
        (
            origin("ssh://git@[2001:db8::1]/demo.git"),
            Some("ssh://git@[2001:db8::1]/demo.git"),
        ),
        (origin("user:pass@example.invalid:repo.git"), None),
        (origin(r#""https://example.invalid/open.git"#), None),
        (origin("https::https://example.invalid/demo.git"), None),
        (
            origin("https::https://user:tok@example.invalid/demo.git"),
            None,
        ),
        (
            origin(r#""ext::sh -c \"git-upload-pack --token=secret\"""#),
            None,
        ),
        (origin("fd::7"), None),
        (origin("user:secret@example.invalid:team/demo.git"), None),
        (
            origin("example.invalid:team@demo.git"),
            Some("example.invalid:team@demo.git"),
        ),
        (
            origin("example.invalid:team/demo.git"),
            Some("example.invalid:team/demo.git"),
        ),
        (
            origin("git://example.invalid/team/demo.git"),
            Some("git://example.invalid/team/demo.git"),
        ),
        (origin("file:///srv/demo.git"), None),
        (
            origin("https://example.invalid/team@demo.git"),
            Some("https://example.invalid/team@demo.git"),
        ),
        (
            origin("ssh://git@example.invalid/team/demo.git"),
            Some("ssh://git@example.invalid/team/demo.git"),
        ),
        (
            origin("git@example.invalid:team/demo.git"),
            Some("git@example.invalid:team/demo.git"),
        ),
        (origin("https://user:token@example.invalid/demo.git"), None),
        (origin("https://token@example.invalid/demo.git"), None),
        (origin("ssh://git:secret@example.invalid/demo.git"), None),
        (
            origin("https://example.invalid/\\\ndemo.git"),
            Some("https://example.invalid/demo.git"),
        ),
        (
            "[Remote \"origin\"] # note\n\tURL = https://example.invalid/team@demo.git\n".into(),
            Some("https://example.invalid/team@demo.git"),
        ),
        (
            "[remote \"Origin\"]\n\turl = https://example.invalid/demo.git\n".into(),
            None,
        ),
        (
            "[remote \"upstream\"]\n\turl = https://example.invalid/up.git\n".into(),
            None,
        ),
        (
            "[Remote.Origin]\n\turl = https://example.invalid/demo.git\n".into(),
            Some("https://example.invalid/demo.git"),
        ),
        (
            format!("[include]\n\tpath = {}\n", included.display()),
            Some("https://example.invalid/included.git"),
        ),
        (
            "[url \"https://x-access-token:secret@example.invalid/\"]\n\tinsteadOf = https://example.invalid/\n[remote \"origin\"]\n\turl = https://example.invalid/demo.git\n".into(),
            None,
        ),
    ];
    for (config, expected) in cases {
        fs::write(repo.join(".git/config"), &config).unwrap();
        assert_eq!(discover().0.as_deref(), expected, "{config}");
    }

    let demo = "https://example.invalid/demo.git";
    fs::write(repo.join(".git/config"), origin(demo)).unwrap();
    assert_eq!(discover(), (Some(demo.into()), Some("main".into())));

    git(&root, &["init", "-q", "-b", "elsewhere", "other"]);
    fs::write(
        root.join("other/.git/config"),
        origin("https://example.invalid/other.git"),
    )
    .unwrap();
    env::set_var("GIT_DIR", root.join("other/.git"));
    assert_eq!(discover(), (Some(demo.into()), Some("main".into())));
    env::remove_var("GIT_DIR");

    git(&repo, &["commit", "-q", "--allow-empty", "-m", "root"]);
    git(&repo, &["tag", "main"]);
    assert_eq!(discover(), (Some(demo.into()), Some("main".into())));
    git(
        &repo,
        &["worktree", "add", "-q", "-b", "feature", "../linked"],
    );
    let linked = root.join("linked/nested");
    fs::create_dir(&linked).unwrap();
    env::set_current_dir(&linked).unwrap();
    assert_eq!(discover(), (Some(demo.into()), Some("feature".into())));
    git(&linked, &["checkout", "-q", "--detach"]);
    assert_eq!(discover(), (Some(demo.into()), None));
    fs::remove_dir_all(root).unwrap();
}
