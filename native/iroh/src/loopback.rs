//! A WebSocket carries one encrypted iroh datagram per binary message. Addresses
//! identify open sockets within this endpoint only; they are never advertised.
use std::{
    collections::HashMap,
    io::{self, IoSliceMut},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    task::{Context, Poll, ready},
};

use iroh::endpoint::transports::{
    CustomEndpoint, CustomSender, CustomTransport, RecvInfo, Transmit,
};
use iroh_base::CustomAddr;
use tokio::sync::mpsc;

pub const MAX_PACKET: usize = 2048;
const QUEUE: usize = 128;
const TRANSPORT: u64 = u64::from_be_bytes(*b"albedoWS");

type Packet = (CustomAddr, Vec<u8>);

#[derive(Debug)]
pub struct Hub {
    incoming: mpsc::Sender<Packet>,
    receiver: Mutex<Option<mpsc::Receiver<Packet>>>,
    routes: Arc<Routes>,
    next: AtomicU64,
}

#[derive(Debug, Default)]
struct Routes(Mutex<HashMap<CustomAddr, mpsc::Sender<Vec<u8>>>>);

impl Hub {
    pub fn new() -> Arc<Self> {
        let (incoming, receiver) = mpsc::channel(QUEUE);
        Arc::new(Self {
            incoming,
            receiver: Mutex::new(Some(receiver)),
            routes: Arc::default(),
            next: AtomicU64::new(0),
        })
    }

    pub fn attach(self: &Arc<Self>) -> Link {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let addr = CustomAddr::from_parts(TRANSPORT, &id.to_be_bytes());
        let (tx, rx) = mpsc::channel(QUEUE);
        self.routes.0.lock().unwrap().insert(addr.clone(), tx);
        Link {
            hub: self.clone(),
            addr,
            outgoing: tokio::sync::Mutex::new(rx),
        }
    }
}

pub struct Link {
    pub hub: Arc<Hub>,
    pub addr: CustomAddr,
    outgoing: tokio::sync::Mutex<mpsc::Receiver<Vec<u8>>>,
}

impl Link {
    pub fn receive(&self, data: &[u8]) {
        if !data.is_empty() && data.len() <= MAX_PACKET {
            let _ = self
                .hub
                .incoming
                .try_send((self.addr.clone(), data.to_vec()));
        }
    }

    pub async fn next(&self) -> Option<Vec<u8>> {
        self.outgoing.lock().await.recv().await
    }

    pub fn detach(&self) {
        self.hub.routes.0.lock().unwrap().remove(&self.addr);
    }
}

impl Drop for Link {
    fn drop(&mut self) {
        self.detach();
    }
}

#[derive(Debug)]
struct Socket {
    addresses: n0_watcher::Watchable<Vec<CustomAddr>>,
    routes: Arc<Routes>,
    receiver: mpsc::Receiver<Packet>,
}

impl CustomTransport for Hub {
    fn bind(&self) -> io::Result<Box<dyn CustomEndpoint>> {
        let receiver = self
            .receiver
            .lock()
            .unwrap()
            .take()
            .ok_or_else(|| io::Error::other("loopback already bound"))?;
        Ok(Box::new(Socket {
            addresses: n0_watcher::Watchable::new(Vec::new()),
            routes: self.routes.clone(),
            receiver,
        }))
    }
}

impl CustomEndpoint for Socket {
    fn watch_local_addrs(&self) -> n0_watcher::Direct<Vec<CustomAddr>> {
        self.addresses.watch()
    }

    fn create_sender(&self) -> Arc<dyn CustomSender> {
        self.routes.clone()
    }

    fn poll_recv(
        &mut self,
        cx: &mut Context,
        bufs: &mut [IoSliceMut<'_>],
        metas: &mut [noq_udp::RecvMeta],
        infos: &mut [RecvInfo],
    ) -> Poll<io::Result<usize>> {
        let Some(buf) = bufs.first_mut() else {
            return Poll::Ready(Ok(0));
        };
        while let Some((addr, data)) = ready!(self.receiver.poll_recv(cx)) {
            if data.len() <= buf.len() {
                buf[..data.len()].copy_from_slice(&data);
                metas[0] = noq_udp::RecvMeta::default();
                metas[0].len = data.len();
                metas[0].stride = data.len();
                infos[0] = RecvInfo::new(addr, None);
                return Poll::Ready(Ok(1));
            }
        }
        Poll::Pending
    }
}

impl CustomSender for Routes {
    fn is_valid_send_addr(&self, addr: &CustomAddr) -> bool {
        addr.id() == TRANSPORT
    }

    fn poll_send(
        &self,
        _: &mut Context<'_>,
        dst: &CustomAddr,
        _: Option<&CustomAddr>,
        transmit: &Transmit<'_>,
    ) -> Poll<io::Result<()>> {
        // As with UDP, QUIC handles packet loss. A stalled socket must not
        // block iroh's other paths or keep an unbounded queue of packets.
        if let Some(tx) = self.0.lock().unwrap().get(dst) {
            let size = transmit.segment_size.unwrap_or(transmit.contents.len());
            if (1..=MAX_PACKET).contains(&size) {
                for data in transmit.contents.chunks(size) {
                    let _ = tx.try_send(data.to_vec());
                }
            }
        }
        Poll::Ready(Ok(()))
    }
}
