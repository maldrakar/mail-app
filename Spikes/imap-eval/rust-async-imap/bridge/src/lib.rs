//! Minimal UniFFI bridge: Swift calls async Rust functions built on async-imap.

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::time::Duration;

use async_imap::{Client, Session};
use futures::StreamExt;
use tokio::net::TcpStream;

uniffi::setup_scaffolding!();

/// Errors crossing the boundary; UniFFI maps this to a Swift `enum ImapError: Error`.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum ImapError {
    #[error("connection failed: {message}")]
    Connection { message: String },
    #[error("authentication failed: {message}")]
    Authentication { message: String },
    #[error("protocol error: {message}")]
    Protocol { message: String },
}

impl From<async_imap::error::Error> for ImapError {
    fn from(error: async_imap::error::Error) -> Self {
        match error {
            async_imap::error::Error::Io(e) => ImapError::Connection { message: e.to_string() },
            other => ImapError::Protocol { message: other.to_string() },
        }
    }
}

impl From<std::io::Error> for ImapError {
    fn from(error: std::io::Error) -> Self {
        ImapError::Connection { message: error.to_string() }
    }
}

#[derive(uniffi::Record)]
pub struct BridgeStats {
    pub progress: u32,
    pub completed: bool,
    pub dropped_before_completion: bool,
}

static PROGRESS: AtomicU32 = AtomicU32::new(0);
static COMPLETED: AtomicBool = AtomicBool::new(false);
static DROPPED: AtomicBool = AtomicBool::new(false);

struct DropProbe;
impl Drop for DropProbe {
    fn drop(&mut self) {
        if !COMPLETED.load(Ordering::SeqCst) {
            DROPPED.store(true, Ordering::SeqCst);
        }
    }
}

async fn login(host: &str, port: u16, user: &str, password: &str) -> Result<Session<TcpStream>, ImapError> {
    let tcp = TcpStream::connect((host, port)).await?;
    let mut client = Client::new(tcp);
    client.read_response().await?;
    client
        .login(user, password)
        .await
        .map_err(|(e, _)| ImapError::Authentication { message: e.to_string() })
}

/// Logs in and returns the server's capabilities.
#[uniffi::export(async_runtime = "tokio")]
pub async fn capabilities(host: String, port: u16, user: String, password: String) -> Result<Vec<String>, ImapError> {
    let mut session = login(&host, port, &user, &password).await?;
    let caps = session.capabilities().await?;
    let mut names: Vec<String> = caps.iter().map(|c| format!("{c:?}")).collect();
    names.sort();
    session.logout().await?;
    Ok(names)
}

/// TLS variant (compiled in so the size measurement includes native-tls).
#[uniffi::export(async_runtime = "tokio")]
pub async fn capabilities_tls(host: String, port: u16, cert_pem: String, user: String, password: String) -> Result<u32, ImapError> {
    let cert = native_tls::Certificate::from_pem(cert_pem.as_bytes())
        .map_err(|e| ImapError::Connection { message: e.to_string() })?;
    let connector = native_tls::TlsConnector::builder()
        .add_root_certificate(cert)
        .disable_built_in_roots(true)
        .build()
        .map_err(|e| ImapError::Connection { message: e.to_string() })?;
    let tls = tokio_native_tls::TlsConnector::from(connector)
        .connect("localhost", TcpStream::connect((host.as_str(), port)).await?)
        .await
        .map_err(|e| ImapError::Connection { message: e.to_string() })?;
    let mut client = Client::new(tls);
    client.read_response().await?;
    let mut session = client
        .login(user, password)
        .await
        .map_err(|(e, _)| ImapError::Authentication { message: e.to_string() })?;
    Ok(session.capabilities().await?.len() as u32)
}

/// Fetches every message's flags in `mailbox`, sleeping `delay_ms` per message, so that a caller
/// can cancel it midway. Progress and whether the future was dropped are visible via `bridge_stats`.
#[uniffi::export(async_runtime = "tokio")]
pub async fn slow_flag_scan(
    host: String,
    port: u16,
    user: String,
    password: String,
    mailbox: String,
    delay_ms: u64,
) -> Result<u32, ImapError> {
    PROGRESS.store(0, Ordering::SeqCst);
    COMPLETED.store(false, Ordering::SeqCst);
    DROPPED.store(false, Ordering::SeqCst);
    let _probe = DropProbe;
    let mut session = login(&host, port, &user, &password).await?;
    session.examine(&mailbox).await?;
    let mut stream = session.uid_fetch("1:*", "(UID FLAGS)").await?;
    while let Some(item) = stream.next().await {
        item?;
        PROGRESS.fetch_add(1, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
    }
    COMPLETED.store(true, Ordering::SeqCst);
    Ok(PROGRESS.load(Ordering::SeqCst))
}

/// A cancellation token Swift can trip from `withTaskCancellationHandler`, because the generated
/// Swift glue never cancels the Rust future on its own.
#[derive(uniffi::Object)]
pub struct CancelToken {
    sender: std::sync::Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
    receiver: std::sync::Mutex<Option<tokio::sync::oneshot::Receiver<()>>>,
}

#[uniffi::export]
impl CancelToken {
    #[uniffi::constructor]
    pub fn new() -> std::sync::Arc<Self> {
        let (sender, receiver) = tokio::sync::oneshot::channel();
        std::sync::Arc::new(CancelToken {
            sender: std::sync::Mutex::new(Some(sender)),
            receiver: std::sync::Mutex::new(Some(receiver)),
        })
    }

    pub fn cancel(&self) {
        if let Some(sender) = self.sender.lock().unwrap().take() {
            let _ = sender.send(());
        }
    }
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum ScanError {
    #[error("cancelled")]
    Cancelled,
    #[error("{message}")]
    Imap { message: String },
}

/// Same as `slow_flag_scan`, but stops (dropping the IMAP future and its connection) when `token`
/// is cancelled.
#[uniffi::export(async_runtime = "tokio")]
pub async fn slow_flag_scan_cancellable(
    token: std::sync::Arc<CancelToken>,
    host: String,
    port: u16,
    user: String,
    password: String,
    mailbox: String,
    delay_ms: u64,
) -> Result<u32, ScanError> {
    let receiver = token.receiver.lock().unwrap().take().ok_or(ScanError::Cancelled)?;
    tokio::select! {
        result = slow_flag_scan(host, port, user, password, mailbox, delay_ms) => {
            result.map_err(|e| ScanError::Imap { message: e.to_string() })
        }
        _ = receiver => Err(ScanError::Cancelled),
    }
}

#[uniffi::export]
pub fn bridge_stats() -> BridgeStats {
    BridgeStats {
        progress: PROGRESS.load(Ordering::SeqCst),
        completed: COMPLETED.load(Ordering::SeqCst),
        dropped_before_completion: DROPPED.load(Ordering::SeqCst),
    }
}
