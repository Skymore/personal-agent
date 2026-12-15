use crate::{
    Failure, Options, Result,
    audio::{self, Caption, Word},
};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use std::time::Duration;
use tokio::time::{Instant, sleep_until, timeout};
use tokio_tungstenite::{
    connect_async,
    tungstenite::{self, Message, client::IntoClientRequest},
};

pub const ENDPOINT: &str = "wss://streaming.assemblyai.com/v3/ws";

#[derive(Deserialize)]
#[serde(tag = "type")]
enum Event {
    Begin,
    Turn {
        turn_order: u64,
        transcript: String,
        end_of_turn: bool,
        speaker_label: Option<String>,
        words: Vec<Token>,
    },
    Error {
        error: String,
    },
    Termination,
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
struct Token {
    text: String,
    speaker: Option<String>,
    start: u64,
    end: u64,
}

fn captions<'a>(
    text: &'a str,
    speaker: &'a str,
    complete: bool,
    tokens: &'a [Token],
) -> Vec<Caption<'a>> {
    let words: Vec<_> = tokens
        .iter()
        .map(|token| {
            let label = token
                .speaker
                .as_deref()
                .filter(|s| !s.is_empty())
                .unwrap_or(speaker);
            Word {
                text: &token.text,
                speaker: if label == "PENDING" { "" } else { label },
                start: token.start as f64 / 1000.0,
                end: token.end as f64 / 1000.0,
            }
        })
        .collect();
    let (Some(first), Some(last)) = (words.first(), words.last()) else {
        return vec![];
    };
    audio::turns(
        Caption {
            start: first.start,
            end: last.end,
            text,
            speaker: "",
            complete,
        },
        &words,
    )
}

fn failure(reason: &str) -> Failure {
    if reason.contains("Too many concurrent sessions") || reason.contains("Insufficient funds") {
        Failure::Limit
    } else if reason.contains("Unauthorized Connection") {
        Failure::Auth
    } else {
        Failure::Service
    }
}

fn next_event(message: Option<std::result::Result<Message, tungstenite::Error>>) -> Result<Event> {
    match message {
        Some(Ok(Message::Text(text))) => serde_json::from_str(&text).map_err(|_| Failure::Service),
        Some(Ok(Message::Close(Some(close)))) => Err(failure(&close.reason)),
        Some(Ok(Message::Ping(_) | Message::Pong(_))) => Ok(Event::Other),
        _ => Err(Failure::Service),
    }
}

pub async fn stream(
    endpoint: &str,
    options: &Options,
    key: &str,
    mut frames: audio::Frames,
    wait: Duration,
    output: &mut impl std::io::Write,
) -> Result<()> {
    let mut url = reqwest::Url::parse(endpoint).map_err(|_| Failure::Service)?;
    {
        let mut query = url.query_pairs_mut();
        query
            .append_pair("sample_rate", "16000")
            .append_pair("speech_model", "assemblyai-stt-3-7-realtime");
        if options.speakers {
            query.append_pair("speaker_labels", "true");
        }
        match options.language.as_str() {
            "zh-CN" => {
                query.append_pair("language_codes", r#"["zh"]"#);
            }
            "en-US" => {
                query.append_pair("language_codes", r#"["en"]"#);
            }
            _ => {}
        }
    }
    let mut request = url
        .as_str()
        .into_client_request()
        .map_err(|_| Failure::Service)?;
    request
        .headers_mut()
        .insert("Authorization", key.parse().map_err(|_| Failure::Auth)?);
    let socket = timeout(wait, async {
        let (mut socket, _) = connect_async(request).await.map_err(|err| match err {
            tungstenite::Error::Http(reply) => Failure::http(reply.status().as_u16()),
            _ => Failure::Service,
        })?;
        loop {
            match next_event(socket.next().await)? {
                Event::Begin => return Ok(socket),
                Event::Error { error } => return Err(failure(&error)),
                Event::Other => continue,
                _ => return Err(Failure::Service),
            }
        }
    })
    .await??;
    let (mut sink, mut source) = socket.split();
    let send = async move {
        let mut next = Instant::now();
        while let Some(frame) = frames.recv().await {
            let mut frame = frame?;
            // Pace any setup backlog. The last packet must be at least 20 ms.
            sleep_until(next).await;
            if next.elapsed() > Duration::from_millis(100) {
                next = Instant::now();
            }
            if frame.len() < 640 {
                frame.resize(640, 0);
            }
            next += Duration::from_secs_f64(frame.len() as f64 / 32000.0);
            timeout(wait, sink.send(Message::Binary(frame.into())))
                .await?
                .map_err(|_| Failure::Service)?;
        }
        timeout(wait, sink.send(Message::text(r#"{"type":"Terminate"}"#)))
            .await?
            .map_err(|_| Failure::Service)
    };
    let receive = async move {
        let mut last = None;
        loop {
            match next_event(source.next().await)? {
                Event::Turn {
                    turn_order,
                    transcript,
                    end_of_turn,
                    speaker_label,
                    words,
                } => {
                    if last.is_some_and(|order| turn_order <= order) {
                        continue;
                    }
                    let rows = captions(
                        &transcript,
                        speaker_label.as_deref().unwrap_or_default(),
                        end_of_turn,
                        &words,
                    );
                    if !rows.is_empty() && end_of_turn {
                        last = Some(turn_order);
                    }
                    audio::emit(output, &rows)?;
                }
                Event::Error { error } => return Err(failure(&error)),
                Event::Termination => return Ok(()),
                _ => (),
            }
        }
    };
    audio::duplex(send, receive, wait).await
}

#[cfg(test)]
mod tests;
