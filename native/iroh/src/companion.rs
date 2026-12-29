use std::{
    collections::{HashMap, VecDeque},
    env, fs,
    future::Future,
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use albedo_iroh::{
    ALPN, Grant, Purpose, Request, Result, SignIn, parse_relay, read_json, verify_proof, write_json,
};
use futures_util::FutureExt;
use iroh::{
    Endpoint, EndpointId, RelayMode, RelayUrl, SecretKey,
    endpoint::{Connection, QuicTransportConfig, RecvStream, SendStream, VarInt, presets},
};
use reqwest::StatusCode;
use serde::{Deserialize, Serialize};
use tokio::{
    signal::unix::{SignalKind, signal},
    sync::{AcquireError, OwnedSemaphorePermit, Semaphore, oneshot, watch},
    time::{self, Instant},
};

#[path = "local_listener.rs"]
mod local_listener;
#[path = "loopback.rs"]
mod loopback;
#[path = "upstream.rs"]
mod upstream;
use upstream::Daemon;

#[cfg(test)]
#[path = "transport_test.rs"]
mod transport_test;

const GRANT_TIMEOUT: Duration = Duration::from_secs(2);
const PROTOCOL_TIMEOUT: Duration = Duration::from_secs(15);
/// Time from accepting a connection to answering it: the QUIC handshake, the
/// possession proof, the daemon's decision, and writing the grant.
const ADMISSION_TIMEOUT: Duration = Duration::from_secs(5);
/// Extra time for the peer to read a refusal before the connection closes.
/// Closing discards unsent stream data, so without it a peer that was refused
/// near the deadline would see a reset instead of the grant. The admission
/// slot is free again before this wait starts, so it does not count against
/// the line.
const ACKNOWLEDGEMENT_GRACE: Duration = Duration::from_secs(1);
/// Pacing for the daemon callbacks that peers without a grant can trigger. A
/// proof for a fresh key costs nothing, so without this a peer could drive the
/// daemon's pairing actor as fast as it completes handshakes. The burst covers
/// several browsers reconnecting at once.
const CALLBACK_INTERVAL: Duration = Duration::from_millis(250);
const CALLBACK_BURST: u32 = 8;
const MEMBERSHIP_POLL: Duration = Duration::from_secs(1);
/// How long a retiring companion gives the answer it drains, from the
/// daemon's retirement signal, to reach the browser: the daemon's answer, its
/// headers and body written, and the browser's acknowledgement of every byte.
/// It confirms delivery when that happens, or when this runs out. The daemon
/// closes the companion when it hears back, and closing discards data still
/// in flight. The daemon's own deadline is longer than this.
const DELIVERY_WAIT: Duration = Duration::from_secs(2);
/// A restarted companion starts while the previous one still holds the lock
/// and closes its endpoint, so the lock gets a short wait before it counts as
/// held by another running companion.
const LOCK_WAIT: Duration = Duration::from_secs(5);
const LOCK_RETRY: Duration = Duration::from_millis(50);
/// Connections that have not yet proven a grant. This budget is separate from
/// the authenticated one so neither kind of traffic can starve the other.
const MAX_PENDING_CONNECTIONS: usize = 8;
/// Arrivals that wait, in order, for one of those slots. A slot frees within
/// `ADMISSION_TIMEOUT` of being granted: the deadline starts when the slot
/// does, and a refusal's delivery runs after the slot is released. So with no
/// more waiters than slots, each waiter gets one within that time, and
/// `ADMISSION_QUEUE_WAIT` leaves it a second more.
/// Waiting and then being admitted takes at most 11 seconds, inside the
/// browser's 20-second connect attempt, so a paired browser that finds slow
/// strangers ahead still connects on that attempt. An arrival that finds the
/// line full is refused at once and retries on the browser's backoff, from
/// half a second up to 15 seconds. Sustained contention can still delay a
/// reconnect by a few of those retries.
const MAX_WAITING_CONNECTIONS: usize = MAX_PENDING_CONNECTIONS;
const ADMISSION_QUEUE_WAIT: Duration = Duration::from_secs(6);
const MAX_CONNECTIONS: usize = 32;
/// The web client keeps one connected tab per browser. The headroom covers
/// reconnects that overlap a connection the companion has not yet dropped. A
/// signer at this cap replaces its oldest connection rather than being refused,
/// so connections that died silently cannot lock a browser out.
const MAX_CONNECTIONS_PER_SIGNER: usize = 4;
/// The application close code for a connection that closed normally.
const CLOSE_NORMAL: u32 = 0;
/// The application close code for a connection replaced by a newer one from
/// the same signer. The browser treats it like any other transport close.
const CLOSE_REPLACED: u32 = 1;
/// Handlers for short requests one admitted connection may run at once. An
/// exchange past it waits, either unaccepted in the transport or in the
/// browser's `open_bi`, instead of being reset. A reset would fail the
/// request, and the page caches a failed artifact file as missing. Short
/// requests, such as an artifact's files, finish and free their handler, so
/// a burst waits only briefly.
const MAX_STREAMS_PER_CONNECTION: usize = 32;
/// Handlers for long-lived streams, which hold theirs until they close: the
/// page keeps one event socket and one socket per open terminal.
/// They have their own budget so they can never take every handler and
/// leave a short request waiting forever. Sixteen covers the event socket
/// and fifteen terminals in one page. A long-lived stream past it is
/// refused at once with 503, because waiting would hold a short handler.
///
/// Each handler can hold a loopback connection to the daemon, and the
/// companion admits `MAX_CONNECTIONS` connections, so the product of the
/// budgets and that bound limits what it asks of the daemon.
const MAX_LONG_STREAMS_PER_CONNECTION: usize = 16;
/// Streams the peer may open beyond the handler budgets. They wait
/// unaccepted until a handler is free. QUIC announces new stream credit only
/// after more than an eighth of the advertised streams have closed, so
/// without these a freed handler would sit idle while the next exchange
/// waited for credit. Eight is more than an eighth of the 56 streams
/// advertised.
const WAITING_STREAMS: usize = 8;
/// Consecutive membership polls that may fail before the connection closes.
/// The daemon's pairing actor can be briefly busy writing its file.
const MEMBERSHIP_TOLERATED_UNAVAILABLE: u32 = 3;
/// The most of a refused redeem's problem body the companion reads.
const MAX_PROBLEM_BODY: usize = 4 * 1024;
/// The problem code of a redeem refused because another app used the invitation.
const INVITATION_USED: &str = "iroh_invitation_used";

struct Options {
    state_dir: PathBuf,
    relay: RelayUrl,
}

impl Options {
    fn parse() -> Result<Self> {
        let mut args = env::args_os().skip(1);
        if args.next().as_deref() != Some("serve".as_ref()) {
            return Err(
                "usage: albedo-iroh serve --state-dir <path> --relay <HTTPS origin>".into(),
            );
        }
        let mut state_dir = None;
        let mut relay = None;
        while let Some(flag) = args.next() {
            let value = args.next().ok_or("missing option value")?;
            match flag.to_str() {
                Some("--state-dir") => state_dir = Some(PathBuf::from(value)),
                Some("--relay") => relay = Some(value),
                _ => return Err("unknown option for albedo-iroh serve".into()),
            }
        }
        let state_dir = state_dir.ok_or("missing --state-dir")?;
        let relay = relay
            .ok_or("missing --relay")?
            .into_string()
            .map_err(|_| "invalid relay URL")?;
        if !state_dir.is_absolute() {
            return Err("--state-dir must be an absolute path".into());
        }
        Ok(Self {
            state_dir,
            relay: parse_relay(&relay)?,
        })
    }
}

async fn open_identity(state_dir: &Path) -> Result<(SecretKey, fs::File)> {
    let mut builder = fs::DirBuilder::new();
    builder.mode(0o700).recursive(true).create(state_dir)?;
    let metadata = state_dir.symlink_metadata()?;
    if !metadata.is_dir() || metadata.permissions().mode() & 0o077 != 0 {
        return Err("iroh state directory must be a private directory".into());
    }

    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(state_dir.join("serve.lock"))?;
    lock_within(&lock, LOCK_WAIT)
        .await
        .map_err(|error| format!("lock iroh state directory: {error}"))?;
    let key_path = state_dir.join("secret.key");
    match key_path.symlink_metadata() {
        Ok(metadata) => {
            if !metadata.is_file()
                || metadata.permissions().mode() & 0o077 != 0
                || metadata.len() != 32
            {
                return Err("invalid private iroh key file".into());
            }
            let bytes: [u8; 32] = fs::read(key_path)?
                .try_into()
                .map_err(|_| "invalid iroh key")?;
            Ok((SecretKey::from_bytes(&bytes), lock))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            let key = SecretKey::generate();
            let pending_path = state_dir.join("secret.key.tmp");
            match fs::remove_file(&pending_path) {
                Ok(()) => (),
                Err(error) if error.kind() == io::ErrorKind::NotFound => (),
                Err(error) => return Err(error.into()),
            }
            let mut pending = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&pending_path)?;
            pending.write_all(&key.to_bytes())?;
            pending.sync_all()?;
            fs::rename(pending_path, key_path)?;
            fs::File::open(state_dir)?.sync_all()?;
            Ok((key, lock))
        }
        Err(error) => Err(error.into()),
    }
}

