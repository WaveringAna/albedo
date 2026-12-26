//! Frames: a four-byte big-endian length, then one JSON object.

use serde::{Deserialize, Serialize};
use std::io::{self, Read, Stdout, Write};
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::mpsc::Sender;

pub const MAX_FRAME: usize = 32 * 1024 * 1024;

/// What the main thread acts on, in the order it happened.
pub enum Input {
    Request(Request),
    /// The input ended between frames.
    Ended,
    /// A frame does not follow the protocol.
    Invalid,
    /// Nobody reads the output any more.
    OutputClosed,
    /// The last loaded model was unloaded.
    Idle,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    Run(Job),
    Cancel { id: u64 },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Job {
    pub id: u64,
    pub model: Spec,
    pub text: String,
}

/// A model and how to cut text for it. Requests with equal specs share one
/// loaded model.
#[derive(Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Spec {
    pub onnx: PathBuf,
    pub tokenizer: PathBuf,
    /// Tokens in one window, counting the tokens the tokenizer adds.
    pub window: usize,
    /// Tokens that each window repeats from the one before it.
    pub overlap: usize,
}

#[derive(Serialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum Event {
    Ready { protocol: u32 },
    Window(Window),
    Done { id: u64 },
    Cancelled { id: u64 },
    Error { id: u64, code: Code },
    Fatal { code: Code },
}

#[derive(Serialize)]
pub struct Window {
    pub id: u64,
    /// The range of the text this window read, in Unicode scalar values.
    pub start: usize,
    pub end: usize,
    #[serde(flatten)]
    pub found: Found,
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Found {
    /// From a token classifier: `[index, start, end, label]` for each token
    /// whose label is not 0. The index counts the window's tokens that cover
    /// text, so a gap between two indexes means label 0 came between them.
    Tokens(Vec<(usize, usize, usize, usize)>),
    /// From a text classifier: the raw output for each label.
    Scores(Vec<f32>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Code {
    /// The request does not follow the protocol, or reuses a running id.
    InvalidRequest,
    /// The model or tokenizer file is absent.
    ModelMissing,
    /// The files do not load as a model this program can run.
    ModelInvalid,
    /// The model loaded but could not read this text.
    RunFailed,
    /// ONNX Runtime could not be loaded.
    RuntimeMissing,
}

/// Reads one request. `None` is a clean end of input between frames.
pub fn read(input: &mut impl Read) -> io::Result<Option<Request>> {
    let mut header = [0; 4];
    if input.read(&mut header[..1])? == 0 {
        return Ok(None);
    }
    input.read_exact(&mut header[1..])?;
    let size = u32::from_be_bytes(header) as usize;
    if size > MAX_FRAME {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut body = vec![0; size];
    input.read_exact(&mut body)?;
    Ok(Some(serde_json::from_slice(&body)?))
}

/// Writes whole frames from any thread.
pub struct Output {
    writer: Mutex<Stdout>,
    inputs: Sender<Input>,
}

impl Output {
    /// `inputs` hears when the reader of the output has gone.
    pub fn stdout(inputs: Sender<Input>) -> Output {
        Output {
            writer: Mutex::new(io::stdout()),
            inputs,
        }
    }

    pub fn send(&self, event: &Event) {
        let body = serde_json::to_vec(event).expect("events always encode");
        let mut frame = (body.len() as u32).to_be_bytes().to_vec();
        frame.extend(body);
        let mut writer = self.writer.lock().unwrap();
        let sent = writer.write_all(&frame).and_then(|()| writer.flush());
        if sent.is_err() {
            // Fails only when the main thread is already stopping.
            let _ = self.inputs.send(Input::OutputClosed);
        }
    }
}
