use std::process::Command;

#[test]
fn commands() {
    for (args, expected) in [
        (
            &["--version"][..],
            concat!("meatbox ", env!("CARGO_PKG_VERSION")),
        ),
        (&["--help"], "Usage: meatbox"),
        (&["serve", "--check"], "http://127.0.0.1:7420"),
        (
            &["serve", "--check", "--bind", "[::1]:8080"],
            "http://[::1]:8080",
        ),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_meatbox"))
            .args(args)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}");
        assert!(String::from_utf8(output.stdout).unwrap().contains(expected));
        assert!(output.stderr.is_empty());
    }
}

#[test]
fn invalid_bind() {
    let output = Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .args(["serve", "--check", "--bind", "invalid"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8(output.stderr)
        .unwrap()
        .contains("Invalid --bind"));
}