/// Takes the lock, retrying while another process holds it until `wait` ends.
async fn lock_within(file: &fs::File, wait: Duration) -> std::result::Result<(), fs::TryLockError> {
    let deadline = Instant::now() + wait;
    loop {
        match file.try_lock() {
            Err(fs::TryLockError::WouldBlock) => {
                let now = Instant::now();
                if now >= deadline {
                    return Err(fs::TryLockError::WouldBlock);
                }
                time::sleep(LOCK_RETRY.min(deadline - now)).await;
            }
            result => return result,
        }
    }
}

pub async fn run() -> Result<()> {
    let options = Options::parse()?;
    let daemon = Arc::new(Daemon::from_env()?);
    let (secret, _lock) = open_identity(&options.state_dir).await?;
    let (endpoint, hub) = bind(&secret, &options.relay).await?;
    let mut terminate = signal(SignalKind::terminate())?;
    let mut commands = commands();
    let stop = async {
        tokio::select! {
            _ = terminate.recv() => (),
            _ = tokio::signal::ctrl_c() => (),
        }
    };
    tokio::pin!(stop);
    let (retire, retiring) = watch::channel(None);
    let shared = Shared::new(daemon.clone(), retiring);
    let started = async {
        time::timeout(PROTOCOL_TIMEOUT, endpoint.online())
            .await
            .map_err(|_| "iroh relay did not become ready")?;
        daemon
            .ready(endpoint.id().to_string(), options.relay.to_string())
            .await
    };
    let result = tokio::select! {
        result = started => result,
        () = &mut stop => Err("stopped".into()),
        // No command applies before the daemon knows this companion, so
        // only the end of input matters here.
        () = async { while commands.recv().await.is_some() {} } => Err("stopped".into()),
    };
    // The endpoint browsers reach now, and the one a relay move is bringing
    // up beside it.
    let mut primary = endpoint;
    let mut candidate: Option<Candidate> = None;
    if result.is_ok() {
        let mut local = local_listener::Listener::bind(hub).await;
        tokio::spawn(
            shared
                .clone()
                .accept(primary.clone(), options.relay.clone()),
        );
        loop {
            tokio::select! {
                () = &mut stop => break,
                () = local.accept() => (),
                command = commands.recv() => match command {
                    None => break,
                    Some(Command::Retire(stream)) => {
                        local.retire();
                        // The answer may already be gone with its stream.
                        if !shared.retire(&retire, stream) {
                            let daemon = daemon.clone();
                            tokio::spawn(async move { daemon.delivered(stream).await });
                        }
                    }
                    Some(Command::Move(tag, relay)) => {
                        if let Some(replaced) = candidate.take() {
                            close(replaced.endpoint);
                        }
                        candidate = start_move(&secret, tag, &relay, &shared).await;
                    }
                    Some(Command::Commit(tag)) => {
                        if let Some(moved) = candidate.take_if(|moving| moving.tag == tag) {
                            local.switch(moved.hub).await;
                            close(std::mem::replace(&mut primary, moved.endpoint));
                        }
                    }
                    Some(Command::Abort(tag)) => {
                        if let Some(moving) = candidate.take_if(|moving| moving.tag == tag) {
                            close(moving.endpoint);
                        }
                    }
                },
            }
        }
    }
    if let Some(moving) = candidate {
        moving.endpoint.close().await;
    }
    primary.close().await;
    match result {
        Err(error) if error.to_string() == "stopped" => Ok(()),
        result => result,
    }
}

/// An instruction from the daemon, one line on standard input.
///
/// A relay move runs a second endpoint, with the same key, beside the one in
/// use, so a browser can prove the new relay before anything is saved. The
/// companion reports on it with one line on standard output: `online <tag>`
/// once the endpoint is online and serving, or `offline <tag>` when it could
/// not come online.
#[derive(Debug, PartialEq, Eq)]
enum Command {
    /// `retire <stream>`: the daemon is closing this companion. Admit no
    /// connection or stream, cancel every stream but this one, deliver its
    /// answer, and confirm with `delivered`. A stream that never existed,
    /// such as `0`, drains nothing.
    Retire(u64),
    /// `move <tag> <relay>`: bring up an endpoint on `relay` beside the one
    /// in use, replacing any earlier move's.
    Move(u64, String),
    /// `commit <tag>`: the move is saved. Close the old endpoint, and with
    /// it every connection through the old relay.
    Commit(u64),
    /// `abort <tag>`: the move is abandoned. Close its endpoint.
    Abort(u64),
}

impl Command {
    fn parse(line: &str) -> Option<Self> {
        let (name, rest) = line.split_once(' ')?;
        let tag = || rest.parse().ok();
        match name {
            "retire" => Some(Self::Retire(rest.parse().unwrap_or(0))),
            "move" => {
                let (tag, relay) = rest.split_once(' ')?;
                Some(Self::Move(tag.parse().ok()?, relay.to_owned()))
            }
            "commit" => Some(Self::Commit(tag()?)),
            "abort" => Some(Self::Abort(tag()?)),
            _ => None,
        }
    }
}

/// The endpoint a relay move brings up.
struct Candidate {
    tag: u64,
    endpoint: Endpoint,
    hub: Arc<loopback::Hub>,
}

/// Binds the endpoint for move `tag` on `relay` and reports when it is
/// online, or that it could not be. Returns `None` after reporting a relay
/// it cannot use.
async fn start_move(
    secret: &SecretKey,
    tag: u64,
    relay: &str,
    shared: &Shared,
) -> Option<Candidate> {
    let bound = match parse_relay(relay) {
        Ok(relay) => bind(secret, &relay)
            .await
            .map(|(endpoint, hub)| (relay, endpoint, hub)),
        Err(error) => Err(error),
    };
    let Ok((relay, endpoint, hub)) = bound else {
        report(&format!("offline {tag}"));
        return None;
    };
    let serving = endpoint.clone();
    let shared = shared.clone();
    tokio::spawn(async move {
        if time::timeout(PROTOCOL_TIMEOUT, serving.online())
            .await
            .is_err()
        {
            report(&format!("offline {tag}"));
            serving.close().await;
            return;
        }
        report(&format!("online {tag}"));
        shared.accept(serving, relay).await;
    });
    Some(Candidate { tag, endpoint, hub })
}

/// Writes one report line for the daemon.
fn report(line: &str) {
    let mut out = io::stdout().lock();
    let _ = writeln!(out, "{line}");
    let _ = out.flush();
}

/// Closes `endpoint` and every connection through it, without waiting.
fn close(endpoint: Endpoint) {
    tokio::spawn(async move { endpoint.close().await });
}

