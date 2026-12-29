use std::{future::Future, time::Duration};

use iroh::{
    Endpoint, EndpointAddr, PublicKey, Signature,
    endpoint::{Connection, RecvStream, SendStream, presets},
};
use js_sys::{Error, Function, Promise, Uint8Array};
use n0_future::time;
use serde::Serialize;
use tokio::sync::{Mutex, oneshot, watch};
use wasm_bindgen::{JsCast, prelude::*};
use wasm_bindgen_futures::JsFuture;

use crate::{
    CHUNK_SIZE, Grant, Hello, HttpRequest, MAX_BODY, MAX_SOCKET_MESSAGE, Purpose, Request,
    Response, Result, SignIn, SocketKind, SocketMessage,
    pairing::{self, Host, Invitation, Refusal},
    proof_message, protocol_refused, read_json, read_socket_message, transport, write_json,
    write_socket_message,
};

#[path = "wire/coding.rs"]
mod coding;
#[path = "loopback.rs"]
mod loopback;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
type JsResult<T> = std::result::Result<T, JsValue>;

#[derive(Serialize)]
struct InvitationTarget<'a> {
    endpoint_id: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    name: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_at: Option<u64>,
}

fn error(name: &str, message: &str) -> JsValue {
    let error = Error::new(message);
    error.set_name(name);
    error.into()
}

fn transport_error(message: &str) -> JsValue {
    error("IrohTransportError", message)
}

fn invalid_invitation() -> JsValue {
    error("IrohInvitationInvalid", "Invalid pairing link.")
}

fn read_invitation(value: &str) -> JsResult<Invitation> {
    pairing::read_invitation(value).map_err(|_| invalid_invitation())
}

#[wasm_bindgen]
pub fn inspect_invitation(invitation: &str) -> JsResult<String> {
    let invite = read_invitation(invitation)?;
    let target = InvitationTarget {
        endpoint_id: &invite.endpoint_id.to_string(),
        name: invite.name.as_deref(),
        expires_at: invite.expires_at,
    };
    serde_json::to_string(&target).map_err(|_| invalid_invitation())
}

#[wasm_bindgen]
pub fn invitation_host(invitation: &str) -> JsResult<String> {
    let host = read_invitation(invitation)?.host();
    serde_json::to_string(&host).map_err(|_| invalid_invitation())
}

#[wasm_bindgen]
pub async fn pair(
    invitation: String,
    expected_host: String,
    signer: String,
    sign: Function,
    name: Option<String>,
) -> JsResult<()> {
    let invite = read_invitation(&invitation)?;
    let host = invite.host();
    if serde_json::to_string(&host).map_err(|_| invalid_invitation())? != expected_host {
        return Err(invalid_invitation());
    }
    let hello = Hello {
        signer: signer_key(&signer)?,
        purpose: Purpose::Pair {
            code: invite.code,
            name,
        },
    };
    let (endpoint, _) = establish(host, hello, sign, None).await?;
    endpoint.close().await;
    Ok(())
}

#[wasm_bindgen]
pub async fn connect(host: String, signer: String, sign: Function) -> JsResult<IrohClient> {
    reconnect(host, signer, sign, None).await
}

#[wasm_bindgen]
pub struct LocalSocket(loopback::Link);

#[wasm_bindgen]
impl LocalSocket {
    #[wasm_bindgen(constructor)]
    pub fn new() -> Self {
        Self(loopback::Hub::new().attach())
    }

    pub fn receive(&self, data: Uint8Array) {
        if data.length() as usize <= loopback::MAX_PACKET {
            self.0.receive(&data.to_vec());
        }
    }

    pub async fn next(&self) -> Option<Uint8Array> {
        self.0
            .next()
            .await
            .map(|data| Uint8Array::from(data.as_slice()))
    }

    pub fn close(&self) {
        self.0.detach();
    }

    pub async fn connect(
        &self,
        host: String,
        signer: String,
        sign: Function,
    ) -> JsResult<IrohClient> {
        reconnect(host, signer, sign, Some(&self.0)).await
    }
}

