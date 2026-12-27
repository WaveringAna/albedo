use std::{
    cell::{Cell, RefCell},
    collections::HashMap,
    path::Path,
    rc::{Rc, Weak},
};

use futures_util::{StreamExt, stream::FuturesUnordered};
use iroh::{
    Endpoint, EndpointAddr, EndpointId,
    endpoint::{Connection, Incoming},
};
use serde_json::json;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, BufReader, copy_bidirectional},
    net::{UnixListener, UnixStream},
    sync::{OnceCell, Semaphore, mpsc},
    time::{Instant, timeout},
};

use super::{ALPN, Destination};
use crate::{
    Result,
    transport::link::{self, ADMISSION, report},
};

const MAX_HANDSHAKES: usize = 8;
const MAX_LINKS: usize = 64;
const MAX_SOCKETS: usize = 128;

// One task drives all links. Dropping the task drops every Unix socket and
// in-flight handshake. The table holds no connection alive on its own.
struct Pool<'a> {
    endpoint: &'a Endpoint,
    peers: RefCell<HashMap<EndpointId, Weak<Peer>>>,
    ready: mpsc::Sender<Rc<Peer>>,
}

struct Peer {
    connection: OnceCell<Connection>,
    touched: Cell<Instant>,
}

impl Peer {
    fn established(&self) -> Result<&Connection> {
        self.connection
            .get()
            .ok_or_else(|| "mesh link not ready".into())
    }
}

pub(super) async fn serve(
    endpoint: &Endpoint,
    path: &Path,
    listener: UnixListener,
    local: bool,
) -> Result<()> {
    let (ready, mut established) = mpsc::channel(MAX_LINKS);
    let pool = Pool {
        endpoint,
        peers: RefCell::default(),
        ready,
    };
    let budget = Semaphore::new(MAX_SOCKETS);
    let mut handshakes = FuturesUnordered::new();
    let mut links = FuturesUnordered::new();
    let mut dials = FuturesUnordered::new();
    loop {
        tokio::select! {
            incoming = endpoint.accept() => {
                let incoming = incoming.ok_or("mesh endpoint closed")?;
                if handshakes.len() < MAX_HANDSHAKES {
                    handshakes.push(pool.accept(incoming));
                } else {
                    incoming.refuse();
                }
            }
            socket = listener.accept(), if dials.len() < MAX_SOCKETS => {
                dials.push(pool.dial(socket?.0, local));
            }
            Some(peer) = established.recv() => {
                if links.len() < MAX_LINKS {
                    links.push(listen(peer, path, &budget));
                } else if let Some(connection) = peer.connection.get() {
                    connection.close(1u32.into(), b"mesh link limit");
                }
            }
            Some(result) = handshakes.next() => report(result),
            Some(result) = links.next() => report(result),
            Some(result) = dials.next() => report(result),
        }
    }
}

async fn listen(peer: Rc<Peer>, path: &Path, budget: &Semaphore) -> Result<()> {
    let connection = peer.established()?;
    let preface = format!("{}\n", json!({"id":connection.remote_id().to_string()}));
    link::serve(connection, path, preface.as_bytes(), budget, || {
        Rc::strong_count(&peer) == 1 && peer.touched.get().elapsed() >= link::IDLE
    })
    .await
}

impl Pool<'_> {
    fn lookup(&self, id: EndpointId) -> Option<Rc<Peer>> {
        let peer = self.peers.borrow().get(&id)?.upgrade()?;
        if peer
            .connection
            .get()
            .and_then(Connection::close_reason)
            .is_some()
        {
            return None;
        }
        Some(peer)
    }

    fn insert(&self, id: EndpointId, peer: &Rc<Peer>) {
        let mut peers = self.peers.borrow_mut();
        if peers.len() >= MAX_LINKS {
            peers.retain(|_, value| value.strong_count() > 0);
        }
        peers.insert(id, Rc::downgrade(peer));
    }

    async fn accept(&self, incoming: Incoming) -> Result<()> {
        let connection = timeout(ADMISSION, incoming).await??;
        if connection.alpn() != ALPN {
            return Err("unexpected mesh protocol".into());
        }
        let id = connection.remote_id();
        let peer = Rc::new(Peer {
            connection: OnceCell::new_with(Some(connection)),
            touched: Cell::new(Instant::now()),
        });
        // Simultaneous dials converge on the lower ID's outgoing connection.
        // The other one drains its existing streams before the idle timeout.
        if id < self.endpoint.id() || self.lookup(id).is_none() {
            self.insert(id, &peer);
        }
        self.ready.try_send(peer).map_err(|_| "mesh link limit")?;
        Ok(())
    }

    async fn connect(&self, address: EndpointAddr) -> Result<Rc<Peer>> {
        let id = address.id;
        let peer = self.lookup(id).unwrap_or_else(|| {
            let peer = Rc::new(Peer {
                connection: OnceCell::new(),
                touched: Cell::new(Instant::now()),
            });
            self.insert(id, &peer);
            peer
        });
        peer.connection
            .get_or_try_init(|| async {
                let connection = self.endpoint.connect(address, ALPN).await?;
                self.ready
                    .try_send(peer.clone())
                    .map_err(|_| "mesh link limit")?;
                Result::Ok(connection)
            })
            .await?;
        Ok(peer)
    }

    async fn dial(&self, socket: UnixStream, local: bool) -> Result<()> {
        let mut socket = BufReader::new(socket);
        let opened = timeout(ADMISSION, async {
            let address = Destination::read(&mut socket, local).await?;
            self.open(address).await
        })
        .await
        .unwrap_or_else(|_| Err("mesh dial timed out".into()));
        let (peer, mut stream) = match opened {
            Ok(link) => link,
            Err(error) => {
                let message: String = error.to_string().chars().take(512).collect();
                let response = json!({"ok": false, "error": message});
                socket.write_all(format!("{response}\n").as_bytes()).await?;
                return Ok(());
            }
        };
        socket.write_all(b"{\"ok\":true}\n").await?;
        let connection = peer.established()?;
        tokio::select! {
            result = copy_bidirectional(&mut socket, &mut stream) => result?,
            error = connection.closed() => return Err(error.into()),
        };
        peer.touched.set(Instant::now());
        Ok(())
    }

    async fn open(&self, address: EndpointAddr) -> Result<(Rc<Peer>, link::Stream)> {
        let peer = self.connect(address).await?;
        let connection = peer.established()?;
        let mut stream = link::open(connection).await?;
        // Confirm that incoming.sock is reachable before acknowledging a dial.
        if stream.read_u8().await? != 0 {
            return Err("mesh stream refused".into());
        }
        Ok((peer, stream))
    }
}