/// The daemon's commands. The channel closes when standard input does,
/// which is how the daemon stops this companion. A detached thread reads it,
/// so SIGTERM can still shut down while the parent keeps the pipe open.
fn commands() -> tokio::sync::mpsc::UnboundedReceiver<Command> {
    let (send, receive) = tokio::sync::mpsc::unbounded_channel();
    std::thread::spawn(move || {
        for line in io::BufRead::lines(io::stdin().lock()) {
            let Ok(line) = line else { break };
            if let Some(command) = Command::parse(line.trim_end())
                && send.send(command).is_err()
            {
                break;
            }
        }
    });
    receive
}

async fn bind(secret: &SecretKey, relay: &RelayUrl) -> Result<(Endpoint, Arc<loopback::Hub>)> {
    let hub = loopback::Hub::new();
    let endpoint = Endpoint::builder(presets::Minimal)
        .add_custom_transport(hub.clone())
        .secret_key(secret.clone())
        .relay_mode(RelayMode::custom([relay.clone()]))
        .alpns(vec![ALPN.to_vec()])
        .transport_config(transport())
        .bind()
        .await?;
    Ok((endpoint, hub))
}

#[cfg(test)]
type DeliveryDeadline = Arc<dyn Fn() -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;

/// What every connection of this companion shares: the daemon, the
/// admission budgets, the retirement signal, and which connection serves
/// each live stream.
#[derive(Clone)]
struct Shared {
    daemon: Arc<Daemon>,
    line: Arc<Line>,
    slots: Slots,
    pace: Arc<Pace>,
    /// The stream to drain once the daemon retires this companion.
    retire: watch::Receiver<Option<u64>>,
    streams: Arc<Mutex<HashMap<u64, u64>>>,
    /// Runs as a stream's exchange ends, in the same poll, so a test can
    /// signal retirement exactly then.
    #[cfg(test)]
    answered: Option<Arc<dyn Fn(u64) + Send + Sync>>,
    /// Replaces the retirement delivery wait so a test can drive the deadline
    /// deterministically.
    #[cfg(test)]
    delivery_deadline: Option<DeliveryDeadline>,
    /// Signaled when `serve_peer` finds the short-stream budget full and waits
    /// for a handler to free.
    #[cfg(test)]
    stream_budget_full: Option<watch::Sender<bool>>,
}

impl Shared {
    fn new(daemon: Arc<Daemon>, retire: watch::Receiver<Option<u64>>) -> Self {
        Self {
            daemon,
            line: Arc::new(Line::new(
                MAX_PENDING_CONNECTIONS,
                MAX_WAITING_CONNECTIONS,
                ADMISSION_QUEUE_WAIT,
            )),
            slots: Slots::new(MAX_CONNECTIONS, MAX_CONNECTIONS_PER_SIGNER),
            pace: Arc::new(Pace::new(CALLBACK_INTERVAL, CALLBACK_BURST)),
            retire,
            streams: Arc::new(Mutex::new(HashMap::new())),
            #[cfg(test)]
            answered: None,
            #[cfg(test)]
            delivery_deadline: None,
            #[cfg(test)]
            stream_budget_full: None,
        }
    }

    fn retiring(&self) -> Option<u64> {
        *self.retire.borrow()
    }

    /// Signals the retirement that drains `stream`, and tells whether
    /// `stream` is still served. If it is, its handler confirms delivery;
    /// otherwise the caller must. This and `settle` take the same lock, so
    /// exactly one side confirms whichever comes first.
    fn retire(&self, signal: &watch::Sender<Option<u64>>, stream: u64) -> bool {
        let streams = self.streams.lock().expect("streams mutex poisoned");
        signal.send_replace(Some(stream));
        streams.contains_key(&stream)
    }

    /// Called once `stream`'s exchange has ended. Tells whether a retirement
    /// drains it, in which case it stays served until its handler confirms
    /// delivery and calls `forget`. Otherwise it is forgotten now.
    fn settle(&self, stream: u64) -> bool {
        let mut streams = self.streams.lock().expect("streams mutex poisoned");
        let drained = self.retiring() == Some(stream);
        if !drained {
            streams.remove(&stream);
        }
        drained
    }

    /// Whether connection `connection` serves `stream`.
    fn carries(&self, connection: u64, stream: u64) -> bool {
        self.streams
            .lock()
            .expect("streams mutex poisoned")
            .get(&stream)
            == Some(&connection)
    }

    fn track(&self, stream: u64, connection: u64) {
        self.streams
            .lock()
            .expect("streams mutex poisoned")
            .insert(stream, connection);
    }

    fn forget(&self, stream: u64) {
        self.streams
            .lock()
            .expect("streams mutex poisoned")
            .remove(&stream);
    }

    fn delivery_deadline(&self) -> Pin<Box<dyn Future<Output = ()> + Send>> {
        #[cfg(test)]
        if let Some(factory) = &self.delivery_deadline {
            return factory();
        }
        Box::pin(time::sleep(DELIVERY_WAIT))
    }

    #[cfg(test)]
    fn on_answer(mut self, answered: Arc<dyn Fn(u64) + Send + Sync>) -> Self {
        self.answered = Some(answered);
        self
    }

    #[cfg(test)]
    fn with_delivery_deadline(mut self, deadline: DeliveryDeadline) -> Self {
        self.delivery_deadline = Some(deadline);
        self
    }

    #[cfg(test)]
    fn on_stream_budget_full(mut self, full: watch::Sender<bool>) -> Self {
        self.stream_budget_full = Some(full);
        self
    }
}

/// A peer gets only the admission stream until it proves a grant, so an
/// unauthenticated connection cannot make the transport buffer more.
fn transport() -> QuicTransportConfig {
    QuicTransportConfig::builder()
        .max_concurrent_bidi_streams(VarInt::from_u32(1))
        .max_concurrent_uni_streams(VarInt::from_u32(0))
        // The protocol never uses application datagrams.
        .datagram_receive_buffer_size(None)
        .build()
}

impl Shared {
    /// Admits and serves connections to `endpoint`, which reaches browsers
    /// through `relay`, until it closes. A retiring companion refuses them.
    async fn accept(self, endpoint: Endpoint, relay: RelayUrl) {
        let relay = relay.to_string();
        while let Some(incoming) = endpoint.accept().await {
            if self.retiring().is_some() {
                incoming.refuse();
                continue;
            }
            let arrival = match self.line.arrive() {
                Arrival::Refused => {
                    incoming.refuse();
                    continue;
                }
                arrival => arrival,
            };
            // A slot granted here starts its time now, not when the task runs.
            let granted = Instant::now();
            let shared = self.clone();
            let relay = relay.clone();
            let daemon_id = endpoint.id();
            tokio::spawn(async move {
                shared
                    .admit_and_serve(incoming, arrival, granted, daemon_id, relay)
                    .await;
            });
        }
    }

    async fn admit_and_serve(
        self,
        incoming: iroh::endpoint::Incoming,
        arrival: Arrival,
        granted: Instant,
        daemon_id: EndpointId,
        relay: String,
    ) {
        let (pending, granted) = match arrival {
            Arrival::Admitted(permit) => (permit, granted),
            Arrival::Waiting(waiting) => {
                if let Some(permit) = waiting.admitted().await {
                    (permit, Instant::now())
                } else {
                    incoming.refuse();
                    return;
                }
            }
            Arrival::Refused => return,
        };
        // The time to admit starts when the slot does, also for an
        // arrival that waited for it. Every return below drops `pending`.
        let deadline = granted + ADMISSION_TIMEOUT;
        let Ok(Ok(connection)) = time::timeout_at(deadline, incoming).await else {
            return;
        };
        let gate = Gate {
            slots: &self.slots,
            pace: &self.pace,
            deadline,
        };
        let admission = admit(&self.daemon, daemon_id, &connection, gate).await;
        drop(pending);
        let code = match admission {
            Ok(Admission::Accepted(signer, mut slot)) => {
                match self
                    .serve_peer(&relay, &signer, &connection, &mut slot)
                    .await
                {
                    Ok(Ended::Replaced) => CLOSE_REPLACED,
                    _ => CLOSE_NORMAL,
                }
            }
            Ok(Admission::Refused(send)) => {
                let _ = time::timeout(ACKNOWLEDGEMENT_GRACE, send.stopped()).await;
                CLOSE_NORMAL
            }
            Err(_) => CLOSE_NORMAL,
        };
        connection.close(code.into(), b"");
    }
}