async fn reconnect(
    host: String,
    signer: String,
    sign: Function,
    local: Option<&loopback::Link>,
) -> JsResult<IrohClient> {
    let host = pairing::read_host(&host).map_err(|_| invalid_pairing())?;
    let hello = Hello {
        signer: signer_key(&signer)?,
        purpose: Purpose::Connect,
    };
    let (endpoint, connection) = establish(host, hello, sign, local).await?;
    Ok(IrohClient {
        endpoint,
        connection,
    })
}

fn connect_failed() -> JsValue {
    transport_error("Could not connect to the Albedo companion.")
}

fn invalid_pairing() -> JsValue {
    error("IrohCredentialInvalid", "Invalid saved pairing.")
}

fn signer_key(value: &str) -> JsResult<PublicKey> {
    value.parse().map_err(|_| invalid_pairing())
}

async fn sign_proof(sign: Function, message: &[u8]) -> JsResult<Signature> {
    let signed = sign
        .call1(&JsValue::UNDEFINED, &Uint8Array::from(message))?
        .dyn_into::<Promise>()?;
    let bytes = JsFuture::from(signed).await?.dyn_into::<Uint8Array>()?;
    let mut signature = [0; Signature::LENGTH];
    if bytes.length() as usize != signature.len() {
        return Err(invalid_pairing());
    }
    bytes.copy_to(&mut signature);
    Ok(Signature::from_bytes(&signature))
}

async fn establish(
    host: Host,
    hello: Hello,
    sign: Function,
    local: Option<&loopback::Link>,
) -> JsResult<(Endpoint, Connection)> {
    let redeeming = matches!(&hello.purpose, Purpose::Pair { .. });
    let peer = EndpointAddr::new(host.endpoint_id);
    let (builder, address, timeout) = match local {
        Some(link) => (
            Endpoint::builder(presets::Minimal).add_custom_transport(link.hub.clone()),
            peer.with_addrs([iroh::TransportAddr::Custom(link.addr.clone())]),
            Duration::from_millis(500),
        ),
        None => (
            transport::via_relay(&host.relay),
            peer.with_relay_url(host.relay),
            CONNECT_TIMEOUT,
        ),
    };
    let endpoint = builder
        .bind()
        .await
        .map_err(|_| transport_error("Could not start the browser's iroh endpoint."))?;
    let handshake = async {
        let connection = crate::connect_peer(&endpoint, address)
            .await
            .map_err(|failure| {
                if protocol_refused(&failure) {
                    // The page reloads once to pick up the build that matches.
                    error(
                        "IrohProtocolMismatch",
                        "The Albedo companion runs a different version.",
                    )
                } else {
                    transport_error("Could not authenticate to the Albedo companion.")
                }
            })?;
        // The proof is bound to this connection, so it goes out with the
        // request in one message, and the grant comes back one round trip
        // later.
        let message = proof_message(&connection, host.endpoint_id, &hello)
            .map_err(|_| transport_error("Could not bind the browser proof."))?;
        let proof = sign_proof(sign, &message)
            .await
            .map_err(|_| invalid_pairing())?;
        let (mut send, mut recv) = connection
            .open_bi()
            .await
            .map_err(|_| transport_error("Could not open the authentication stream."))?;
        write_json(&mut send, &SignIn { hello, proof })
            .await
            .map_err(|_| transport_error("Could not send the browser proof."))?;
        send.finish()
            .map_err(|_| transport_error("Could not finish the browser proof."))?;
        let grant: Grant = read_json(&mut recv)
            .await
            .map_err(|_| transport_error("Could not read the browser grant."))?;
        Ok::<_, JsValue>((connection, grant))
    };
    match time::timeout(timeout, handshake).await {
        Ok(Ok((connection, Grant::Accepted))) => Ok((endpoint, connection)),
        result => {
            endpoint.close().await;
            match result {
                Ok(Ok((_, grant))) => match pairing::refusal(grant, redeeming) {
                    Some(Refusal::InvitationDenied) => Err(error(
                        "IrohInvitationDenied",
                        "Pairing link expired or has already been used.",
                    )),
                    Some(Refusal::InvitationUsed) => Err(error(
                        "IrohInvitationUsed",
                        "Pairing link has already been used by another app.",
                    )),
                    Some(Refusal::GrantDenied) => Err(error(
                        "IrohGrantDenied",
                        "This browser is no longer paired.",
                    )),
                    None => Err(connect_failed()),
                },
                Ok(Err(reason)) => Err(reason),
                Err(_) => Err(connect_failed()),
            }
        }
    }
}

