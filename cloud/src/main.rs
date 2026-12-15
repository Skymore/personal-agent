//! On-demand helper. Audio, text and service keys travel through private pipes.
mod assembly;
mod audio;
mod aws;
mod openai;

use std::io::{self, BufRead, Read, Write};
use std::process::ExitCode;
use std::time::Duration;
use tokio::time::timeout;

const STREAM_WAIT: Duration = Duration::from_secs(15);
const TEXT_WAIT: Duration = Duration::from_secs(90);

// Provider errors may contain meeting text. Only publish the agreed exit status.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
enum Failure {
    Service = 1,
    Truncated = 3,
    NoAnswer = 4,
    Auth = 5,
    Limit = 6,
    Timeout = 7,
    Config = 8,
}

type Result<T> = std::result::Result<T, Failure>;

impl Failure {
    fn http(code: u16) -> Self {
        match code {
            401 | 403 => Self::Auth,
            429 => Self::Limit,
            _ => Self::Service,
        }
    }
}

impl From<tokio::time::error::Elapsed> for Failure {
    fn from(_: tokio::time::error::Elapsed) -> Self {
        Self::Timeout
    }
}

#[derive(Default)]
struct Options {
    region: String,
    profile: String,
    language: String,
    speakers: bool,
    session: bool,
    model: String,
    command: String,
}

impl Options {
    fn parse(mut args: impl Iterator<Item = String>) -> Result<Self> {
        let mut options = Self {
            language: "auto".into(),
            ..Self::default()
        };
        while let Some(flag) = args.next() {
            let field = match flag.as_str() {
                "-region" => &mut options.region,
                "-profile" => &mut options.profile,
                "-model" => &mut options.model,
                "-language" => &mut options.language,
                "-session" => {
                    options.session = true;
                    continue;
                }
                "-speakers" => {
                    options.speakers = true;
                    continue;
                }
                "transcribe" | "converse" | "openai" | "assemblyai" if args.next().is_none() => {
                    options.command = flag;
                    return Ok(options);
                }
                _ => return Err(Failure::Service),
            };
            *field = args.next().ok_or(Failure::Service)?;
        }
        Err(Failure::Service)
    }
}

enum TextClient {
    Bedrock(aws_sdk_bedrockruntime::Client),
    OpenAI(reqwest::Client),
}

impl TextClient {
    async fn request(&self, model: &str, input: String, session: bool) -> Result<String> {
        let request = async {
            match self {
                Self::Bedrock(client) => {
                    // In a session the prompt is a JSON string so it can span multiple lines.
                    let prompt = if session {
                        serde_json::from_str(&input).map_err(|_| Failure::Service)?
                    } else {
                        input
                    };
                    aws::converse(client, model, prompt).await
                }
                Self::OpenAI(client) => {
                    openai::respond(client, openai::ENDPOINT, model, &input).await
                }
            }
        };
        timeout(TEXT_WAIT, request).await?
    }

    async fn serve(&self, options: &Options) -> Result<()> {
        if !options.session {
            let mut input = String::new();
            io::stdin()
                .read_to_string(&mut input)
                .map_err(|_| Failure::Service)?;
            let answer = self.request(&options.model, input, false).await?;
            return io::stdout()
                .write_all(answer.as_bytes())
                .map_err(|_| Failure::Service);
        }
        // One request in flight per track. Reuse the SDK client, never the conversation.
        use tokio::io::AsyncBufReadExt;
        let mut lines = tokio::io::BufReader::new(tokio::io::stdin()).lines();
        while let Some(line) = lines.next_line().await.map_err(|_| Failure::Service)? {
            let reply = match self.request(&options.model, line, true).await {
                Ok(text) => serde_json::json!({"status":0, "text":text}),
                Err(error) => serde_json::json!({"status":error as u8}),
            };
            writeln!(io::stdout(), "{reply}").map_err(|_| Failure::Service)?;
        }
        Ok(())
    }
}

async fn run(options: Options) -> Result<()> {
    match options.command.as_str() {
        "assemblyai" => {
            let mut input = io::BufReader::new(io::stdin());
            let mut key = String::new();
            input.read_line(&mut key).map_err(|_| Failure::Auth)?;
            if !key.ends_with('\n') || key.trim().is_empty() {
                return Err(Failure::Auth);
            }
            assembly::stream(
                assembly::ENDPOINT,
                &options,
                key.trim(),
                audio::frames(input),
                STREAM_WAIT,
                &mut io::stdout(),
            )
            .await
        }
        "openai" => TextClient::OpenAI(openai::client()?).serve(&options).await,
        "transcribe" => {
            let config = timeout(STREAM_WAIT, aws::load(&options)).await??;
            aws::transcribe(
                &config,
                &options,
                audio::frames(io::stdin()),
                STREAM_WAIT,
                &mut io::stdout(),
            )
            .await
        }
        "converse" => {
            let config = timeout(TEXT_WAIT, aws::load(&options)).await??;
            TextClient::Bedrock(aws_sdk_bedrockruntime::Client::new(&config))
                .serve(&options)
                .await
        }
        _ => Err(Failure::Service),
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let result = match Options::parse(std::env::args().skip(1)) {
        Ok(options) => run(options).await,
        Err(error) => Err(error),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => ExitCode::from(error as u8),
    }
}
