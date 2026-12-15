use crate::{Failure, Result};
use serde::Deserialize;
use serde_json::{Value, json};

pub const ENDPOINT: &str = "https://api.openai.com/v1/responses";

#[derive(Deserialize)]
struct Task {
    key: String,
    prompt: String,
}

pub fn client() -> Result<reqwest::Client> {
    // Reuse the AWS SDK's TLS provider for the Responses API client.
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    reqwest::Client::builder()
        .build()
        .map_err(|_| Failure::Service)
}

pub async fn respond(
    client: &reqwest::Client,
    endpoint: &str,
    model: &str,
    input: &str,
) -> Result<String> {
    let task: Task = serde_json::from_str(input).map_err(|_| Failure::Service)?;
    if task.key.is_empty() || task.prompt.is_empty() || model.is_empty() {
        return Err(Failure::Service);
    }
    let response = client
        .post(endpoint)
        .bearer_auth(task.key)
        .json(&json!({"model":model, "input":task.prompt, "store":false}))
        .send()
        .await
        .map_err(|_| Failure::Service)?;
    if response.status() != 200 {
        return Err(Failure::http(response.status().as_u16()));
    }
    let reply: Value = response.json().await.map_err(|_| Failure::Service)?;
    parse(&reply)
}

fn parse(reply: &Value) -> Result<String> {
    if reply["status"] == "incomplete"
        && reply["incomplete_details"]["reason"] == "max_output_tokens"
    {
        return Err(Failure::Truncated);
    }
    if reply["status"] != "completed" {
        return Err(Failure::NoAnswer);
    }
    let mut parts = vec![];
    for item in reply["output"].as_array().ok_or(Failure::NoAnswer)? {
        if item["type"] != "message" {
            continue;
        }
        if item["status"] != "completed" {
            return Err(Failure::NoAnswer);
        }
        for part in item["content"].as_array().ok_or(Failure::NoAnswer)? {
            if part["type"] == "refusal" {
                return Err(Failure::NoAnswer);
            }
            if part["type"] == "output_text" {
                parts.push(part["text"].as_str().ok_or(Failure::NoAnswer)?);
            }
        }
    }
    let text = parts.join("\n");
    if text.trim().is_empty() {
        return Err(Failure::NoAnswer);
    }
    Ok(text.trim().to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
        net::TcpListener,
    };

    #[tokio::test]
    async fn responses_http() {
        for (status, body, expected) in [
            (
                200,
                r#"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","status":"completed","content":[{"type":"output_text","text":"决策"},{"type":"output_text","text":"待办"}]}]}"#,
                Ok("决策\n待办"),
            ),
            (
                200,
                r#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}"#,
                Err(Failure::Truncated),
            ),
            (
                200,
                r#"{"status":"incomplete","incomplete_details":{"reason":"content_filter"}}"#,
                Err(Failure::NoAnswer),
            ),
            (
                200,
                r#"{"status":"completed","output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"partial"},{"type":"refusal"}]}]}"#,
                Err(Failure::NoAnswer),
            ),
            (
                200,
                r#"{"status":"completed","output":[{"type":"message","status":"incomplete"}]}"#,
                Err(Failure::NoAnswer),
            ),
            (
                200,
                r#"{"status":"completed","output":[]}"#,
                Err(Failure::NoAnswer),
            ),
            (200, "invalid", Err(Failure::Service)),
            (401, "", Err(Failure::Auth)),
            (403, "", Err(Failure::Auth)),
            (429, "", Err(Failure::Limit)),
            (500, "", Err(Failure::Service)),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let endpoint = format!("http://{}/v1/responses", listener.local_addr().unwrap());
            let server = tokio::spawn(async move {
                let (socket, _) = listener.accept().await.unwrap();
                let mut reader = BufReader::new(socket);
                let mut headers = String::new();
                while !headers.ends_with("\r\n\r\n") {
                    assert_ne!(reader.read_line(&mut headers).await.unwrap(), 0);
                }
                assert!(headers.starts_with("POST /v1/responses HTTP/1.1"));
                assert!(headers.contains("authorization: Bearer synthetic-token"));
                let size = headers
                    .lines()
                    .find_map(|line| line.strip_prefix("content-length: "))
                    .unwrap()
                    .parse::<usize>()
                    .unwrap();
                let mut payload = vec![0; size];
                reader.read_exact(&mut payload).await.unwrap();
                assert_eq!(
                    serde_json::from_slice::<Value>(&payload).unwrap(),
                    json!({"input":"项目 A\n会议原文","store":false,"model":"test-model"})
                );
                let response = format!(
                    "HTTP/1.1 {status} Test\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                reader
                    .get_mut()
                    .write_all(response.as_bytes())
                    .await
                    .unwrap();
            });
            let result = respond(
                &client().unwrap(),
                &endpoint,
                "test-model",
                r#"{"key":"synthetic-token","prompt":"项目 A\n会议原文"}"#,
            )
            .await;
            assert_eq!(result, expected.map(str::to_string));
            server.await.unwrap();
        }
    }
}