#[wasm_bindgen]
pub struct IrohClient {
    endpoint: Endpoint,
    connection: Connection,
}

#[wasm_bindgen]
impl IrohClient {
    pub fn request(
        &self,
        method: String,
        path: String,
        headers: &str,
        body: Uint8Array,
    ) -> JsResult<IrohRequest> {
        let body_bytes = body.length() as usize;
        if body_bytes > MAX_BODY {
            return Err(error(
                "IrohRequestTooLarge",
                "Request body exceeds the transport limit.",
            ));
        }
        let mut headers = serde_json::from_str(headers)
            .map_err(|_| transport_error("Invalid request headers."))?;
        coding::ask(&mut headers);
        let request = Request::Http(HttpRequest {
            method,
            path,
            headers,
            body_bytes,
        });
        let exchange = Exchange::start(self.connection.clone(), request, Some(body));
        Ok(IrohRequest {
            exchange,
            body: Mutex::new(None),
        })
    }

    pub fn socket(&self, path: String) -> IrohSocket {
        let exchange = Exchange::start(self.connection.clone(), Request::Socket { path }, None);
        IrohSocket { exchange }
    }

    pub fn close(&self) {
        self.connection.close(0u32.into(), b"");
        let endpoint = self.endpoint.clone();
        wasm_bindgen_futures::spawn_local(async move { endpoint.close().await });
    }

    pub async fn closed(&self) {
        self.connection.closed().await;
    }
}

impl Drop for IrohClient {
    fn drop(&mut self) {
        self.close();
    }
}

struct Opened {
    response: Response,
    recv: RecvStream,
    send: Option<SendStream>,
}

struct Exchange {
    compressed: bool,
    cancel: watch::Sender<bool>,
    opening: Mutex<Option<oneshot::Receiver<JsResult<Opened>>>>,
    inbound: Mutex<Option<RecvStream>>,
    outbound: Mutex<Option<SendStream>>,
}

impl Exchange {
    fn start(connection: Connection, request: Request, body: Option<Uint8Array>) -> Self {
        let (cancel, _) = watch::channel(false);
        let (sender, receiver) = oneshot::channel();
        let signal = cancel.clone();
        let compressed = crate::compressed(&connection);
        wasm_bindgen_futures::spawn_local(async move {
            let start = async {
                let (mut send, mut recv) = connection.open_bi().await?;
                write_json(&mut send, &request).await?;
                let (response, send) = match request {
                    Request::Http(http) => {
                        let body = body.ok_or("missing HTTP request body")?;
                        let framed = compressed && !crate::wire::encoded(&http.headers);
                        let response = read_json(&mut recv);
                        tokio::pin!(response);
                        // The upstream may reject a request before reading its body.
                        // Keep the header read alive even when the upload stops first.
                        let response = tokio::select! {
                            result = &mut response => result?,
                            _ = upload_body(&mut send, body, framed) => response.await?,
                        };
                        (response, None)
                    }
                    Request::Socket { .. } => (read_json(&mut recv).await?, Some(send)),
                };
                Ok::<_, Box<dyn std::error::Error + Send + Sync>>(Opened {
                    response,
                    recv,
                    send,
                })
            };
            let result = until_cancel(&signal, start).await.and_then(|value| {
                value.map_err(|_| transport_error("The Albedo request could not open."))
            });
            let _ = sender.send(result);
        });
        Self {
            compressed,
            cancel,
            opening: Mutex::new(Some(receiver)),
            inbound: Mutex::new(None),
            outbound: Mutex::new(None),
        }
    }

