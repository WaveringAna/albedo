//! `albedo-iroh desktop` reconnects one saved browser to one companion.
//! The renderer signs the proof. No private signing key crosses the pipe.

use std::time::Duration;

use albedo_iroh::{
    CHUNK_SIZE, Grant, Hello, MAX_BODY, MAX_SOCKET_MESSAGE, Purpose, Request, Response, SignIn,
    SocketKind, SocketMessage, pairing, proof_message, protocol_refused, read_json,
    read_socket_message, write_json, write_socket_message,
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use iroh::{
    Endpoint, EndpointAddr, Signature,
    endpoint::{Connection, RecvStream, SendStream},
};
use serde::Serialize;
use tokio::{sync::mpsc, time::timeout};

#[path = "wire/coding.rs"]
pub(crate) mod coding;
mod ipc;
#[cfg(test)]
mod transport_test;

pub(crate) use ipc::run;
use ipc::{Command, Event, Input, Output};

#[derive(Clone, Copy, Debug, Serialize)]
struct Failure {
    name: &'static str,
    message: &'static str,
}

type Result<T> = std::result::Result<T, Failure>;

const fn transport(message: &'static str) -> Failure {
    Failure {
        name: "IrohTransportError",
        message,
    }
}

const INVALID_PAIRING: Failure = Failure {
    name: "IrohCredentialInvalid",
    message: "Invalid saved pairing.",
};
const CONNECT_FAILED: Failure = transport("Could not connect to the Albedo companion.");
const OPEN_FAILED: Failure = transport("The Albedo request could not open.");
const READ_FAILED: Failure = transport("The Albedo response stream ended unexpectedly.");
const WRITE_FAILED: Failure = transport("The Albedo socket write failed.");

async fn session(input: &mut Input, output: &Output) -> Result<()> {
    let Some(Command::Connect { host, signer }) = input.recv().await else {
        return Err(CONNECT_FAILED);
    };
    let host = pairing::read_host(&host).map_err(|_| INVALID_PAIRING)?;
    let hello = Hello {
        signer: signer.parse().map_err(|_| INVALID_PAIRING)?,
        purpose: Purpose::Connect,
    };
    let endpoint = albedo_iroh::transport::via_relay(&host.relay)
        .bind()
        .await
        .map_err(|_| transport("Could not start the desktop iroh endpoint."))?;
    let address = EndpointAddr::new(host.endpoint_id).with_relay_url(host.relay);
    let handshake = connect(&endpoint, address, hello, input, output);
    let result = match timeout(Duration::from_secs(20), handshake).await {
        Ok(Ok(connection)) => ipc::multiplex(&connection, input, output).await,
        Ok(Err(error)) => Err(error),
        Err(_) => Err(CONNECT_FAILED),
    };
    endpoint.close().await;
    result
}

async fn connect(
    endpoint: &Endpoint,
    address: EndpointAddr,
    hello: Hello,
    input: &mut Input,
    output: &Output,
) -> Result<Connection> {
    let daemon = address.id;
    let connection = tokio::select! {
        _ = input.recv() => return Err(CONNECT_FAILED),
        result = albedo_iroh::connect_peer(endpoint, address) => result.map_err(|failure| {
            if protocol_refused(&failure) {
                Failure {
                    name: "IrohProtocolMismatch",
                    message: "The Albedo companion runs a different version.",
                }
            } else {
                transport("Could not authenticate to the Albedo companion.")
            }
        })?,
    };
    let message = proof_message(&connection, daemon, &hello)
        .map_err(|_| transport("Could not bind the browser proof."))?;
    let data = STANDARD.encode(message);
    output.send(Event::Sign { data }).await?;
    let Some(Command::Proof { data }) = input.recv().await else {
        return Err(CONNECT_FAILED);
    };
    let bytes = STANDARD.decode(data).map_err(|_| INVALID_PAIRING)?;
    let proof = Signature::from_bytes(bytes.as_slice().try_into().map_err(|_| INVALID_PAIRING)?);
    let (mut send, mut recv) = connection
        .open_bi()
        .await
        .map_err(|_| transport("Could not open the authentication stream."))?;
    write_json(&mut send, &SignIn { hello, proof })
        .await
        .map_err(|_| transport("Could not send the browser proof."))?;
    send.finish()
        .map_err(|_| transport("Could not finish the browser proof."))?;
    let grant: Grant = read_json(&mut recv)
        .await
        .map_err(|_| transport("Could not read the browser grant."))?;
    if grant != Grant::Accepted {
        return Err(match pairing::refusal(grant, false) {
            Some(pairing::Refusal::GrantDenied) => Failure {
                name: "IrohGrantDenied",
                message: "This browser is no longer paired.",
            },
            _ => CONNECT_FAILED,
        });
    }
    output.send(Event::Connected).await?;
    Ok(connection)
}

async fn exchange(
    connection: &Connection,
    id: u64,
    mut request: Request,
    reads: mpsc::Receiver<()>,
    writes: Input,
    output: &Output,
) -> Result<()> {
    if let Request::Http(request) = &mut request {
        if request.body_bytes > MAX_BODY {
            return Err(Failure {
                name: "IrohRequestTooLarge",
                message: "Request body exceeds the transport limit.",
            });
        }
        coding::ask(&mut request.headers);
    }
    let (mut send, mut recv) = connection.open_bi().await.map_err(|_| OPEN_FAILED)?;
    write_json(&mut send, &request)
        .await
        .map_err(|_| OPEN_FAILED)?;
    let compressed = albedo_iroh::compressed(connection);
    match request {
        Request::Http(http) => {
            let framed = compressed && !albedo_iroh::wire::encoded(&http.headers);
            // Upstream can stop the upload and return an early response.
            // Never restart a header read that has consumed part of a frame.
            let response: Response = {
                let header = read_json(&mut recv);
                tokio::pin!(header);
                tokio::select! {
                    result = &mut header => result,
                    result = upload(send, http.body_bytes, framed, id, writes, output) => {
                        result?;
                        header.await
                    }
                }
                .map_err(|_| OPEN_FAILED)?
            };
            http_read(recv, id, reads, response, output, compressed).await
        }
        Request::Socket { .. } => {
            let response: Response = read_json(&mut recv).await.map_err(|_| OPEN_FAILED)?;
            if response.status != 101 {
                return Err(transport("The Albedo socket was refused."));
            }
            output.send(Event::Response { id, response }).await?;
            tokio::select! {
                result = socket_read(recv, id, reads, output, compressed) => result,
                result = socket_write(send, id, writes, output, compressed) => result,
            }
        }
    }
}

async fn http_read(
    mut recv: RecvStream,
    id: u64,
    mut reads: mpsc::Receiver<()>,
    mut response: Response,
    output: &Output,
    compressed: bool,
) -> Result<()> {
    let mut body = coding::Body::new(&mut response.headers, compressed);
    output.send(Event::Response { id, response }).await?;
    while reads.recv().await.is_some() {
        let bytes = body.read(&mut recv).await.map_err(|error| match error {
            coding::Stop::Invalid => transport("The Albedo response could not be decoded."),
            _ => READ_FAILED,
        })?;
        let Some(bytes) = bytes else { break };
        // The last zstd block can release the decoder's whole window.
        for (index, chunk) in bytes.chunks(MAX_SOCKET_MESSAGE).enumerate() {
            if index != 0 && reads.recv().await.is_none() {
                return Ok(());
            }
            let data = STANDARD.encode(chunk);
            output
                .send(Event::Chunk {
                    id,
                    data,
                    text: None,
                })
                .await?;
        }
    }
    Ok(())
}

async fn upload(
    mut send: SendStream,
    mut remaining: usize,
    framed: bool,
    id: u64,
    mut writes: Input,
    output: &Output,
) -> Result<()> {
    while remaining > 0 {
        output.send(Event::Upload { id }).await?;
        let Some(Command::Body { data, .. }) = writes.recv().await else {
            return Err(OPEN_FAILED);
        };
        let bytes = STANDARD.decode(data).map_err(|_| OPEN_FAILED)?;
        if bytes.is_empty() || bytes.len() > remaining.min(MAX_SOCKET_MESSAGE) {
            return Err(OPEN_FAILED);
        }
        remaining -= bytes.len();
        if albedo_iroh::wire::write_body_chunk(&mut send, &bytes, framed)
            .await
            .is_err()
        {
            return Ok(());
        }
    }
    let _ = send.finish();
    Ok(())
}

impl coding::Source for RecvStream {
    type Error = Box<dyn std::error::Error + Send + Sync>;

    async fn receive(&mut self, framed: bool) -> albedo_iroh::Result<Option<Vec<u8>>> {
        albedo_iroh::wire::read_body_chunk(self, framed, CHUNK_SIZE).await
    }

    fn canceled(&self) -> bool {
        // Aborting the stream task drops the entire decoder and source.
        false
    }

    async fn pause(&mut self) {
        tokio::task::yield_now().await;
    }
}

async fn socket_read(
    mut recv: RecvStream,
    id: u64,
    mut reads: mpsc::Receiver<()>,
    output: &Output,
    compressed: bool,
) -> Result<()> {
    while reads.recv().await.is_some() {
        let (text, data) = match read_socket_message(&mut recv, compressed)
            .await
            .map_err(|_| READ_FAILED)?
        {
            Some(SocketMessage::Text(value)) => (Some(true), STANDARD.encode(value)),
            Some(SocketMessage::Binary(bytes)) => (Some(false), STANDARD.encode(bytes)),
            None => break,
        };
        output.send(Event::Chunk { id, data, text }).await?;
    }
    Ok(())
}

async fn socket_write(
    mut send: SendStream,
    id: u64,
    mut writes: Input,
    output: &Output,
    compressed: bool,
) -> Result<()> {
    while let Some(Command::Send { data, text, .. }) = writes.recv().await {
        let bytes = STANDARD.decode(data).map_err(|_| WRITE_FAILED)?;
        if bytes.len() > MAX_SOCKET_MESSAGE {
            return Err(transport("Albedo socket message is too large."));
        }
        let kind = if text {
            SocketKind::Text
        } else {
            SocketKind::Binary
        };
        write_socket_message(&mut send, kind, &bytes, compressed)
            .await
            .map_err(|_| WRITE_FAILED)?;
        output.send(Event::Sent { id }).await?;
    }
    Ok(())
}
