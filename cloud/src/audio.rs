use crate::{Failure, Result};
use serde::Serialize;
use std::io::{Read, Write};
use tokio::sync::mpsc;

pub type Frames = mpsc::Receiver<Result<Vec<u8>>>;

// A dedicated OS thread can remain blocked in stdin when the service disconnects.
// A Tokio blocking task would hold up runtime shutdown until the app closes the pipe.
pub fn frames(mut input: impl Read + Send + 'static) -> Frames {
    let (sender, receiver) = mpsc::channel(1);
    std::thread::spawn(move || {
        loop {
            let mut frame = Vec::with_capacity(3200);
            // 100 ms at 16 kHz, mono signed 16-bit PCM.
            match input.by_ref().take(3200).read_to_end(&mut frame) {
                Ok(0) => break,
                Ok(n) if n % 2 == 0 => {
                    if sender.blocking_send(Ok(frame)).is_err() {
                        break;
                    }
                }
                _ => {
                    let _ = sender.blocking_send(Err(Failure::Service));
                    break;
                }
            }
        }
    });
    receiver
}

#[derive(Serialize, Debug, PartialEq)]
pub struct Caption<'a> {
    pub start: f64,
    pub end: f64,
    pub text: &'a str,
    #[serde(skip_serializing_if = "str::is_empty")]
    pub speaker: &'a str,
    #[serde(rename = "final")]
    pub complete: bool,
}

pub struct Word<'a> {
    pub start: f64,
    pub end: f64,
    pub text: &'a str,
    pub speaker: &'a str,
}

// Split only final text, retaining punctuation, whitespace and unspaced Chinese.
pub fn turns<'a>(mut whole: Caption<'a>, words: &[Word<'a>]) -> Vec<Caption<'a>> {
    if whole.text.is_empty() {
        return vec![];
    }
    if let Some(first) = words.first()
        && words.iter().all(|w| w.speaker == first.speaker)
    {
        whole.speaker = first.speaker;
        return vec![whole];
    }
    if !whole.complete || words.is_empty() {
        return vec![whole];
    }
    let mut turns = Vec::new();
    let mut begin = 0;
    let mut offset = 0;
    let text = whole.text;
    for (i, word) in words.iter().enumerate() {
        let Some(relative) = text[offset..].find(word.text) else {
            return vec![whole];
        };
        if word.text.is_empty() || word.end <= word.start {
            return vec![whole];
        }
        let index = offset + relative;
        if word.speaker != words[begin].speaker {
            turns.push((begin, i - 1, index));
            begin = i;
        }
        offset = index + word.text.len();
    }
    turns.push((begin, words.len() - 1, text.len()));
    let mut from = 0;
    turns
        .into_iter()
        .map(|(first, last, to)| {
            let part = Caption {
                start: words[first].start,
                end: words[last].end,
                text: text[from..to].trim(),
                speaker: words[first].speaker,
                complete: true,
            };
            from = to;
            part
        })
        .collect()
}

pub fn emit(output: &mut impl Write, captions: &[Caption<'_>]) -> Result<()> {
    for caption in captions {
        serde_json::to_writer(&mut *output, caption).map_err(|_| Failure::Service)?;
        output.write_all(b"\n").map_err(|_| Failure::Service)?;
    }
    output.flush().map_err(|_| Failure::Service)
}

// Only accept a clean remote end after local EOF. Bound the final drain, not the session.
pub async fn duplex(
    send: impl Future<Output = Result<()>>,
    receive: impl Future<Output = Result<()>>,
    wait: std::time::Duration,
) -> Result<()> {
    tokio::pin!(receive);
    tokio::select! {
        biased;
        sent = send => {
            sent?;
            tokio::time::timeout(wait, receive).await?
        }
        received = &mut receive => received.and(Err(Failure::Service)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn pcm_boundaries() {
        for count in [0, 2, 3199, 3200, 3202, 6400, 6401] {
            let mut rx = frames(std::io::Cursor::new(vec![42u8; count]));
            let mut length = 0;
            while let Some(data) = rx.recv().await {
                if let Ok(frame) = data {
                    assert!(
                        frame.len() <= 3200
                            && frame.len() % 2 == 0
                            && frame.iter().all(|byte| *byte == 42)
                    );
                    length += frame.len();
                } else {
                    assert_eq!(count % 2, 1);
                    length = count;
                }
            }
            assert_eq!(length, count);
        }
    }

    #[test]
    fn formatted_speaker_turns() {
        let text = "Hello there! 你好，世界。 Hello?";
        let whole = |complete| Caption {
            start: 1.0,
            end: 3.25,
            text,
            speaker: "",
            complete,
        };
        let mut words: Vec<_> = [
            ("Hello", "0"),
            ("there", "0"),
            ("你好", "1"),
            ("世界", "1"),
            ("Hello", "0"),
        ]
        .into_iter()
        .enumerate()
        .map(|(i, (text, speaker))| {
            let start = 1.0 + 0.5 * i as f64;
            Word {
                text,
                speaker,
                start,
                end: start + 0.25,
            }
        })
        .collect();
        assert_eq!(turns(whole(false), &words), vec![whole(false)]);
        let split = turns(whole(true), &words);
        assert_eq!(
            split
                .iter()
                .map(|c| (c.text, c.speaker, c.start, c.end))
                .collect::<Vec<_>>(),
            [
                ("Hello there!", "0", 1.0, 1.75),
                ("你好，世界。", "1", 2.0, 2.75),
                ("Hello?", "0", 3.0, 3.25)
            ]
        );
        words[2].text = "different";
        assert_eq!(turns(whole(true), &words), vec![whole(true)]);
    }
}