    async fn ready(&self) -> JsResult<Response> {
        if *self.cancel.borrow() {
            return Err(aborted());
        }
        let receiver = self
            .opening
            .lock()
            .await
            .take()
            .ok_or_else(|| transport_error("The response has already been taken or closed."))?;
        let opened = receiver
            .await
            .map_err(|_| transport_error("The connection closed before the response."))??;
        let mut inbound = self.inbound.lock().await;
        let mut outbound = self.outbound.lock().await;
        if *self.cancel.borrow() {
            return Err(aborted());
        }
        *inbound = Some(opened.recv);
        *outbound = opened.send;
        Ok(opened.response)
    }

    async fn receive<T>(
        &self,
        read: impl AsyncFnOnce(&mut RecvStream) -> Result<Option<T>>,
    ) -> JsResult<Option<T>> {
        let mut inbound = self.inbound.lock().await;
        if *self.cancel.borrow() {
            return Err(aborted());
        }
        let Some(recv) = inbound.as_mut() else {
            return Ok(None);
        };
        let result = until_cancel(&self.cancel, read(recv))
            .await
            .and_then(|value| {
                value.map_err(|_| transport_error("The Albedo response stream ended unexpectedly."))
            });
        if !matches!(result, Ok(Some(_))) {
            inbound.take();
        }
        result
    }

    async fn send(&self, write: impl AsyncFnOnce(&mut SendStream) -> Result<()>) -> JsResult<()> {
        let mut outbound = self.outbound.lock().await;
        let send = outbound
            .as_mut()
            .ok_or_else(|| transport_error("The Albedo socket is closed."))?;
        let result = until_cancel(&self.cancel, write(send))
            .await
            .and_then(|value| {
                value.map_err(|_| transport_error("The Albedo socket write failed."))
            });
        if result.is_err() {
            outbound.take();
        }
        result
    }

    /// Reads the next decoded body chunk from `body`, or returns `Ok(None)`
    /// before the response opens unless this exchange was canceled.
    async fn read_body(&self, body: Option<&mut coding::Body>) -> JsResult<Option<Vec<u8>>> {
        let Some(body) = body else {
            // The response has not opened, so there is no body yet.
            return if *self.cancel.borrow() {
                Err(aborted())
            } else {
                Ok(None)
            };
        };
        let mut source = self;
        match body.read(&mut source).await {
            Ok(bytes) => Ok(bytes),
            Err(coding::Stop::Canceled) => Err(aborted()),
            Err(coding::Stop::Invalid) => {
                self.close();
                Err(transport_error("The Albedo response could not be decoded."))
            }
            Err(coding::Stop::Source(error)) => Err(error),
            Err(coding::Stop::Failed) => Err(transport_error(
                "The Albedo response stream ended unexpectedly.",
            )),
        }
    }

    fn close(&self) {
        self.cancel.send_replace(true);
        // A pending read or write clears its handle when it observes cancellation.
        if let Ok(mut inbound) = self.inbound.try_lock() {
            inbound.take();
        }
        if let Ok(mut outbound) = self.outbound.try_lock() {
            outbound.take();
        }
        if let Ok(mut opening) = self.opening.try_lock() {
            opening.take();
        }
    }
}

async fn upload_body(send: &mut SendStream, body: Uint8Array, framed: bool) -> Result<()> {
    for start in (0..body.length()).step_by(CHUNK_SIZE) {
        // A compressible upload can fit in the send buffer without yielding to cancel.
        if framed && start != 0 && (start as usize).is_multiple_of(coding::PAUSE_BYTES) {
            time::sleep(Duration::ZERO).await;
        }
        let end = (start + CHUNK_SIZE as u32).min(body.length());
        let chunk = body.subarray(start, end).to_vec();
        crate::wire::write_body_chunk(send, &chunk, framed).await?;
    }
    send.finish()?;
    Ok(())
}

fn aborted() -> JsValue {
    error("AbortError", "The Albedo request was canceled.")
}

