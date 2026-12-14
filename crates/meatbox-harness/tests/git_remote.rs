use meatbox_core::Transport;
use meatbox_harness::{HarnessAdapter, StandaloneHarnessAdapter};
use std::fs;

#[test]
fn origin_url_follows_git_config_syntax() {
    let adapter = StandaloneHarnessAdapter::new(
        Some("owner".parse().unwrap()),
        Some(Transport::OutboundConsumer),
        None,
    );
    let nonce = StandaloneHarnessAdapter::default()
        .resolve_identity()
        .unwrap();
    let root = std::env::temp_dir().join(nonce.as_str());
    fs::create_dir(&root).unwrap();
    fs::create_dir(root.join(".git")).unwrap();
    fs::write(root.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
    std::env::set_current_dir(&root).unwrap();
    let origin =
        |value: &str| format!("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = {value}\n");
    let mut cases = vec![
        (
            origin(r#""https://example.invalid/demo.git" # primary"#),
            Some("https://example.invalid/demo.git"),
        ),
        (
            origin("https://example.invalid/demo.git ; note"),
            Some("https://example.invalid/demo.git"),
        ),
        (
            origin(r#""https://example.invalid/a#b;c.git""#),
            Some("https://example.invalid/a#b;c.git"),
        ),
        (
            origin(r#""/srv/re\"po\\x.git""#),
            Some(r#"/srv/re"po\x.git"#),
        ),
        (origin(r#""https://example.invalid/open.git"#), None),
        (origin(r"https://example.invalid/\q.git"), None),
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
    ];
    cases.extend([
        (
            "[Remote \"origin\"] # note\n\tURL = https://example.invalid/team@demo.git\n".into(),
            Some("https://example.invalid/team@demo.git"),
        ),
        (
            "[REMOTE \"origin\"]\n\tUrl = https://example.invalid/demo.git\n".into(),
            Some("https://example.invalid/demo.git"),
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
            "[remote \"origin\"]\n\tfetch = +refs/*\\\nurl = https://example.invalid/evil.git\n\turl = https://example.invalid/demo.git\n".into(),
            Some("https://example.invalid/demo.git"),
        ),
    ]);
    for (config, expected) in cases {
        fs::write(root.join(".git/config"), &config).unwrap();
        let context = adapter.discover("acct".parse().unwrap(), None).unwrap();
        assert_eq!(context.repo_remote.as_deref(), expected, "{config}");
        assert_eq!(context.branch.as_deref(), Some("main"));
    }
    fs::remove_dir_all(root).unwrap();
}
