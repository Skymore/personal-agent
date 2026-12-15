use super::*;
use serde_json::{Value, json};
use std::io::Cursor;
use tokio::net::TcpListener;
use tokio_tungstenite::{
    accept_async, accept_hdr_async,
    tungstenite::handshake::server::{Request, Response},
};

#[tokio::test]
async fn stream_turns_and_final_drain() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("ws://{}/v3/ws", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut ws = accept_hdr_async(socket, |req: &Request, response: Response| {
            assert_eq!(req.headers()["Authorization"], "test-key");
            let url = reqwest::Url::parse(&format!("ws://localhost{}", req.uri())).unwrap();
            let query: std::collections::HashMap<_, _> = url.query_pairs().collect();
            assert_eq!(query["sample_rate"], "16000");
            assert_eq!(query["speech_model"], "assemblyai-stt-3-7-realtime");
            assert_eq!(query["speaker_labels"], "true");
            assert_eq!(query["language_codes"], r#"["zh"]"#);
            Ok(response)
        })
        .await
        .unwrap();
        ws.send(Message::text(r#"{"type":"Begin"}"#)).await.unwrap();
        assert_eq!(
            ws.next().await.unwrap().unwrap(),
            Message::binary(vec![12u8; 3200])
        );
        ws.send(Message::text(r#"{"type":"Turn","turn_order":0,"end_of_turn":false,"transcript":"你好","speaker_label":"PENDING","words":[{"start":10,"end":40,"text":"你好"}]}"#)).await.unwrap();
        let mut padded = vec![12u8; 100];
        padded.resize(640, 0);
        assert_eq!(ws.next().await.unwrap().unwrap(), Message::binary(padded));
        assert_eq!(
            ws.next().await.unwrap().unwrap(),
            Message::text(r#"{"type":"Terminate"}"#)
        );
        for _ in 0..2 {
            ws.send(Message::text(r#"{"type":"Turn","turn_order":0,"end_of_turn":true,"transcript":"你好！ Hi.","speaker_label":"A","words":[{"start":10,"end":40,"text":"你好"},{"start":45,"end":80,"text":"Hi","speaker":"B"}]}"#)).await.unwrap();
        }
        ws.send(Message::text(r#"{"type":"Turn","turn_order":1,"end_of_turn":true,"transcript":"好","speaker_label":"PENDING","words":[{"start":80,"end":98,"text":"好"}]}"#)).await.unwrap();
        ws.send(Message::text(r#"{"type":"Termination"}"#))
            .await
            .unwrap();
    });
    let options = Options {
        language: "zh-CN".into(),
        speakers: true,
        ..Default::default()
    };
    let frames = audio::frames(Cursor::new(vec![12u8; 3300]));
    let mut output = Vec::new();
    stream(
        &endpoint,
        &options,
        "test-key",
        frames,
        Duration::from_secs(3),
        &mut output,
    )
    .await
    .unwrap();
    server.await.unwrap();
    let lines: Vec<Value> = String::from_utf8(output)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(
        lines,
        vec![
            json!({"start":0.01,"end":0.04,"text":"你好","final":false}),
            json!({"start":0.01,"end":0.04,"text":"你好！","speaker":"A","final":true}),
            json!({"start":0.045,"end":0.08,"text":"Hi.","speaker":"B","final":true}),
            json!({"start":0.08,"end":0.098,"text":"好","final":true})
        ]
    );
}

#[tokio::test]
async fn connection_and_end_errors() {
    for (stage, expected) in [
        ("early", Failure::Service),
        ("connect", Failure::Timeout),
        ("final", Failure::Timeout),
        ("Unauthorized Connection", Failure::Auth),
        ("Too many concurrent sessions", Failure::Limit),
        ("Insufficient funds", Failure::Limit),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = format!("ws://{}/v3/ws", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut ws = accept_async(socket).await.unwrap();
            if stage == "connect" {
                std::future::pending::<()>().await;
            }
            ws.send(Message::text(r#"{"type":"Begin"}"#)).await.unwrap();
            if stage == "final" {
                assert_eq!(
                    ws.next().await.unwrap().unwrap(),
                    Message::text(r#"{"type":"Terminate"}"#)
                );
                std::future::pending::<()>().await;
            }
            let body = if stage == "early" {
                json!({"type":"Termination"})
            } else {
                json!({"type":"Error","error":stage})
            };
            ws.send(Message::text(body.to_string())).await.unwrap();
        });
        let (tx, rx) = tokio::sync::mpsc::channel(1);
        if stage == "final" {
            drop(tx);
        }
        let options = Options {
            language: "auto".into(),
            ..Default::default()
        };
        let result = timeout(
            Duration::from_secs(3),
            stream(
                &endpoint,
                &options,
                "test-key",
                rx,
                Duration::from_millis(250),
                &mut vec![],
            ),
        )
        .await
        .unwrap();
        assert_eq!(result, Err(expected), "{stage}");
        server.abort();
    }
}