async fn until_cancel<T>(
    cancel: &watch::Sender<bool>,
    future: impl Future<Output = T>,
) -> JsResult<T> {
    let mut cancel = cancel.subscribe();
    tokio::select! {
        biased;
        _ = cancel.wait_for(|cancelled| *cancelled) => Err(aborted()),
        value = future => Ok(value),
    }
}

#[wasm_bindgen]
pub struct IrohRequest {
    exchange: Exchange,
    /// Removes wire framing or HTTP zstd coding after the response opens.
    body: Mutex<Option<coding::Body>>,
}

#[wasm_bindgen]
impl IrohRequest {
    pub async fn response(&self) -> JsResult<String> {
        let mut response = self.exchange.ready().await?;
        *self.body.lock().await = Some(coding::Body::new(
            &mut response.headers,
            self.exchange.compressed,
        ));
        serde_json::to_string(&response)
            .map_err(|_| transport_error("Invalid Albedo response headers."))
    }

    pub async fn read(&self) -> JsResult<Option<Uint8Array>> {
        let mut body = self.body.lock().await;
        let bytes = self.exchange.read_body(body.as_mut()).await?;
        Ok(bytes.map(|bytes| Uint8Array::from(&bytes[..])))
    }

    pub fn cancel(&self) {
        self.exchange.close();
        // A pending read drops the body's decoder when it observes the cancel.
        if let Ok(mut body) = self.body.try_lock() {
            body.take();
        }
    }
}

impl coding::Source for &Exchange {
    type Error = JsValue;

    async fn receive(&mut self, framed: bool) -> JsResult<Option<Vec<u8>>> {
        (*self)
            .receive(async |recv| crate::wire::read_body_chunk(recv, framed, CHUNK_SIZE).await)
            .await
    }

    fn canceled(&self) -> bool {
        *self.cancel.borrow()
    }
    /// A timer task, unlike a resolved promise, lets the browser handle
    /// input and paint before decoding goes on.
    async fn pause(&mut self) {
        time::sleep(Duration::ZERO).await;
    }
}

impl Drop for IrohRequest {
    fn drop(&mut self) {
        self.cancel();
    }
}

#[wasm_bindgen]
pub struct IrohSocket {
    exchange: Exchange,
}

#[wasm_bindgen]
impl IrohSocket {
    pub async fn ready(&self) -> JsResult<()> {
        let response = self.exchange.ready().await?;
        if response.status != 101 {
            self.close();
            return Err(transport_error("The Albedo socket was refused."));
        }
        Ok(())
    }

    pub async fn send(&self, data: JsValue) -> JsResult<()> {
        let (kind, data) = if let Some(text) = data.as_string() {
            (SocketKind::Text, text.into_bytes())
        } else if let Ok(bytes) = data.dyn_into::<Uint8Array>() {
            if bytes.length() > MAX_SOCKET_MESSAGE as u32 {
                return Err(transport_error("Albedo socket message is too large."));
            }
            (SocketKind::Binary, bytes.to_vec())
        } else {
            return Err(transport_error("Expected text or a Uint8Array."));
        };
        if data.len() > MAX_SOCKET_MESSAGE {
            return Err(transport_error("Albedo socket message is too large."));
        }

        self.exchange
            .send(async |send| {
                write_socket_message(send, kind, &data, self.exchange.compressed).await
            })
            .await
    }

    pub async fn read(&self) -> JsResult<JsValue> {
        let message = self
            .exchange
            .receive(async |recv| {
                Ok(read_socket_message(recv, self.exchange.compressed)
                    .await?
                    .map(|message| match message {
                        SocketMessage::Text(text) => JsValue::from_str(&text),
                        SocketMessage::Binary(bytes) => Uint8Array::from(bytes.as_slice()).into(),
                    }))
            })
            .await?;
        Ok(message.unwrap_or(JsValue::UNDEFINED))
    }

    pub fn close(&self) {
        self.exchange.close();
    }
}

impl Drop for IrohSocket {
    fn drop(&mut self) {
        self.close();
    }
}