/// Numbers each stream this companion serves, across its connections. The
/// first is 1, so `retire 0` names no stream.
static NEXT_STREAM: AtomicU64 = AtomicU64::new(1);
/// Numbers each connection this companion serves.
static NEXT_CONNECTION: AtomicU64 = AtomicU64::new(1);

/// The slots for connections being admitted, and a bounded line of arrivals
/// waiting for one, served in arrival order.
struct Line {
    active: Arc<Semaphore>,
    waiting: Arc<Semaphore>,
    wait: Duration,
}

type Acquire =
    Pin<Box<dyn Future<Output = std::result::Result<OwnedSemaphorePermit, AcquireError>> + Send>>;

/// Where an arrival stands.
enum Arrival {
    /// A slot was free. Dropping the permit frees it.
    Admitted(OwnedSemaphorePermit),
    /// The arrival holds a place in line.
    Waiting(Waiting),
    /// The slots and the line are full.
    Refused,
}

/// A place in line. It holds its turn from the moment it arrived.
struct Waiting {
    acquire: Acquire,
    _place: OwnedSemaphorePermit,
    deadline: Instant,
}

impl Line {
    fn new(active: usize, waiting: usize, wait: Duration) -> Self {
        Self {
            active: Arc::new(Semaphore::new(active)),
            waiting: Arc::new(Semaphore::new(waiting)),
            wait,
        }
    }

    fn arrive(&self) -> Arrival {
        // The semaphore serves its waiters in the order they first polled,
        // so poll now to take this arrival's turn before any later one.
        let mut acquire: Acquire = Box::pin(self.active.clone().acquire_owned());
        if let Some(Ok(permit)) = (&mut acquire).now_or_never() {
            return Arrival::Admitted(permit);
        }
        match self.waiting.clone().try_acquire_owned() {
            Ok(place) => Arrival::Waiting(Waiting {
                acquire,
                _place: place,
                deadline: Instant::now() + self.wait,
            }),
            Err(_) => Arrival::Refused,
        }
    }
}

impl Waiting {
    /// The slot, once its turn comes, or `None` when the wait runs out. The
    /// place in line is free again either way.
    async fn admitted(self) -> Option<OwnedSemaphorePermit> {
        time::timeout_at(self.deadline, self.acquire)
            .await
            .ok()?
            .ok()
    }
}

/// Why an admitted connection's serving loop ended.
enum Ended {
    /// The transport closed or the daemon stopped listing the signer.
    Finished,
    /// A newer connection from the same signer took this one's slot.
    Replaced,
}

impl Shared {
    async fn serve_peer(
        &self,
        relay: &str,
        signer: &str,
        connection: &Connection,
        slot: &mut Slot,
    ) -> Result<Ended> {
        connection.set_max_concurrent_bi_streams(VarInt::from_u32(
            (MAX_STREAMS_PER_CONNECTION + MAX_LONG_STREAMS_PER_CONNECTION + WAITING_STREAMS) as u32,
        ));
        let id = NEXT_CONNECTION.fetch_add(1, Ordering::Relaxed);
        let streams = Arc::new(Semaphore::new(MAX_STREAMS_PER_CONNECTION));
        let long_streams = Arc::new(Semaphore::new(MAX_LONG_STREAMS_PER_CONNECTION));
        let mut retire = self.retire.clone();
        let mut membership = Membership::default();
        let daemon = &self.daemon;
        // One check is in flight at a time, and the next starts one interval after
        // the previous answer, so a slow daemon is never polled back to back.
        let next_check = || async move {
            time::sleep(MEMBERSHIP_POLL).await;
            daemon.check_membership(signer).await
        };
        let mut check = Box::pin(next_check());
        while self.retiring().is_none() {
            tokio::select! {
                // A replaced connection has already lost its slot, a retiring
                // companion takes no more work, a busy signer must still receive
                // its membership checks, and a closed transport must release its
                // slot before new streams.
                biased;
                _ = &mut slot.evicted => return Ok(Ended::Replaced),
                _ = retire.changed() => (),
                grant = &mut check => {
                    if !membership.keep(grant) {
                        return Ok(Ended::Finished);
                    }
                    check.set(next_check());
                }
                _ = connection.closed() => return Ok(Ended::Finished),
                // A short handler is free before the next stream is taken, so a
                // stream the transport could not yet credit back waits rather
                // than being reset. Both waits drop cleanly when another branch
                // wins. A long-lived stream trades it for a long handler once its
                // request is read.
                (permit, request) = async {
                    let permit = match streams.clone().try_acquire_owned() {
                        Ok(permit) => permit,
                        Err(_) => {
                            #[cfg(test)]
                            if let Some(full) = &self.stream_budget_full {
                                full.send_replace(true);
                            }
                            streams
                                .clone()
                                .acquire_owned()
                                .await
                                .expect("the stream semaphore is never closed")
                        }
                    };
                    (permit, connection.accept_bi().await)
                } => {
                    let (mut send, recv) = request?;
                    let shared = self.clone();
                    let relay = relay.to_owned();
                    let signer = signer.to_owned();
                    let stream = NEXT_STREAM.fetch_add(1, Ordering::Relaxed);
                    let handlers = Handlers {
                        short: permit,
                        long: long_streams.clone(),
                    };
                    shared.track(stream, id);
                    tokio::spawn(async move {
                        let route = Route {
                            signer: &signer,
                            relay: &relay,
                            stream,
                        };
                        if shared
                            .serve_stream(route, &mut send, recv, handlers)
                            .await
                            .is_err()
                        {
                            // A partial response needs to surface as a read error.
                            let _ = send.reset(1u32.into());
                        }
                    });
                }
            }
        }
        // Retiring. The connection that carries the answer to drain stays open
        // until the daemon closes this companion, because closing it would
        // discard that answer. It takes no more streams and needs no membership
        // check: the daemon no longer accepts this companion's credential, so a
        // check would fail and close the connection early. Every other
        // connection closes now.
        if self
            .retiring()
            .is_some_and(|stream| self.carries(id, stream))
        {
            connection.closed().await;
        }
        Ok(Ended::Finished)
    }
}

/// What admission may spend: authenticated slots, daemon callbacks, and time.
struct Gate<'a> {
    slots: &'a Slots,
    pace: &'a Pace,
    deadline: Instant,
}

/// How an admission ended when the peer completed its side.
enum Admission {
    /// The peer may open application streams under `Slot`.
    Accepted(String, Slot),
    /// The peer was sent a refusal on this stream, which it should get the
    /// chance to read before the connection closes.
    Refused(SendStream),
}

