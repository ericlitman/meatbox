use meatbox_core::Transport;
use meatbox_harness::{HarnessAdapter, StandaloneHarnessAdapter};
use std::fs;

#[test]
fn origin_url_follows_git_config_value_syntax() {
    let adapter = StandaloneHarnessAdapter::new(
        Some("owner".parse().unwrap()),
        Some(Transport::OutboundConsumer),
        None,
    );
    let root = std::env::temp_dir().join(adapter.resolve_identity().unwrap().as_str());
    fs::create_dir_all(root.join(".git")).unwrap();
    fs::write(root.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
    std::env::set_current_dir(&root).unwrap();
    for (value, expected) in [
        (
            r#""https://example.invalid/demo.git" # primary"#,
            Some("https://example.invalid/demo.git"),
        ),
        (
            "https://example.invalid/demo.git ; note",
            Some("https://example.invalid/demo.git"),
        ),
        (
            r#""https://example.invalid/a#b;c.git""#,
            Some("https://example.invalid/a#b;c.git"),
        ),
        (r#""/srv/re\"po\\x.git""#, Some(r#"/srv/re"po\x.git"#)),
        (r#""https://example.invalid/open.git"#, None),
        (r"https://example.invalid/\q.git", None),
    ] {
        let config = format!("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = {value}\n");
        fs::write(root.join(".git/config"), config).unwrap();
        let context = adapter.discover("acct".parse().unwrap(), None).unwrap();
        assert_eq!(context.repo_remote.as_deref(), expected, "{value}");
        assert_eq!(context.branch.as_deref(), Some("main"));
    }
    fs::remove_dir_all(root).unwrap();
}
