#[test]
fn query_value() {
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_orange-limit"))
        .arg("minutes=%34%32")
        .output()
        .expect("run the local CLI");
    assert!(output.status.success());
    assert_eq!(output.stdout, b"42\n");
}