async fn admit(
    daemon: &Daemon,
    daemon_id: EndpointId,
    connection: &Connection,
    gate: Gate<'_>,
) -> Result<Admission> {
    let Gate {
        slots,
        pace,
        deadline,
    } = gate;
    // The proof is bound to this connection's TLS session, so the browser
    // sends it with its request, without waiting for a challenge.
    let (mut send, sign_in) = time::timeout_at(deadline, async {
        let (send, mut recv) = connection.accept_bi().await?;
        let sign_in: SignIn = read_json(&mut recv).await?;
        Result::Ok((send, sign_in))
    })
    .await??;
    let verified = verify_proof(connection, daemon_id, &sign_in);
    let hello = sign_in.hello;
    let signer = hello.signer.to_string();
    let grant = decide(verified, || async {
        if !pace.wait(deadline).await {
            return Grant::Unavailable;
        }
        time::timeout_at(deadline, daemon.authenticate(&signer, &hello.purpose))
            .await
            .unwrap_or(Grant::Unavailable)
    })
    .await;
    // Pairing clients close this connection after the acknowledgement. Only
    // reconnects can carry application streams, so only an accepted reconnect
    // takes a slot. Taking one may replace this signer's oldest connection,
    // which is why it waits for both the proof and the daemon's acceptance.
    let (grant, slot) = match (grant, &hello.purpose) {
        (Grant::Accepted, Purpose::Connect) => match slots.reserve(&signer) {
            Some(slot) => (Grant::Accepted, Some(slot)),
            None => (Grant::Unavailable, None),
        },
        (grant, _) => (grant, None),
    };
    // The grant is a few bytes, so this write completes on its first poll even
    // when the daemon used up the deadline.
    time::timeout_at(deadline, async {
        write_json(&mut send, &grant).await?;
        send.finish()?;
        Result::Ok(())
    })
    .await??;
    match (grant, slot) {
        (Grant::Accepted, Some(slot)) => Ok(Admission::Accepted(signer, slot)),
        _ => Ok(Admission::Refused(send)),
    }
}

/// The grant for a peer whose possession proof was checked. A failed proof is
/// denied before `authenticate` runs, so a peer without the key never reaches
/// the daemon, where a pairing would redeem the invitation.
async fn decide<F, Fut>(verified: Result<()>, authenticate: F) -> Grant
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = Grant>,
{
    match verified {
        Err(_) => Grant::Denied,
        Ok(()) => authenticate().await,
    }
}

/// Spaces calls across all callers: `burst` calls pass at once, then one per
/// `interval`. It keeps the theoretical arrival time of the next call (GCRA).
struct Pace {
    interval: Duration,
    tolerance: Duration,
    next: Mutex<Instant>,
}

impl Pace {
    fn new(interval: Duration, burst: u32) -> Self {
        Self {
            interval,
            tolerance: interval * burst.saturating_sub(1),
            next: Mutex::new(Instant::now()),
        }
    }

    /// Waits for a turn and returns true, or returns false at once without
    /// using a turn when none is free by `deadline`.
    async fn wait(&self, deadline: Instant) -> bool {
        let start = {
            let mut next = self.next.lock().expect("pace mutex poisoned");
            let now = Instant::now();
            let due = (*next).max(now);
            let start = due
                .checked_sub(self.tolerance)
                .map_or(now, |start| start.max(now));
            if start > deadline {
                return false;
            }
            *next = due + self.interval;
            start
        };
        time::sleep_until(start).await;
        true
    }
}

/// Decides after each membership poll whether a connection stays open.
#[derive(Default)]
struct Membership {
    unavailable: u32,
}

impl Membership {
    fn keep(&mut self, grant: Grant) -> bool {
        match grant {
            Grant::Accepted => {
                self.unavailable = 0;
                true
            }
            Grant::Denied | Grant::InvitationUsed => false,
            Grant::Unavailable => {
                self.unavailable += 1;
                self.unavailable <= MEMBERSHIP_TOLERATED_UNAVAILABLE
            }
        }
    }
}

/// Which authenticated connections each signer holds, in admission order,
/// with the handle that closes each one. It only keeps the books; [`Slots`]
/// delivers the close.
struct Roster<H> {
    max: usize,
    per_signer: usize,
    total: usize,
    next_id: u64,
    signers: HashMap<String, VecDeque<(u64, H)>>,
}

impl<H> Roster<H> {
    fn new(max: usize, per_signer: usize) -> Self {
        Self {
            max,
            per_signer,
            total: 0,
            next_id: 0,
            signers: HashMap::new(),
        }
    }

    /// Admits a connection for `signer` and returns its id with the handle of
    /// the connection it replaced, if any, or `None` when it does not fit. A
    /// signer at its own cap always fits by replacing its oldest connection;
    /// otherwise the total must have room.
    fn admit(&mut self, signer: &str, handle: H) -> Option<(u64, Option<H>)> {
        let held = self.signers.get(signer).map_or(0, VecDeque::len);
        let replaced = if held >= self.per_signer {
            let (_, oldest) = self.signers.get_mut(signer)?.pop_front()?;
            self.total -= 1;
            Some(oldest)
        } else if self.total >= self.max {
            return None;
        } else {
            None
        };
        let id = self.next_id;
        self.next_id += 1;
        self.signers
            .entry(signer.to_owned())
            .or_default()
            .push_back((id, handle));
        self.total += 1;
        Some((id, replaced))
    }

    /// Forgets connection `id` and returns its handle, or `None` when it was
    /// already released or replaced.
    fn release(&mut self, signer: &str, id: u64) -> Option<H> {
        let held = self.signers.get_mut(signer)?;
        let at = held.iter().position(|(entry, _)| *entry == id)?;
        let (_, handle) = held.remove(at)?;
        if held.is_empty() {
            self.signers.remove(signer);
        }
        self.total -= 1;
        Some(handle)
    }
}

type Evict = oneshot::Sender<()>;

/// The budget for authenticated connections, in total and per signer.
#[derive(Clone)]
struct Slots {
    roster: Arc<Mutex<Roster<Evict>>>,
}

/// One authenticated connection's share of [`Slots`], released on drop.
struct Slot {
    roster: Arc<Mutex<Roster<Evict>>>,
    signer: String,
    id: u64,
    /// Completes when a newer connection from the same signer replaced this
    /// one. The slot is already released by then.
    evicted: oneshot::Receiver<()>,
}

impl Slots {
    fn new(total: usize, per_signer: usize) -> Self {
        Self {
            roster: Arc::new(Mutex::new(Roster::new(total, per_signer))),
        }
    }

    /// Takes a slot for an authenticated connection that the daemon accepted,
    /// replacing the signer's oldest connection when the signer is at its cap.
    fn reserve(&self, signer: &str) -> Option<Slot> {
        let (evict, evicted) = oneshot::channel();
        let (id, replaced) = self
            .roster
            .lock()
            .expect("roster mutex poisoned")
            .admit(signer, evict)?;
        if let Some(replaced) = replaced {
            // The replaced connection may be ending on its own; then nobody
            // receives this, and its release finds nothing left to release.
            let _ = replaced.send(());
        }
        Some(Slot {
            roster: self.roster.clone(),
            signer: signer.to_owned(),
            id,
            evicted,
        })
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        if let Ok(mut roster) = self.roster.lock() {
            roster.release(&self.signer, self.id);
        }
    }
}

/// The handler a stream holds: a short one from the start, and a long one
/// from `long` once its request turns out to be long-lived.
struct Handlers {
    short: OwnedSemaphorePermit,
    long: Arc<Semaphore>,
}

/// Whether a request holds its stream open until one side closes it, as a
/// socket does.
fn long_lived(request: &Request) -> bool {
    matches!(request, Request::Socket { .. })
}

/// Which signer's request a stream carries, through which relay, and the
/// stream's number.
#[derive(Clone, Copy)]
struct Route<'a> {
    signer: &'a str,
    relay: &'a str,
    stream: u64,
}

