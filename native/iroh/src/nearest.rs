//! `albedo-iroh nearest <relay>...`: which of the candidate relays this
//! computer connects to fastest.
//!
//! Every candidate gets its own endpoint, with that candidate as its only
//! relay, and all of them start at once. The first endpoint whose relay
//! connection is up names the winner: it reached a working relay in the
//! fewest round trips, and it proved the relay works, which a latency probe
//! alone does not. A candidate that has not connected by then is slower, so
//! nothing it could still do would change the answer, and the order of the
//! arguments does not matter. A candidate that never connects inside the
//! budget is left out. The command prints the winner in the spelling
//! `albedo-iroh relay` writes, closes every endpoint, and keeps no state.

use std::{future::Future, sync::Mutex, time::Duration};

use albedo_iroh::{Result, parse_relay};
use futures_util::{StreamExt, stream::FuturesUnordered};
use iroh::{Endpoint, RelayMode, RelayUrl, Watcher, endpoint::presets};
use tokio::time::{self, Instant};

/// How long the whole measurement may take, from the first bind to the first
/// connected relay. A relay connection from a working network is up in well
/// under a second.
const MEASURE_TIMEOUT: Duration = Duration::from_secs(6);

/// How long closing the endpoints may take before the process exits anyway.
/// With `MEASURE_TIMEOUT` it stays inside the daemon's eight-second deadline.
const CLOSE_TIMEOUT: Duration = Duration::from_secs(1);

/// Parses every candidate, refusing the whole list when any one is not a relay
/// `serve` would use, or when there is none.
///
/// # Errors
///
/// Fails for an empty list or a candidate `parse_relay` refuses.
pub fn candidates(values: &[&str]) -> Result<Vec<RelayUrl>> {
    if values.is_empty() {
        return Err("name at least one relay".into());
    }
    values.iter().map(|value| parse_relay(value)).collect()
}

/// Whether `status`, each home relay with whether it is connected, shows a
/// working connection to `relay`, and not only a relay iroh chose and is
/// still dialing.
pub fn connected<'a>(
    status: impl IntoIterator<Item = (&'a RelayUrl, bool)>,
    relay: &RelayUrl,
) -> bool {
    status.into_iter().any(|(url, up)| up && url == relay)
}

/// The value of the first attempt to finish with one, when that happens
/// before `deadline`. An attempt that finishes with `None` drops out.
pub async fn first<T>(
    attempts: impl IntoIterator<Item = impl Future<Output = Option<T>>>,
    deadline: Instant,
) -> Option<T> {
    let mut pending: FuturesUnordered<_> = attempts.into_iter().collect();
    time::timeout_at(deadline, async {
        while let Some(outcome) = pending.next().await {
            if outcome.is_some() {
                return outcome;
            }
        }
        None
    })
    .await
    .ok()
    .flatten()
}

/// Measures `candidates` and returns the one this computer connected to
/// first.
///
/// # Errors
///
/// Fails when no candidate connected within `MEASURE_TIMEOUT`, endpoint setup
/// included.
pub async fn measure(candidates: Vec<RelayUrl>) -> Result<String> {
    let deadline = Instant::now() + MEASURE_TIMEOUT;
    let bound = Mutex::new(Vec::new());
    let winner = first(
        candidates.iter().map(|relay| attempt(relay, &bound)),
        deadline,
    )
    .await;
    let endpoints = bound.into_inner().expect("bound endpoints mutex poisoned");
    let closing = endpoints.iter().map(Endpoint::close);
    let _ = time::timeout(CLOSE_TIMEOUT, futures_util::future::join_all(closing)).await;
    winner
        .map(|relay| relay.to_string())
        .ok_or_else(|| "no relay connected in time".into())
}

/// Binds an endpoint with `relay` as its only relay, keeps it in `bound` so
/// it is closed however the measurement ends, and finishes with `relay` once
/// the endpoint is connected to it.
async fn attempt<'a>(relay: &'a RelayUrl, bound: &Mutex<Vec<Endpoint>>) -> Option<&'a RelayUrl> {
    let endpoint = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::custom([relay.clone()]))
        .bind()
        .await
        .ok()?;
    let mut status = endpoint.home_relay_status();
    bound
        .lock()
        .expect("bound endpoints mutex poisoned")
        .push(endpoint);
    let mut value = status.get();
    while !connected(
        value
            .iter()
            .map(|entry| (entry.url(), entry.is_connected())),
        relay,
    ) {
        value = status.updated().await.ok()?;
    }
    Some(relay)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn candidates_refuse_an_empty_list_and_any_unusable_relay() {
        assert!(candidates(&[]).is_err());
        assert!(candidates(&["https://relay.example.org", "http://relay.example.org"]).is_err());
        let parsed = candidates(&["https://Relay.Example.org:443", "https://b.example.org/"])
            .expect("both are HTTPS origins");
        let spelled: Vec<String> = parsed.iter().map(ToString::to_string).collect();
        assert_eq!(
            spelled,
            ["https://relay.example.org/", "https://b.example.org/"]
        );
    }

    #[test]
    fn only_a_connected_candidate_counts() {
        let listed = candidates(&["https://a.example.org", "https://b.example.org"]).unwrap();
        let [a, b] = [&listed[0], &listed[1]];
        assert!(!connected([], a));
        assert!(!connected([(a, false)], a));
        assert!(!connected([(b, true)], a));
        assert!(connected([(b, false), (a, true)], a));
    }

    #[tokio::test(start_paused = true)]
    async fn the_fastest_success_wins_in_any_order() {
        let after = |ms: Option<u64>, outcome: Option<&'static str>| async move {
            match ms {
                Some(ms) => {
                    time::sleep(Duration::from_millis(ms)).await;
                    outcome
                }
                None => std::future::pending().await,
            }
        };
        let deadline = Instant::now() + Duration::from_secs(6);
        let attempts = [
            (Some(300), Some("west")),
            (Some(50), None),
            (Some(120), Some("east")),
            (None, Some("blocked")),
        ];
        for rotation in 0..attempts.len() {
            let mut order = attempts.to_vec();
            order.rotate_left(rotation);
            let started = Instant::now();
            let won = first(order.iter().map(|(ms, value)| after(*ms, *value)), deadline).await;
            assert_eq!(won, Some("east"), "rotation {rotation}");
            assert_eq!(started.elapsed(), Duration::from_millis(120));
        }
    }

    #[tokio::test(start_paused = true)]
    async fn nothing_wins_when_no_attempt_succeeds_by_the_deadline() {
        let after = |ms: Option<u64>, outcome: Option<&'static str>| async move {
            match ms {
                Some(ms) => {
                    time::sleep(Duration::from_millis(ms)).await;
                    outcome
                }
                None => std::future::pending().await,
            }
        };
        let started = Instant::now();
        let deadline = started + Duration::from_secs(6);
        let attempts = [
            (Some(10), None),
            (None, Some("blocked")),
            (Some(7000), Some("late")),
        ];
        let won = first(
            attempts.iter().map(|(ms, value)| after(*ms, *value)),
            deadline,
        )
        .await;
        assert_eq!(won, None);
        assert_eq!(started.elapsed(), Duration::from_secs(6));
        let failed = [(Some(10), None::<&str>), (Some(20), None)];
        let won = first(
            failed.iter().map(|(ms, value)| after(*ms, *value)),
            deadline,
        )
        .await;
        assert_eq!(won, None);
    }
}
