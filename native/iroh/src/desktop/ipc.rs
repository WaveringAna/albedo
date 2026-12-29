//! Electron owns stream ids until the process exits. A read grants one chunk,
//! and an upload or sent notice grants one write on the same id.

use std::{
    collections::HashMap,
    io::{self, BufRead, Read},
};

use albedo_iroh::{HttpRequest, Request, Response, Result};
use iroh::endpoint::Connection;
use serde::{Deserialize, Serialize};
use tokio::{
    io::AsyncWriteExt,
    sync::mpsc,
    task::{AbortHandle, JoinSet},
};

use super::{Failure, exchange, session, transport};

const MAX_LINE: usize = 2 << 20;
const MAX_STREAMS: usize = 128;

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub(super) enum Command {
    Connect {
        host: String,
        signer: String,
    },
    Proof {
        data: String,
    },
    Request {
        id: u64,
        #[serde(flatten)]
        request: HttpRequest,
    },
    Socket {
        id: u64,
        path: String,
    },
    Body {
        id: u64,
        data: String,
    },
    Send {
        id: u64,
        data: String,
        text: bool,
    },
    Read {
        id: u64,
    },
    Cancel {
        id: u64,
    },
}

#[derive(Debug, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub(super) enum Event {
    Sign {
        data: String,
    },
    Connected,
    Upload {
        id: u64,
    },
    Response {
        id: u64,
        #[serde(flatten)]
        response: Response,
    },
    Chunk {
        id: u64,
        data: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        text: Option<bool>,
    },
    Sent {
        id: u64,
    },
    End {
        id: u64,
    },
    Error {
        #[serde(skip_serializing_if = "Option::is_none")]
        id: Option<u64>,
        #[serde(flatten)]
        error: Failure,
    },
}

pub(super) type Input = mpsc::Receiver<Command>;
pub(super) type Output = mpsc::Sender<Event>;

impl<T> From<mpsc::error::SendError<T>> for Failure {
    fn from(_: mpsc::error::SendError<T>) -> Self {
        Self {
            name: "IrohTransportError",
            message: "The desktop connection closed.",
        }
    }
}

pub(crate) async fn run() -> Result<()> {
    let (commands, mut input) = mpsc::channel(4);
    // Tokio's stdin waits for a blocked read at shutdown. A detached reader
    // lets a closed QUIC connection end the process with the pipe still open.
    std::thread::spawn(move || read_commands(io::stdin().lock(), commands));
    let (output, events) = mpsc::channel(4);
    let serve = async move {
        if let Err(error) = session(&mut input, &output).await {
            output.send(Event::Error { id: None, error }).await?;
        }
        Ok(())
    };
    tokio::try_join!(write_events(events), serve)?;
    Ok(())
}

fn read_commands(mut reader: impl BufRead, commands: mpsc::Sender<Command>) {
    let mut bytes = Vec::new();
    loop {
        bytes.clear();
        let mut line = reader.by_ref().take(MAX_LINE as u64 + 1);
        if line.read_until(b'\n', &mut bytes).is_err() || bytes.last() != Some(&b'\n') {
            return;
        }
        let Ok(command) = serde_json::from_slice(&bytes) else {
            return;
        };
        if commands.blocking_send(command).is_err() {
            return;
        }
    }
}

#[cfg(test)]
#[test]
fn command_lines_require_newline_and_bound_before_parsing() {
    let command = br#"{"type":"read","id":2}"#;
    for length in [MAX_LINE, MAX_LINE + 1] {
        let mut bytes = command.to_vec();
        bytes.resize(length, b' ');
        bytes.push(b'\n');
        bytes.extend_from_slice(command);
        let (commands, mut input) = mpsc::channel(3);
        read_commands(bytes.as_slice(), commands);
        if length == MAX_LINE {
            assert!(matches!(input.try_recv(), Ok(Command::Read { id: 2 })));
        }
        assert!(input.try_recv().is_err());
    }
}

async fn write_events(mut events: mpsc::Receiver<Event>) -> Result<()> {
    let mut stdout = tokio::io::stdout();
    while let Some(event) = events.recv().await {
        let mut bytes = serde_json::to_vec(&event)?;
        if bytes.len() > MAX_LINE {
            return Err("desktop reply exceeds line limit".into());
        }
        bytes.push(b'\n');
        stdout.write_all(&bytes).await?;
        stdout.flush().await?;
    }
    Ok(())
}

struct Stream {
    read: mpsc::Sender<()>,
    write: mpsc::Sender<Command>,
    task: AbortHandle,
}

const INVALID: Failure = transport("Invalid desktop transport command.");

pub(super) async fn multiplex(
    connection: &Connection,
    input: &mut Input,
    output: &Output,
) -> super::Result<()> {
    let mut streams = HashMap::<u64, Stream>::new();
    let mut tasks = JoinSet::new();
    loop {
        let command = tokio::select! {
            biased;
            _ = connection.closed() => return Ok(()),
            Some(done) = tasks.join_next() => {
                match done {
                    Ok(id) => { streams.remove(&id); }
                    Err(error) if error.is_cancelled() => (),
                    Err(_) => return Err(transport("The Albedo request failed.")),
                }
                continue;
            }
            command = input.recv() => match command {
                Some(command) => command,
                None => return Ok(()),
            },
        };
        let (id, request) = match command {
            Command::Request { id, request } => (id, Request::Http(request)),
            Command::Socket { id, path } => (id, Request::Socket { path }),
            Command::Cancel { id } => {
                if let Some(stream) = streams.remove(&id) {
                    stream.task.abort();
                }
                continue;
            }
            Command::Read { id } => {
                if let Some(stream) = streams.get(&id) {
                    forward(&stream.read, ())?;
                }
                continue;
            }
            Command::Body { id, .. } | Command::Send { id, .. } => {
                if let Some(stream) = streams.get(&id) {
                    forward(&stream.write, command)?;
                }
                continue;
            }
            _ => return Err(INVALID),
        };
        if streams.contains_key(&id) {
            return Err(INVALID);
        }
        if tasks.len() >= MAX_STREAMS {
            let error = transport("Too many concurrent Albedo requests.");
            output
                .send(Event::Error {
                    id: Some(id),
                    error,
                })
                .await?;
            continue;
        }
        let (read, reads) = mpsc::channel(1);
        let (write, writes) = mpsc::channel(1);
        let output = output.clone();
        let connection = connection.clone();
        let task = tasks.spawn(async move {
            let event = match exchange(&connection, id, request, reads, writes, &output).await {
                Ok(()) => Event::End { id },
                Err(error) => Event::Error {
                    id: Some(id),
                    error,
                },
            };
            let _ = output.send(event).await;
            id
        });
        streams.insert(id, Stream { read, write, task });
    }
}

// A write can cross an early response. Never wait for a busy stream in the
// dispatcher: it might need a cancel that is still in the input pipe.
fn forward<T>(sender: &mpsc::Sender<T>, value: T) -> super::Result<()> {
    match sender.try_send(value) {
        Ok(()) | Err(mpsc::error::TrySendError::Closed(_)) => Ok(()),
        Err(mpsc::error::TrySendError::Full(_)) => Err(INVALID),
    }
}