impl Shared {
    async fn serve_stream(
        &self,
        route: Route<'_>,
        send: &mut SendStream,
        mut recv: RecvStream,
        handlers: Handlers,
    ) -> Result<()> {
        let daemon = &self.daemon;
        let mut retire = self.retire.clone();
        let stopped = send.stopped();
        // Armed once the daemon retires this companion to drain this stream:
        // the whole answer, headers included, must be on its way by then.
        let mut deadline: Option<Pin<Box<dyn Future<Output = ()> + Send>>> = None;
        let outcome = {
            let exchange = async {
                let request = time::timeout(PROTOCOL_TIMEOUT, read_json(&mut recv)).await??;
                // Held until the exchange ends.
                let _handler = if long_lived(&request) {
                    let Ok(long) = handlers.long.try_acquire_owned() else {
                        drop(handlers.short);
                        upstream::write_problem(
                            send,
                            503,
                            "iroh_streams_busy",
                            "Too many sockets are open on this connection.",
                        )
                        .await?;
                        send.finish()?;
                        return Ok(());
                    };
                    drop(handlers.short);
                    long
                } else {
                    handlers.short
                };
                match request {
                    Request::Http(request) => {
                        daemon
                            .http(route.signer, route.relay, route.stream, request, send, recv)
                            .await
                    }
                    Request::Socket { path } => daemon.socket(route.signer, path, send, recv).await,
                }?;
                send.finish()?;
                #[cfg(test)]
                if let Some(answered) = &self.answered {
                    answered(route.stream);
                }
                Result::Ok(())
            };
            tokio::pin!(exchange);
            tokio::pin!(stopped);
            loop {
                // A retirement that came first counts as a change.
                let retiring = *retire.borrow_and_update();
                match retiring {
                    Some(drained) if drained != route.stream => {
                        break Err("the companion is retiring".into());
                    }
                    Some(_) if deadline.is_none() => {
                        deadline = Some(self.delivery_deadline());
                    }
                    _ => (),
                }
                let armed = deadline.is_some();
                let expired = async {
                    match deadline.as_mut() {
                        Some(wait) => wait.await,
                        None => std::future::pending().await,
                    }
                };
                tokio::select! {
                    biased;
                    _ = &mut stopped => break Ok(()),
                    () = expired => break Err("the answer missed its delivery deadline".into()),
                    outcome = &mut exchange => break outcome,
                    changed = retire.changed(), if !armed => {
                        if changed.is_err() {
                            // The companion is shutting down.
                            break Err("the companion stopped".into());
                        }
                    }
                }
            }
        };
        // The retirement may have come after the last check, even as the
        // exchange ended, and this stream must still confirm it.
        if self.settle(route.stream) {
            let deadline = deadline.unwrap_or_else(|| self.delivery_deadline());
            // The browser has every byte once its transport acknowledges them.
            // When the answer failed, the browser is gone or stalled, so there
            // is nothing to wait for. Either way the daemon may close this
            // companion now.
            if outcome.is_ok() {
                tokio::select! {
                    biased;
                    _ = send.stopped() => (),
                    () = deadline => (),
                }
            }
            daemon.delivered(route.stream).await;
            self.forget(route.stream);
        }
        outcome
    }
}

#[derive(Serialize)]
struct Ready {
    endpoint_id: String,
    relay: String,
}

#[derive(Serialize)]
struct Redeem<'a> {
    code: &'a str,
    signer_id: &'a str,
    name: &'a str,
}

impl Daemon {
    async fn ready(&self, endpoint_id: String, relay: String) -> Result<()> {
        let request = self
            .control(reqwest::Method::POST, "/server/iroh/ready")
            .json(&Ready { endpoint_id, relay });
        let response = request.timeout(GRANT_TIMEOUT).send().await?;
        if response.status() != StatusCode::NO_CONTENT {
            return Err(format!("daemon refused iroh readiness: {}", response.status()).into());
        }
        Ok(())
    }

    /// Confirms that the answer on `stream` reached the browser, or that the
    /// wait for it ended. The daemon then closes this companion.
    async fn delivered(&self, stream: u64) {
        let request = self.control(
            reqwest::Method::POST,
            &format!("/server/iroh/delivered/{stream}"),
        );
        let _ = request.timeout(GRANT_TIMEOUT).send().await;
    }

    async fn check_membership(&self, signer: &str) -> Grant {
        let request = self.control(
            reqwest::Method::GET,
            &format!("/server/iroh/browsers/{signer}"),
        );
        self.grant(request, false).await
    }

    async fn authenticate(&self, signer: &str, purpose: &Purpose) -> Grant {
        match purpose {
            Purpose::Connect => {
                let request = self.control(
                    reqwest::Method::POST,
                    &format!("/server/iroh/browsers/{signer}/connected"),
                );
                self.grant(request, false).await
            }
            Purpose::Pair { code, name } => {
                let request = self
                    .control(reqwest::Method::POST, "/server/iroh/redeem")
                    .json(&Redeem {
                        code,
                        signer_id: signer,
                        name: name.as_deref().unwrap_or("Browser"),
                    });
                self.grant(request, true).await
            }
        }
    }

    /// Sends a grant callback. With `read_problem`, a refusal's problem body
    /// is read so a used invitation can be told apart from other refusals.
    async fn grant(&self, request: reqwest::RequestBuilder, read_problem: bool) -> Grant {
        let Ok(response) = request.timeout(GRANT_TIMEOUT).send().await else {
            return Grant::Unavailable;
        };
        let status = response.status();
        let problem = if read_problem && status == StatusCode::FORBIDDEN {
            read_limited(response, MAX_PROBLEM_BODY).await
        } else {
            None
        };
        grant_outcome(status, problem.as_deref())
    }
}

/// Reads a response body of at most `limit` bytes, or `None` when it is
/// longer or fails to arrive.
async fn read_limited(mut response: reqwest::Response, limit: usize) -> Option<Vec<u8>> {
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if chunk.len() > limit - body.len() {
            return None;
        }
        body.extend_from_slice(&chunk);
    }
    Some(body)
}

/// The grant for a daemon callback's status and, for a refused redeem, its
/// problem body. A missing or unreadable body is an ordinary refusal.
fn grant_outcome(status: StatusCode, problem: Option<&[u8]>) -> Grant {
    #[derive(Deserialize)]
    struct Problem {
        code: String,
    }
    let code = problem.and_then(|body| serde_json::from_slice::<Problem>(body).ok());
    match status {
        StatusCode::NO_CONTENT => Grant::Accepted,
        StatusCode::FORBIDDEN if code.is_some_and(|problem| problem.code == INVITATION_USED) => {
            Grant::InvitationUsed
        }
        StatusCode::FORBIDDEN => Grant::Denied,
        _ => Grant::Unavailable,
    }
}

#[cfg(test)]
mod tests {
    use super::{
        Arrival, DELIVERY_WAIT, Daemon, Grant, Line, MAX_PROBLEM_BODY,
        MEMBERSHIP_TOLERATED_UNAVAILABLE, Membership, Pace, Roster, Shared, Slot, Slots,
        grant_outcome, lock_within, read_limited,
    };
    use proptest::prelude::*;
    use reqwest::StatusCode;
    use std::{
        collections::{HashMap, VecDeque},
        fs,
        sync::Arc,
        time::Duration,
    };
    use tokio::sync::{oneshot::error::TryRecvError, watch};
    use tokio::time::{self, Instant};

    fn problem(code: &str) -> Vec<u8> {
        serde_json::to_vec(&serde_json::json!({
            "type": "about:blank",
            "title": "Forbidden",
            "status": 403,
            "code": code,
            "detail": "refused",
        }))
        .unwrap()
    }

