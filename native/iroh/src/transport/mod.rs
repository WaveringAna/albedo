//! Endpoint setup for the browser, relay measurement and native listeners.
//! Callers own protocol selection, admission and the lifetime of each connection.

use iroh::{
    Endpoint, RelayMode, RelayUrl,
    endpoint::{Builder, QuicTransportConfig, VarInt, presets},
};

#[cfg(not(target_family = "wasm"))]
mod identity;
#[cfg(unix)]
pub(crate) mod link;

/// A listener or dialer confined to IPv4 loopback, without discovery or relays.
///
/// # Errors
/// Returns an error if iroh rejects the loopback bind address.
#[cfg(unix)]
pub fn loopback(port: u16) -> crate::Result<Builder> {
    Ok(Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Disabled)
        .clear_ip_transports()
        .bind_addr((std::net::Ipv4Addr::LOCALHOST, port))?)
}

#[cfg(not(target_family = "wasm"))]
pub use identity::Identity;

/// Use only the configured relay for discovery. Native endpoints can still
/// upgrade a connection to a direct path.
pub fn via_relay(relay: &RelayUrl) -> Builder {
    Endpoint::builder(presets::Minimal).relay_mode(RelayMode::custom([relay.clone()]))
}

/// Start with one bidirectional stream and no datagrams. A protocol can
/// grant more streams after it admits the peer.
pub fn listener(builder: Builder, protocols: &[&[u8]]) -> Builder {
    let config = QuicTransportConfig::builder()
        .max_concurrent_bidi_streams(VarInt::from_u32(1))
        .max_concurrent_uni_streams(VarInt::from_u32(0))
        .datagram_receive_buffer_size(None)
        .build();
    builder
        .alpns(protocols.iter().map(|alpn| alpn.to_vec()).collect())
        .transport_config(config)
}
