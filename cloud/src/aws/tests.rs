use super::*;
use aws_sdk_bedrockruntime::config::{
    Credentials, ProvideCredentials, SharedCredentialsProvider, retry::RetryConfig,
};
use aws_smithy_eventstream::frame::{read_message_from, write_message_to};
use aws_smithy_http_client::test_util::{capture_request, infallible_client_fn};
use aws_smithy_types::{
    body::SdkBody,
    event_stream::{Header, HeaderValue, Message},
};
use bytes::Bytes;
use futures_util::StreamExt;
use http::Response;
use http_body::Frame;
use http_body_util::{BodyExt, StreamBody};
use serde_json::{Value, json};
use std::{io, time::Duration};

fn synthetic() -> aws_types::sdk_config::Builder {
    SdkConfig::builder()
        .behavior_version(BehaviorVersion::latest())
        .region(Region::new("us-west-2"))
        .credentials_provider(SharedCredentialsProvider::new(Credentials::new(
            "synthetic",
            "synthetic",
            None,
            None,
            "test",
        )))
        .retry_config(RetryConfig::disabled())
}

#[tokio::test]
async fn bedrock_requests_and_exit_status() {
    for (status, reason, expected) in [
        (200, "end_turn", Ok("决策与待办")),
        (200, "stop_sequence", Ok("决策与待办")),
        (200, "max_tokens", Err(Failure::Truncated)),
        (
            200,
            "model_context_window_exceeded",
            Err(Failure::Truncated),
        ),
        (200, "content_filtered", Err(Failure::NoAnswer)),
        (400, "ExpiredTokenException", Err(Failure::Auth)),
        (403, "", Err(Failure::Auth)),
        (429, "", Err(Failure::Limit)),
        (500, "", Err(Failure::Service)),
    ] {
        let body = if status == 200 {
            json!({"output":{"message":{"role":"assistant","content":[{"text":"决策"},{"text":"与待办"}]}},"stopReason":reason,
                "usage":{"inputTokens":5,"outputTokens":2,"totalTokens":7},"metrics":{"latencyMs":10}})
        } else {
            json!({"__type": reason, "message":"private detail"})
        };
        let (client, capture) = capture_request(Some(
            Response::builder()
                .status(status)
                .body(SdkBody::from(body.to_string()))
                .unwrap(),
        ));
        let config = synthetic().http_client(client).build();
        let result = converse(
            &bedrock::Client::new(&config),
            "test-model",
            "项目 A\n会议原文".into(),
        )
        .await;
        assert_eq!(result, expected.map(str::to_string), "{status} {reason}");
        let request = capture.expect_request();
        assert_eq!(
            request.uri(),
            "https://bedrock-runtime.us-west-2.amazonaws.com/model/test-model/converse"
        );
        let payload: Value = serde_json::from_slice(request.body().bytes().unwrap()).unwrap();
        assert_eq!(
            payload["messages"],
            json!([{"role":"user","content":[{"text":"项目 A\n会议原文"}]}])
        );
    }
}

#[tokio::test]
async fn language_and_track_options() {
    let (client, _) = capture_request(None);
    let config = synthetic().http_client(client).build();
    for speakers in [true, false] {
        for language in ["auto", "en-US", "zh-CN"] {
            let builder = request(
                &config,
                &Options {
                    speakers,
                    language: language.into(),
                    ..Default::default()
                },
            );
            assert_eq!(*builder.get_show_speaker_label(), Some(speakers));
            if language == "auto" {
                assert!(builder.get_language_code().is_none());
                assert_eq!(*builder.get_identify_multiple_languages(), Some(true));
                assert_eq!(
                    builder.get_language_options().as_deref(),
                    Some("en-US,zh-CN")
                );
            } else {
                assert_eq!(
                    builder.get_language_code().as_ref().unwrap().as_str(),
                    language
                );
                assert!(
                    builder.get_identify_multiple_languages().is_none()
                        && builder.get_language_options().is_none()
                );
            }
        }
    }
}

