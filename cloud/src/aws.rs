use crate::{
    Failure, Options, Result,
    audio::{self, Caption, Word},
};
use aws_config::{BehaviorVersion, Region, SdkConfig};
use aws_sdk_bedrockruntime::{
    self as bedrock,
    error::{ProvideErrorMetadata, SdkError},
    types::{ContentBlock, ConversationRole, ConverseOutput, Message, StopReason},
};
use aws_sdk_transcribestreaming::{
    self as transcribe_sdk,
    operation::start_stream_transcription::builders::StartStreamTranscriptionFluentBuilder,
    primitives::Blob,
    types::{
        AudioEvent, AudioStream, ItemType, LanguageCode, MediaEncoding, TranscriptResultStream,
    },
};
use aws_types::os_shim_internal::{Env, Fs};
use std::time::Duration;
use tokio::{sync::mpsc, time::timeout};
use tokio_stream::wrappers::ReceiverStream;

pub async fn load(options: &Options) -> Result<SdkConfig> {
    let mut config = aws_config::defaults(BehaviorVersion::latest());
    let profile = options.profile.trim();
    if !profile.is_empty() {
        // The Rust SDK can defer missing profile errors until credential resolution.
        let profiles =
            aws_config::profile::load(&Fs::real(), &Env::real(), &Default::default(), None)
                .await
                .map_err(|_| Failure::Config)?;
        if profiles.get_profile(profile).is_none() {
            return Err(Failure::Config);
        }
        // An explicit selection must not silently use credentials from the launching shell.
        let provider = aws_config::profile::ProfileFileCredentialsProvider::builder()
            .profile_name(profile)
            .build();
        config = config.profile_name(profile).credentials_provider(provider);
    }
    let region = options.region.trim();
    if !region.is_empty() {
        config = config.region(Region::new(region.to_owned()));
    }
    let config = config.load().await;
    if config.region().is_none_or(|r| r.as_ref().trim().is_empty()) {
        return Err(Failure::Config);
    }
    Ok(config)
}

fn classify(code: Option<&str>, status: u16) -> Failure {
    match code.unwrap_or_default() {
        "AccessDeniedException"
        | "ExpiredTokenException"
        | "ExpiredToken"
        | "UnrecognizedClientException"
        | "InvalidSignatureException" => Failure::Auth,
        "ThrottlingException" | "ServiceQuotaExceededException" | "LimitExceededException" => {
            Failure::Limit
        }
        "ModelTimeoutException" | "RequestTimeout" => Failure::Timeout,
        _ => Failure::http(status),
    }
}

fn failure<E: ProvideErrorMetadata>(error: SdkError<E>) -> Failure {
    if matches!(error, SdkError::TimeoutError(_)) {
        return Failure::Timeout;
    }
    let status = error.raw_response().map_or(0, |r| r.status().as_u16());
    classify(error.as_service_error().and_then(|e| e.code()), status)
}

pub async fn converse(config: &SdkConfig, model: &str, prompt: String) -> Result<String> {
    let message = Message::builder()
        .role(ConversationRole::User)
        .content(ContentBlock::Text(prompt))
        .build()
        .map_err(|_| Failure::Service)?;
    let reply = bedrock::Client::new(config)
        .converse()
        .model_id(model)
        .messages(message)
        .send()
        .await
        .map_err(failure)?;
    match reply.stop_reason() {
        StopReason::MaxTokens | StopReason::ModelContextWindowExceeded => {
            return Err(Failure::Truncated);
        }
        StopReason::EndTurn | StopReason::StopSequence => (),
        _ => return Err(Failure::NoAnswer),
    }
    let Some(ConverseOutput::Message(message)) = reply.output() else {
        return Err(Failure::NoAnswer);
    };
    let text: String = message
        .content()
        .iter()
        .filter_map(|block| block.as_text().ok().map(String::as_str))
        .collect();
    if text.trim().is_empty() {
        return Err(Failure::NoAnswer);
    }
    Ok(text.trim().to_owned())
}

fn request(config: &SdkConfig, options: &Options) -> StartStreamTranscriptionFluentBuilder {
    let request = transcribe_sdk::Client::new(config)
        .start_stream_transcription()
        .media_encoding(MediaEncoding::Pcm)
        .media_sample_rate_hertz(16000)
        .show_speaker_label(options.speakers);
    if options.language == "auto" {
        request
            .identify_multiple_languages(true)
            .language_options("en-US,zh-CN")
    } else {
        request.language_code(LanguageCode::from(options.language.as_str()))
    }
}

fn captions(result: &transcribe_sdk::types::Result) -> Vec<Caption<'_>> {
    let Some(alt) = result.alternatives().first() else {
        return vec![];
    };
    let words: Vec<_> = alt
        .items()
        .iter()
        .filter(|item| item.r#type() != Some(&ItemType::Punctuation))
        .map(|item| Word {
            text: item.content().unwrap_or_default(),
            speaker: item.speaker().unwrap_or_default(),
            start: item.start_time(),
            end: item.end_time(),
        })
        .collect();
    audio::turns(
        Caption {
            start: result.start_time(),
            end: result.end_time(),
            text: alt.transcript().unwrap_or_default(),
            speaker: "",
            complete: !result.is_partial(),
        },
        &words,
    )
}

pub async fn transcribe(
    config: &SdkConfig,
    options: &Options,
    mut frames: audio::Frames,
    wait: Duration,
    output: &mut impl std::io::Write,
) -> Result<()> {
    let (sender, receiver) = mpsc::channel(1);
    let stream = ReceiverStream::new(receiver);
    let request = request(config, options).audio_stream(stream.into());
    let send = async move {
        loop {
            let bytes = frames.recv().await.transpose()?.unwrap_or_default();
            let finished = bytes.is_empty();
            let event = AudioEvent::builder().audio_chunk(Blob::new(bytes)).build();
            timeout(wait, sender.send(Ok(AudioStream::AudioEvent(event))))
                .await?
                .map_err(|_| Failure::Service)?;
            if finished {
                return Ok(());
            }
        }
    };
    let receive = async move {
        let mut events = timeout(wait, request.send())
            .await?
            .map_err(failure)?
            .transcript_result_stream;
        while let Some(event) = events
            .recv()
            .await
            .map_err(|err| classify(err.as_service_error().and_then(|e| e.code()), 0))?
        {
            if let TranscriptResultStream::TranscriptEvent(event) = event
                && let Some(transcript) = event.transcript()
            {
                for result in transcript.results() {
                    audio::emit(output, &captions(result))?;
                }
            }
        }
        Ok(())
    };
    audio::duplex(send, receive, wait).await
}

#[cfg(test)]
mod tests;
