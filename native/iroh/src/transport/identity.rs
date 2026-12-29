//! A private iroh endpoint key and the exclusive lease on its directory.

use std::{
    fs,
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::Path,
    time::Duration,
};

use iroh::{Endpoint, EndpointId, RelayUrl, SecretKey, endpoint::Builder};
use tokio::time::{self, Instant};

use crate::Result;

/// A restarted companion starts while the previous one still holds the lock
/// and closes its endpoint, so the lock gets a short wait before it counts as
/// held by another running companion.
const LOCK_WAIT: Duration = Duration::from_secs(5);
const LOCK_RETRY: Duration = Duration::from_millis(50);

/// Keep this alive until every endpoint using the key has closed, including
/// the two endpoints that overlap during a relay move.
pub struct Identity {
    key: SecretKey,
    _lock: fs::File,
}

impl Identity {
    /// Opens an existing identity or creates one on first use.
    ///
    /// # Errors
    /// Returns an error for an unsafe directory, unreadable key or busy lock.
    pub async fn open(state_dir: &Path) -> Result<Self> {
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
                Ok(Self {
                    key: SecretKey::from_bytes(&bytes),
                    _lock: lock,
                })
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
                Ok(Self { key, _lock: lock })
            }
            Err(error) => Err(error.into()),
        }
    }

    /// The public endpoint ID for peer configuration.
    #[must_use]
    pub fn id(&self) -> EndpointId {
        self.key.public()
    }

    /// Binds an endpoint with this identity and the caller's transport settings.
    ///
    /// # Errors
    /// Returns the endpoint bind error.
    pub async fn bind_with(&self, builder: Builder) -> Result<Endpoint> {
        Ok(builder.secret_key(self.key.clone()).bind().await?)
    }

    /// Binds a listener with this identity on a single home relay.
    ///
    /// # Errors
    /// Returns the endpoint bind error. The caller waits for relay readiness.
    pub async fn bind(&self, relay: &RelayUrl, protocol: &[u8]) -> Result<Endpoint> {
        self.bind_with(super::listener(super::via_relay(relay), &[protocol]))
            .await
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

#[cfg(test)]
mod tests {
    use super::*;

    fn state_dir() -> std::path::PathBuf {
        std::env::temp_dir().join(format!("albedo-iroh-{}", SecretKey::generate().public()))
    }

    #[tokio::test(start_paused = true)]
    async fn restarting_waits_for_the_lock_and_keeps_the_endpoint_id() {
        let dir = state_dir();
        let old = Identity::open(&dir).await.unwrap();
        let id = old.key.public();
        let started = Instant::now();
        let closing = tokio::spawn(async move {
            time::sleep(Duration::from_millis(175)).await;
            drop(old);
        });
        let new = Identity::open(&dir).await.unwrap();
        assert_eq!(started.elapsed(), Duration::from_millis(200));
        assert_eq!(new.key.public(), id);
        closing.await.unwrap();
        drop(new);
        fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn lock_held_by_a_running_companion_fails_after_the_wait() {
        let dir = state_dir();
        let running = Identity::open(&dir).await.unwrap();
        let started = Instant::now();
        assert!(Identity::open(&dir).await.is_err());
        assert_eq!(started.elapsed(), LOCK_WAIT);
        drop(running);
        fs::remove_dir_all(dir).unwrap();
    }
}