fn transcription_event(partial: bool) -> Bytes {
    let mut response = Vec::new();
    let body = json!({"Transcript":{"Results":[{"StartTime":0.0,"EndTime":0.1,"IsPartial":partial,
            "Alternatives":[{"Transcript":"你好！ Hi.","Items":[
                {"Type":"pronunciation","Content":"你好","Speaker":"0","StartTime":0.01,"EndTime":0.04},
                {"Type":"punctuation","Content":"！"},
                {"Type":"pronunciation","Content":"Hi","Speaker":"1","StartTime":0.05,"EndTime":0.1}]}]}]}});
    let mut event = Message::new(body.to_string());
    for (name, value) in [
        (":message-type", "event"),
        (":event-type", "TranscriptEvent"),
        (":content-type", "application/json"),
    ] {
        event = event.add_header(Header::new(name, HeaderValue::String(value.into())));
    }
    write_message_to(&event, &mut response).unwrap();
    response.into()
}

#[tokio::test]
async fn transcribe_stream() {
    let client = infallible_client_fn(|request| {
        assert_eq!(request.uri().path(), "/stream-transcription");
        assert_eq!(
            request.uri().host(),
            Some("transcribestreaming.us-west-2.amazonaws.com")
        );
        for (name, value) in [
            ("sample-rate", "16000"),
            ("media-encoding", "pcm"),
            ("identify-multiple-languages", "true"),
            ("language-options", "en-US,zh-CN"),
            ("show-speaker-label", "true"),
        ] {
            assert_eq!(
                request.headers()[format!("x-amzn-transcribe-{name}")],
                value
            );
        }
        let data =
            futures_util::stream::unfold(Some((request.into_body(), true)), |state| async move {
                let (mut body, partial) = state?;
                let mut bytes = if partial {
                    body.frame().await.unwrap().unwrap().into_data().unwrap()
                } else {
                    (&mut body).collect().await.unwrap().to_bytes()
                };
                let sizes: &[usize] = if partial { &[3200] } else { &[64, 0] };
                for &size in sizes {
                    let event = read_message_from(&mut bytes).unwrap();
                    let packet = read_message_from(event.payload().clone()).unwrap();
                    assert_eq!(packet.payload().as_ref(), vec![12; size]);
                }
                let frame = Frame::data(transcription_event(partial));
                Some((Ok::<_, io::Error>(frame), partial.then_some((body, false))))
            });
        Response::builder()
            .header("content-type", "application/vnd.amazon.eventstream")
            .body(SdkBody::from_body_1_x(StreamBody::new(data.fuse())))
            .unwrap()
    });
    let config = synthetic().http_client(client).build();
    // Withhold the rest of the audio and EOF until the partial reaches stdout.
    struct Output {
        bytes: Vec<u8>,
        input: Option<mpsc::Sender<Result<Vec<u8>>>>,
    }
    impl io::Write for Output {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.bytes.write(bytes)
        }
        fn flush(&mut self) -> io::Result<()> {
            if let Some(input) = self.input.take() {
                assert!(self.bytes.ends_with(b"\n"));
                assert_eq!(
                    serde_json::from_slice::<Value>(&self.bytes).unwrap()["final"],
                    false
                );
                input.try_send(Ok(vec![12; 64])).unwrap();
            }
            Ok(())
        }
    }
    let (input, frames) = mpsc::channel(1);
    input.try_send(Ok(vec![12; 3200])).unwrap();
    let mut output = Output {
        bytes: Vec::new(),
        input: Some(input),
    };
    let options = Options {
        language: "auto".into(),
        speakers: true,
        ..Default::default()
    };
    let wait = Duration::from_secs(3);
    timeout(
        wait,
        transcribe(&config, &options, frames, wait, &mut output),
    )
    .await
    .expect("missing partial before end of input")
    .unwrap();
    let lines: Vec<Value> = String::from_utf8(output.bytes)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(
        lines,
        vec![
            json!({"text":"你好！ Hi.","start":0.0,"end":0.1,"final":false}),
            json!({"text":"你好！","start":0.01,"end":0.04,"final":true,"speaker":"0"}),
            json!({"text":"Hi.","start":0.05,"end":0.1,"final":true,"speaker":"1"})
        ]
    );
}

