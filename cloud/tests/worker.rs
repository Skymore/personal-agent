use std::process::Command;

#[test]
fn private_errors_do_not_reach_pipes() {
    let root = tempfile::tempdir().unwrap();
    for (args, status) in [
        (
            vec![
                "-region",
                "us-west-2",
                "-profile",
                "missing profile",
                "-language",
                "auto",
                "-speakers",
                "transcribe",
            ],
            8,
        ),
        (
            vec![
                "-region",
                "us-west-2",
                "-profile",
                "missing profile",
                "-model",
                "example",
                "converse",
            ],
            8,
        ),
        (vec!["-language", "zh-CN", "assemblyai"], 5),
        (vec!["-model", "example", "openai"], 1),
    ] {
        let result = Command::new(env!("CARGO_BIN_EXE_agent-cloud"))
            .args(args)
            .env("AWS_CONFIG_FILE", root.path().join("config"))
            .env(
                "AWS_SHARED_CREDENTIALS_FILE",
                root.path().join("credentials"),
            )
            .env("AWS_EC2_METADATA_DISABLED", "true")
            .output()
            .unwrap();
        assert_eq!(result.status.code(), Some(status));
        assert!(result.stdout.is_empty() && result.stderr.is_empty());
    }
}
