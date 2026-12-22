use std::process::Command;

#[test]
fn hook_help_exposes_controls() {
    let output = Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .args(["hook", "--help"])
        .output()
        .expect("meatbox binary");
    assert!(output.status.success());
    let text = String::from_utf8(output.stdout).expect("utf8 help");
    assert!(text.contains("off"));
    assert!(text.contains("on"));
    assert!(text.contains("status"));
}
