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

#[test]
fn persistent_bedrock_translations() {
    use serde_json::{Value, json};
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::process::Stdio;

    let root = tempfile::tempdir().unwrap();
    let credentials = root.path().join("credentials");
    std::fs::write(
        &credentials,
        "[meeting]\naws_access_key_id=from-profile\naws_secret_access_key=synthetic\n",
    )
    .unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    let prompts = ["你好\nHello", "limited", "第三条"];
    let service = std::thread::spawn(move || {
        for prompt in prompts {
            let (socket, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(socket);
            let mut headers = String::new();
            while !headers.ends_with("\r\n\r\n") {
                assert_ne!(reader.read_line(&mut headers).unwrap(), 0);
            }
            assert!(headers.starts_with("POST /model/synthetic/converse "));
            assert!(headers.contains("Credential=from-profile/"));
            let length = headers
                .to_ascii_lowercase()
                .lines()
                .find_map(|line| line.strip_prefix("content-length: "))
                .unwrap()
                .parse::<usize>()
                .unwrap();
            let mut input = vec![0; length];
            reader.read_exact(&mut input).unwrap();
            let request: Value = serde_json::from_slice(&input).unwrap();
            assert_eq!(
                request["messages"],
                json!([{"role":"user","content":[{"text":prompt}]}])
            );
            let reason = if prompt == "limited" {
                "max_tokens"
            } else {
                "end_turn"
            };
            let body=json!({"output":{"message":{"role":"assistant","content":[{"text":prompt}]}},
                "stopReason":reason,"usage":{"inputTokens":3,"outputTokens":2,"totalTokens":5},"metrics":{"latencyMs":1}}).to_string();
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            reader.get_mut().write_all(response.as_bytes()).unwrap();
        }
    });
    let mut worker = Command::new(env!("CARGO_BIN_EXE_agent-cloud"))
        .args([
            "-region",
            "us-west-2",
            "-profile",
            "meeting",
            "-session",
            "-model",
            "synthetic",
            "converse",
        ])
        .env("AWS_ACCESS_KEY_ID", "from-environment")
        .env("AWS_SECRET_ACCESS_KEY", "synthetic")
        .env("AWS_SHARED_CREDENTIALS_FILE", credentials)
        .env("AWS_CONFIG_FILE", root.path().join("config"))
        .env("AWS_EC2_METADATA_DISABLED", "true")
        .env("AWS_ENDPOINT_URL_BEDROCK_RUNTIME", &endpoint)
        .env("AWS_ENDPOINT_URL", endpoint)
        .env_remove("AWS_IGNORE_CONFIGURED_ENDPOINT_URLS")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut replies = BufReader::new(worker.stdout.take().unwrap());
    for prompt in prompts {
        writeln!(worker.stdin.as_mut().unwrap(), "{}", json!(prompt)).unwrap();
        let mut reply = String::new();
        replies.read_line(&mut reply).unwrap();
        let expected = if prompt == "limited" {
            json!({"status":3})
        } else {
            json!({"status":0,"text":prompt})
        };
        assert_eq!(serde_json::from_str::<Value>(&reply).unwrap(), expected);
    }
    drop(worker.stdin.take());
    assert!(worker.wait().unwrap().success());
    service.join().unwrap();
}