#[tokio::test]
async fn transcribe_deadlines_and_remote_end() {
    for phase in ["send", "final", "early"] {
        let client = infallible_client_fn(move |request| {
            let data = futures_util::stream::once(async move {
                if phase == "final" {
                    request.into_body().collect().await.unwrap();
                } else if phase == "early" {
                    return Ok::<_, std::io::Error>(Frame::data(Bytes::new()));
                }
                std::future::pending().await
            });
            Response::builder()
                .header("content-type", "application/vnd.amazon.eventstream")
                .body(SdkBody::from_body_1_x(StreamBody::new(data)))
                .unwrap()
        });
        let config = synthetic().http_client(client).build();
        let (sender, receiver) = mpsc::channel(2);
        sender.send(Ok(vec![0u8; 3200])).await.unwrap();
        if phase != "early" {
            drop(sender);
        }
        let options = Options {
            language: "auto".into(),
            ..Default::default()
        };
        let result = timeout(
            Duration::from_secs(3),
            transcribe(
                &config,
                &options,
                receiver,
                Duration::from_millis(120),
                &mut vec![],
            ),
        )
        .await
        .unwrap();
        assert_eq!(
            result,
            Err(if phase == "early" {
                Failure::Service
            } else {
                Failure::Timeout
            }),
            "{phase}"
        );
    }
}

#[tokio::test]
async fn profiles_and_regions() {
    // Set AWS paths in an isolated child so parallel SDK tests never see them.
    if std::env::var_os("SYNTHETIC_PROFILE_TEST").is_none() {
        let root = tempfile::tempdir().unwrap();
        let config = root.path().join("config");
        std::fs::write(&config, "[profile synthetic]\nregion=us-west-2\n").unwrap();
        std::fs::write(
            root.path().join("credentials"),
            "[synthetic]\naws_access_key_id=from-profile\naws_secret_access_key=example\n",
        )
        .unwrap();
        let result = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "aws::tests::profiles_and_regions"])
            .env("SYNTHETIC_PROFILE_TEST", "1")
            .env("AWS_CONFIG_FILE", config)
            .env("AWS_ACCESS_KEY_ID", "from-environment")
            .env("AWS_SECRET_ACCESS_KEY", "example")
            .env(
                "AWS_SHARED_CREDENTIALS_FILE",
                root.path().join("credentials"),
            )
            .env("AWS_EC2_METADATA_DISABLED", "true")
            .env_remove("AWS_REGION")
            .env_remove("AWS_DEFAULT_REGION")
            .env_remove("AWS_PROFILE")
            .status()
            .unwrap();
        assert!(result.success());
        return;
    }
    for (region, expected) in [("", "us-west-2"), ("  us-east-1  ", "us-east-1")] {
        let config = load(&Options {
            profile: "  synthetic  ".into(),
            region: region.into(),
            ..Default::default()
        })
        .await
        .unwrap();
        assert_eq!(config.region().unwrap().as_ref(), expected);
        let creds = config
            .credentials_provider()
            .unwrap()
            .provide_credentials()
            .await
            .unwrap();
        assert_eq!(creds.access_key_id(), "from-profile");
    }
    let default = load(&Options {
        region: "us-west-2".into(),
        ..Default::default()
    })
    .await
    .unwrap();
    let creds = default
        .credentials_provider()
        .unwrap()
        .provide_credentials()
        .await
        .unwrap();
    assert_eq!(creds.access_key_id(), "from-environment");
}

#[tokio::test]
async fn connection_deadline() {
    let client = aws_smithy_http_client::test_util::NeverClient::new();
    let config = synthetic().http_client(client).build();
    let (_tx, rx) = mpsc::channel(1);
    let options = Options {
        language: "auto".into(),
        ..Default::default()
    };
    let result = transcribe(
        &config,
        &options,
        rx,
        Duration::from_millis(150),
        &mut vec![],
    )
    .await;
    assert_eq!(result, Err(Failure::Timeout));
}