    #[test]
    fn only_a_used_invitation_problem_on_403_is_reported_as_used() {
        let used = problem("iroh_invitation_used");
        let mut bodies: Vec<Option<Vec<u8>>> = vec![
            None,
            Some(vec![]),
            Some(problem("iroh_invitation_forbidden")),
            Some(problem("iroh_invitation_used ")),
            Some(problem("IROH_INVITATION_USED")),
            Some(problem("iroh_invitation")),
            Some(problem("iroh_invitation_used_elsewhere")),
            Some(br#"{"code":7}"#.to_vec()),
            Some(br#"{"code":["iroh_invitation_used"]}"#.to_vec()),
            Some(br#"{"error":{"code":"iroh_invitation_used"}}"#.to_vec()),
            Some(b"iroh_invitation_used".to_vec()),
            Some(b"\xff\xfe".to_vec()),
        ];
        // Every strict prefix of the used problem is malformed JSON.
        bodies.extend((0..used.len()).map(|cut| Some(used[..cut].to_vec())));
        for status in 100..=599 {
            let status = StatusCode::from_u16(status).unwrap();
            let expected_refusal = match status {
                StatusCode::NO_CONTENT => Grant::Accepted,
                StatusCode::FORBIDDEN => Grant::Denied,
                _ => Grant::Unavailable,
            };
            for body in &bodies {
                assert_eq!(
                    grant_outcome(status, body.as_deref()),
                    expected_refusal,
                    "{status} {body:?}"
                );
            }
            let expected_used = match status {
                StatusCode::FORBIDDEN => Grant::InvitationUsed,
                _ => expected_refusal,
            };
            assert_eq!(
                grant_outcome(status, Some(&used)),
                expected_used,
                "{status}"
            );
            // Extra fields and their order do not matter.
            let reordered = br#"{"code":"iroh_invitation_used","extra":{"code":"x"}}"#;
            assert_eq!(
                grant_outcome(status, Some(reordered)),
                expected_used,
                "{status}"
            );
        }
    }

    #[tokio::test]
    async fn problem_bodies_are_read_only_up_to_the_limit() {
        let response = |body: Vec<u8>| reqwest::Response::from(http::Response::new(body));
        let fits = vec![b' '; MAX_PROBLEM_BODY];
        assert_eq!(
            read_limited(response(fits.clone()), MAX_PROBLEM_BODY).await,
            Some(fits)
        );
        let over = vec![b' '; MAX_PROBLEM_BODY + 1];
        assert_eq!(read_limited(response(over), MAX_PROBLEM_BODY).await, None);
        assert_eq!(
            read_limited(response(vec![]), MAX_PROBLEM_BODY).await,
            Some(vec![])
        );
    }

    #[test]
    fn daemon_commands_parse_only_in_their_exact_shape() {
        use super::Command;
        let relay = "https://relay.example.org/";
        assert_eq!(Command::parse("retire 7"), Some(Command::Retire(7)));
        // A retirement still happens when its stream is unreadable.
        assert_eq!(Command::parse("retire "), Some(Command::Retire(0)));
        assert_eq!(
            Command::parse(&format!("move 3 {relay}")),
            Some(Command::Move(3, relay.into()))
        );
        assert_eq!(Command::parse("commit 3"), Some(Command::Commit(3)));
        assert_eq!(Command::parse("abort 3"), Some(Command::Abort(3)));
        for line in [
            "",
            "retire",
            "move 3",
            "move x https://relay.example.org/",
            "commit",
            "commit x",
            "abort -1",
            "online 3",
            "Commit 3",
        ] {
            assert_eq!(Command::parse(line), None, "{line:?}");
        }
    }

    #[test]
    fn membership_closes_at_once_when_the_grant_is_refused() {
        let mut membership = Membership::default();
        assert!(membership.keep(Grant::Unavailable));
        assert!(!membership.keep(Grant::Denied));
    }

    #[test]
    fn membership_tolerates_only_consecutive_unavailable_polls() {
        let mut membership = Membership::default();
        for _ in 0..3 {
            for _ in 0..MEMBERSHIP_TOLERATED_UNAVAILABLE {
                assert!(membership.keep(Grant::Unavailable));
            }
            assert!(membership.keep(Grant::Accepted));
        }
        for _ in 0..MEMBERSHIP_TOLERATED_UNAVAILABLE {
            assert!(membership.keep(Grant::Unavailable));
        }
        assert!(!membership.keep(Grant::Unavailable));
    }

    /// The handles `signer` holds, oldest first.
    fn held<H: Copy>(roster: &Roster<H>, signer: &str) -> Vec<H> {
        roster
            .signers
            .get(signer)
            .map_or_else(Vec::new, |held| held.iter().map(|(_, h)| *h).collect())
    }

    #[test]
    fn a_signer_under_its_cap_is_admitted_without_replacing() {
        let mut roster = Roster::new(8, 3);
        roster.admit("b", 100).unwrap();
        for handle in 0..3 {
            let (_, replaced) = roster.admit("a", handle).unwrap();
            assert_eq!(replaced, None, "{handle}");
        }
        assert_eq!(held(&roster, "a"), [0, 1, 2]);
        assert_eq!(roster.total, 4);
    }

    #[test]
    fn a_signer_at_its_cap_replaces_exactly_its_own_oldest() {
        let mut roster = Roster::new(8, 3);
        // The other signer's connection is the oldest of all.
        roster.admit("b", 100).unwrap();
        for handle in 0..3 {
            roster.admit("a", handle).unwrap();
        }
        for handle in 3..10 {
            let (_, replaced) = roster.admit("a", handle).unwrap();
            assert_eq!(replaced, Some(handle - 3));
            assert_eq!(held(&roster, "a"), [handle - 2, handle - 1, handle]);
            assert_eq!(held(&roster, "b"), [100]);
            assert_eq!(roster.total, 4);
        }
    }

    /// A roster whose total is full: signer "a" at its cap and "b" below it.
    fn full_roster() -> Roster<u32> {
        let mut roster = Roster::new(4, 3);
        for handle in 0..3 {
            roster.admit("a", handle).unwrap();
        }
        roster.admit("b", 100).unwrap();
        roster
    }

    #[test]
    fn a_full_total_refuses_other_signers_without_replacing_anyone() {
        let mut roster = full_roster();
        assert_eq!(roster.admit("c", 7), None);
        assert_eq!(roster.admit("b", 8), None);
        assert_eq!(held(&roster, "a"), [0, 1, 2]);
        assert_eq!(held(&roster, "b"), [100]);
        assert_eq!(roster.total, 4);
    }

    #[test]
    fn a_signer_at_its_cap_gets_in_when_the_total_is_full() {
        let mut roster = full_roster();
        let (_, replaced) = roster.admit("a", 3).unwrap();
        assert_eq!(replaced, Some(0));
        assert_eq!(held(&roster, "a"), [1, 2, 3]);
        assert_eq!(held(&roster, "b"), [100]);
        assert_eq!(roster.total, 4);
    }

    #[test]
    fn a_second_release_of_a_connection_changes_nothing() {
        let mut roster = Roster::new(4, 2);
        let (first, _) = roster.admit("a", 0).unwrap();
        let (second, _) = roster.admit("a", 1).unwrap();
        roster.admit("b", 100).unwrap();
        // The first connection is replaced, then ends on its own.
        assert_eq!(roster.admit("a", 2).unwrap().1, Some(0));
        assert_eq!(roster.release("a", first), None);
        assert_eq!(roster.release("b", second), None);
        assert_eq!(roster.total, 3);
        assert_eq!(roster.release("a", second), Some(1));
        assert_eq!(roster.release("a", second), None);
        assert_eq!(held(&roster, "a"), [2]);
        assert_eq!(roster.total, 2);
        // The released slots are free again.
        roster.admit("c", 200).unwrap();
        roster.admit("c", 201).unwrap();
        assert_eq!(roster.admit("d", 300), None);
    }

    /// One slot the generated test holds, and whether it was replaced.
    struct Held {
        slot: Slot,
        replaced: bool,
    }

    #[derive(Clone, Debug)]
    enum RosterOp {
        Admit(usize),
        End(usize),
    }

    proptest! {
        #![proptest_config(crate::property::config(400))]

        #[test]
        fn generated_admissions_and_ends_keep_the_budget(
            max in 1usize..=6,
            per_signer in 1usize..=4,
            signer_count in 1usize..=4,
            ops in prop::collection::vec(
                prop_oneof![
                    3 => (0usize..4).prop_map(RosterOp::Admit),
                    2 => any::<usize>().prop_map(RosterOp::End),
                ],
                1..=80,
            ),
        ) {
            const SIGNERS: [&str; 4] = ["a", "b", "c", "d"];
            let signers = &SIGNERS[..signer_count];
            let slots = Slots::new(max, per_signer);
            let mut live: Vec<Held> = Vec::new();
            // The model: each signer's connection ids in admission order.
            let mut model: HashMap<String, VecDeque<u64>> = HashMap::new();
            for op in ops {
                match op {
                    RosterOp::End(pick) if !live.is_empty() => {
                        // Ending a replaced connection is the race with eviction.
                        let ended = live.swap_remove(pick % live.len());
                        if !ended.replaced {
                            let held = model.get_mut(&ended.slot.signer).unwrap();
                            held.retain(|id| *id != ended.slot.id);
                            if held.is_empty() {
                                model.remove(&ended.slot.signer);
                            }
                        }
                    }
                    RosterOp::Admit(pick) | RosterOp::End(pick) => {
                        let signer = signers[pick % signers.len()];
                        let held = model.get(signer).map_or(0, VecDeque::len);
                        let total: usize = model.values().map(VecDeque::len).sum();
                        let victim = if held >= per_signer {
                            Some(model.get_mut(signer).unwrap().pop_front().unwrap())
                        } else if total >= max {
                            prop_assert!(slots.reserve(signer).is_none(), "{signer}");
                            continue;
                        } else {
                            None
                        };
                        let slot = slots.reserve(signer).expect(signer);
                        model
                            .entry(signer.to_owned())
                            .or_default()
                            .push_back(slot.id);
                        if let Some(victim) = victim {
                            let held = live.iter_mut().find(|held| held.slot.id == victim).unwrap();
                            prop_assert!(!held.replaced);
                            prop_assert_eq!(held.slot.evicted.try_recv(), Ok(()), "{}", victim);
                            held.replaced = true;
                        }
                        live.push(Held {
                            slot,
                            replaced: false,
                        });
                    }
                }
                let roster = slots.roster.lock().unwrap();
                let tracked: HashMap<String, VecDeque<u64>> = roster
                    .signers
                    .iter()
                    .map(|(signer, held)| {
                        (signer.clone(), held.iter().map(|(id, _)| *id).collect())
                    })
                    .collect();
                prop_assert_eq!(&tracked, &model);
                prop_assert!(tracked.values().all(|held| held.len() <= per_signer));
                let total: usize = tracked.values().map(VecDeque::len).sum();
                prop_assert_eq!(roster.total, total);
                prop_assert!(total <= max);
                drop(roster);
                let mut current: Vec<u64> = live
                    .iter()
                    .filter(|held| !held.replaced)
                    .map(|held| held.slot.id)
                    .collect();
                current.sort_unstable();
                let mut expected: Vec<u64> = model.values().flatten().copied().collect();
                expected.sort_unstable();
                prop_assert_eq!(current, expected);
                for held in live.iter_mut().filter(|held| !held.replaced) {
                    prop_assert_eq!(held.slot.evicted.try_recv(), Err(TryRecvError::Empty));
                }
            }
        }
    }

    fn waiting(arrival: Arrival) -> super::Waiting {
        match arrival {
            Arrival::Waiting(waiting) => waiting,
            Arrival::Admitted(_) => panic!("admitted"),
            Arrival::Refused => panic!("refused"),
        }
    }

    fn admitted(arrival: Arrival) -> tokio::sync::OwnedSemaphorePermit {
        match arrival {
            Arrival::Admitted(permit) => permit,
            Arrival::Waiting(_) => panic!("waiting"),
            Arrival::Refused => panic!("refused"),
        }
    }

    #[tokio::test(start_paused = true)]
    async fn the_admission_line_serves_in_order_refuses_overflow_and_expires() {
        let line = Line::new(2, 2, Duration::from_secs(6));
        let first = admitted(line.arrive());
        let second = admitted(line.arrive());
        let third = waiting(line.arrive());
        let fourth = waiting(line.arrive());
        // Slots and line are full: the next arrival is refused at once.
        assert!(matches!(line.arrive(), Arrival::Refused));
        // The fourth's task runs first, yet the third keeps its turn.
        let fourth = tokio::spawn(fourth.admitted());
        time::sleep(Duration::from_millis(10)).await;
        let third = tokio::spawn(third.admitted());
        time::sleep(Duration::from_secs(1)).await;
        assert!(!third.is_finished() && !fourth.is_finished());
        // A freed slot goes to the first in line, not the second.
        drop(first);
        let third = third.await.unwrap().expect("the first waiter's slot");
        assert!(!fourth.is_finished());
        // The line has room again, and a new arrival queues behind the fourth.
        let fifth = tokio::spawn(waiting(line.arrive()).admitted());
        // The fourth's wait runs out six seconds after it arrived.
        time::sleep(Duration::from_secs(5)).await;
        assert_eq!(fourth.await.unwrap().map(|_| ()), None);
        drop(second);
        let fifth = fifth.await.unwrap().expect("the fifth waiter's slot");
        // Finished admissions free their slots for arrivals that need no line.
        drop(third);
        drop(fifth);
        let _a = admitted(line.arrive());
        let _b = admitted(line.arrive());
        let _c = waiting(line.arrive());
        let _d = waiting(line.arrive());
        assert!(matches!(line.arrive(), Arrival::Refused));
    }

    #[tokio::test(start_paused = true)]
    async fn pace_passes_a_burst_then_spaces_calls() {
        let started = Instant::now();
        let pace = Pace::new(Duration::from_secs(1), 3);
        let far = started + Duration::from_secs(60);
        for _ in 0..3 {
            assert!(pace.wait(far).await);
        }
        assert_eq!(started.elapsed(), Duration::ZERO);
        assert!(pace.wait(far).await);
        assert!(pace.wait(far).await);
        assert_eq!(started.elapsed(), Duration::from_secs(2));
        // An idle period refills the burst.
        time::sleep(Duration::from_secs(10)).await;
        let rested = Instant::now();
        for _ in 0..3 {
            assert!(pace.wait(far).await);
        }
        assert_eq!(rested.elapsed(), Duration::ZERO);
    }

    #[tokio::test(start_paused = true)]
    async fn pace_refuses_a_turn_past_the_deadline_without_using_it() {
        let started = Instant::now();
        let pace = Pace::new(Duration::from_secs(1), 1);
        assert!(pace.wait(started).await);
        assert!(!pace.wait(started + Duration::from_millis(500)).await);
        assert_eq!(started.elapsed(), Duration::ZERO);
        // The refused caller left the next turn at one second.
        assert!(pace.wait(started + Duration::from_secs(1)).await);
        assert_eq!(started.elapsed(), Duration::from_secs(1));
    }

    fn lock_pair(name: &str) -> (fs::File, fs::File) {
        let dir = std::env::temp_dir().join(format!("albedo-iroh-{name}-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("serve.lock");
        let open = || {
            fs::OpenOptions::new()
                .create(true)
                .truncate(false)
                .write(true)
                .open(&path)
                .unwrap()
        };
        (open(), open())
    }

    #[tokio::test(start_paused = true)]
    async fn default_delivery_deadline_waits_for_delivery_wait() {
        let (_retire, retiring) = watch::channel(None);
        let shared = Shared::new(Arc::new(Daemon::new(1, "token").unwrap()), retiring);
        let started = Instant::now();
        shared.delivery_deadline().await;
        assert_eq!(started.elapsed(), DELIVERY_WAIT);
    }

    #[tokio::test(start_paused = true)]
    async fn lock_waits_for_a_closing_companion() {
        let (old, new) = lock_pair("closing");
        old.try_lock().unwrap();
        let started = Instant::now();
        let closing = tokio::spawn(async move {
            time::sleep(Duration::from_millis(175)).await;
            drop(old);
        });
        lock_within(&new, Duration::from_secs(5)).await.unwrap();
        closing.await.unwrap();
        assert_eq!(started.elapsed(), Duration::from_millis(200));
    }

    #[tokio::test(start_paused = true)]
    async fn lock_held_by_a_running_companion_fails_after_the_wait() {
        let (running, new) = lock_pair("running");
        running.try_lock().unwrap();
        let started = Instant::now();
        assert!(matches!(
            lock_within(&new, Duration::from_millis(200)).await,
            Err(fs::TryLockError::WouldBlock)
        ));
        assert_eq!(started.elapsed(), Duration::from_millis(200));
    }
}
