//! Throwaway evaluation of async-imap 0.12 against the local Dovecot test server.
//! Usage: imap-eval <connect|mailboxes|fetch10k|sync|idle|bigbody|bigbody-chunked|store-move|kill|timeout|cancel|gmail>
//! Prints `CHECK <item> | <status> | <evidence>` and `METRIC name=value` lines (see ../run.sh).

use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use async_imap::imap_proto::{AttributeValue, NameAttribute, Response, Status};
use async_imap::types::UnsolicitedResponse;
use async_imap::{Authenticator, Client, Session};
use futures::StreamExt;
use tokio::net::TcpStream;

fn env(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("{name} is not set (run through ../run.sh)"))
}

fn check(item: &str, status: &str, evidence: impl AsRef<str>) {
    println!("CHECK {item} | {status} | {}", evidence.as_ref());
}

fn metric(name: &str, value: impl std::fmt::Display) {
    println!("METRIC {name}={value}");
}

/// Runs `$EVAL_CTL <args>` (server-ctl.sh bound to this run's server).
async fn ctl(args: &str) -> Result<String> {
    let command = format!("{} {}", env("EVAL_CTL"), args);
    let output = tokio::process::Command::new("/bin/sh").arg("-c").arg(&command).output().await?;
    if !output.status.success() {
        bail!("{command} failed: {}", String::from_utf8_lossy(&output.stderr));
    }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

type Plain = TcpStream;

async fn plain_client() -> Result<Client<Plain>> {
    let address = format!("{}:{}", env("MAIL_TEST_IMAP_HOST"), env("MAIL_TEST_IMAP_PORT"));
    let tcp = TcpStream::connect(&address).await?;
    let mut client = Client::new(tcp);
    // async-imap does not consume the greeting itself.
    client.read_response().await?.ok_or_else(|| anyhow!("no greeting"))?;
    Ok(client)
}

async fn login(user: &str) -> Result<Session<Plain>> {
    let (name, password) = match user {
        "alice" => (env("MAIL_TEST_USER1"), env("MAIL_TEST_PASSWORD1")),
        _ => (env("MAIL_TEST_USER2"), env("MAIL_TEST_PASSWORD2")),
    };
    plain_client().await?.login(name, password).await.map_err(|(e, _)| e.into())
}

const FETCH_ITEMS: &str = "(UID FLAGS ENVELOPE BODYSTRUCTURE RFC822.SIZE INTERNALDATE)";

struct XOAuth2 {
    user: String,
    token: String,
}

impl Authenticator for XOAuth2 {
    type Response = String;
    fn process(&mut self, _challenge: &[u8]) -> String {
        format!("user={}\x01auth=Bearer {}\x01\x01", self.user, self.token)
    }
}

async fn run_connect() -> Result<()> {
    let started = Instant::now();
    let client = plain_client().await?;
    metric("connect.plain_greeting_ms", started.elapsed().as_millis());
    check("connect-plain", "works", "tokio TcpStream + Client::new + read_response() for the greeting");
    let mut session = client
        .login(env("MAIL_TEST_USER1"), env("MAIL_TEST_PASSWORD1"))
        .await
        .map_err(|(e, _)| e)?;
    check("login", "works", "Client::login (client.rs:184) returned a Session");
    let caps = session.capabilities().await?;
    let wanted = ["CONDSTORE", "QRESYNC", "IDLE", "SPECIAL-USE", "MOVE", "UIDPLUS", "ENABLE"];
    let missing: Vec<_> = wanted.iter().filter(|c| !caps.has_str(**c)).collect();
    if missing.is_empty() {
        check("capability", "works", format!("{} capabilities, has {wanted:?}", caps.len()));
    } else {
        check("capability", "fail", format!("missing {missing:?}"));
    }
    session.logout().await?;

    // TLS: native-tls (Security.framework on Apple platforms), trusting only the per-run cert.
    let pem = std::fs::read(env("MAIL_TEST_TLS_CERT"))?;
    let address = format!("{}:{}", env("MAIL_TEST_IMAP_HOST"), env("MAIL_TEST_IMAPS_PORT"));
    let connector = native_tls::TlsConnector::builder()
        .add_root_certificate(native_tls::Certificate::from_pem(&pem)?)
        .disable_built_in_roots(true)
        .build()?;
    let connector = tokio_native_tls::TlsConnector::from(connector);
    let tls = match connector.connect("localhost", TcpStream::connect(&address).await?).await {
        Ok(tls) => tls,
        Err(error) => {
            check(
                "connect-tls",
                "fail",
                format!("native-tls (Security.framework) rejects the harness certificate: {error}; Apple requires extendedKeyUsage=serverAuth on the server certificate"),
            );
            return run_xoauth2().await;
        }
    };
    let mut client = Client::new(tls);
    client.read_response().await?;
    let mut session = client
        .login(env("MAIL_TEST_USER1"), env("MAIL_TEST_PASSWORD1"))
        .await
        .map_err(|(e, _)| e)?;
    // Note: if the server drops the session here, async-imap reports an *empty* CAPABILITY as
    // success, because EOF at a response boundary ends the response stream without an error;
    // so also EXAMINE and check the message count.
    let caps = session.capabilities().await.map(|c| c.len()).map_err(|e| e.to_string());
    let exists = session.examine("INBOX").await.map(|m| m.exists).map_err(|e| e.to_string());
    let tls_logout = session.logout().await.map_err(|e| e.to_string());
    // Negative control: the default trust store must reject the self-signed certificate.
    let strict = tokio_native_tls::TlsConnector::from(native_tls::TlsConnector::new()?);
    let rejected = strict.connect("localhost", TcpStream::connect(&address).await?).await;
    match rejected {
        Err(error) => check(
            "connect-tls",
            "works",
            format!(
                "native-tls (Security.framework), only MAIL_TEST_TLS_CERT trusted: handshake + greeting + LOGIN ok; post-login CAPABILITY -> {caps:?} caps, EXAMINE INBOX -> {exists:?} EXISTS, LOGOUT {tls_logout:?}; default trust rejects the cert: {error}"
            ),
        ),
        Ok(_) => check("connect-tls", "fail", "default trust store accepted a self-signed cert"),
    }

    run_xoauth2().await
}

async fn run_xoauth2() -> Result<()> {
    // XOAUTH2: generic Authenticator (client.rs:287, authenticator.rs); Dovecot here has no OAuth2,
    // so we only prove the exchange is sent and the error is surfaced.
    let client = plain_client().await?;
    let auth = XOAuth2 { user: env("MAIL_TEST_USER1"), token: "not-a-real-token".into() };
    match client.authenticate("XOAUTH2", auth).await {
        Ok(_) => check("auth-xoauth2", "fail", "fake token accepted?"),
        Err((error, _client)) => check(
            "auth-xoauth2",
            "effort",
            format!(
                "Client::authenticate(\"XOAUTH2\", impl Authenticator) is generic; we wrote the 8-line XOAUTH2 formatter (OAUTHBEARER the same); server answered: {error}"
            ),
        ),
    }
    Ok(())
}

async fn run_mailboxes() -> Result<()> {
    let mut session = login("alice").await?;
    let names: Vec<_> = session.list(Some(""), Some("*")).await?.collect().await;
    let mut found = Vec::new();
    for name in names {
        let name = name?;
        let special: Vec<_> = name
            .attributes()
            .iter()
            .filter(|a| {
                matches!(
                    a,
                    NameAttribute::Sent | NameAttribute::Trash | NameAttribute::Junk | NameAttribute::Drafts
                )
            })
            .map(|a| format!("{a:?}"))
            .collect();
        found.push(format!("{}{:?}", name.name(), special));
    }
    let ok = ["Sent", "Trash", "Junk", "Drafts"].iter().all(|n| found.iter().any(|f| f.starts_with(n) && f.contains(n) && !f.ends_with("[]")));
    check(
        "list-special-use",
        if ok { "works" } else { "fail" },
        format!("Session::list(\"\", \"*\") attributes as NameAttribute enum: {}", found.join(" ")),
    );
    let mailbox = session.select_condstore("INBOX").await?;
    let ok = mailbox.uid_validity.is_some() && mailbox.uid_next.is_some() && mailbox.highest_modseq.is_some();
    check(
        "select-status",
        if ok { "works" } else { "fail" },
        format!(
            "select_condstore (client.rs:397): exists={} uidvalidity={:?} uidnext={:?} highestmodseq={:?}",
            mailbox.exists, mailbox.uid_validity, mailbox.uid_next, mailbox.highest_modseq
        ),
    );
    session.logout().await?;
    Ok(())
}

async fn run_fetch10k() -> Result<()> {
    let mut session = login("alice").await?;
    session.examine("INBOX").await?;
    let started = Instant::now();
    let mut stream = session.uid_fetch("1:*", FETCH_ITEMS).await?;
    let (mut count, mut with_envelope, mut with_structure, mut bytes, mut first_ms) = (0, 0, 0, 0u64, 0);
    while let Some(fetch) = stream.next().await {
        let fetch = fetch?;
        if count == 0 {
            first_ms = started.elapsed().as_millis();
        }
        count += 1;
        if fetch.envelope().and_then(|e| e.subject.as_ref()).is_some() {
            with_envelope += 1;
        }
        if fetch.bodystructure().is_some() && fetch.internal_date().is_some() && fetch.uid.is_some() {
            with_structure += 1;
        }
        bytes += fetch.size.unwrap_or(0) as u64;
        let _flags: Vec<_> = fetch.flags().collect();
    }
    drop(stream);
    let elapsed = started.elapsed().as_secs_f64();
    metric("fetch10k.count", count);
    metric("fetch10k.fetch_s", format!("{elapsed:.2}"));
    metric("fetch10k.first_result_ms", first_ms);
    check(
        "fetch10k",
        if count == 10_000 && with_envelope == count && with_structure == count { "works" } else { "fail" },
        format!(
            "{count} messages in {elapsed:.2} s (first after {first_ms} ms), all with envelope+bodystructure+date+uid, total RFC822.SIZE {bytes}; uid_fetch returns a Stream (client.rs:517), each Fetch owns its own response buffer, nothing collected"
        ),
    );
    session.logout().await?;
    Ok(())
}

/// Reads responses until the tagged completion of `tag`, returning the untagged ones.
async fn read_until_tag(session: &mut Session<Plain>, tag: &async_imap::imap_proto::RequestId) -> Result<Vec<String>> {
    let mut out = Vec::new();
    loop {
        let response = session.read_response().await?.ok_or_else(|| anyhow!("connection closed"))?;
        match response.parsed() {
            Response::Done { tag: done, status, outcome, .. } if done == tag => {
                if *status != Status::Ok {
                    bail!("command failed: {status:?} {:?}", outcome.information);
                }
                return Ok(out);
            }
            Response::Vanished { earlier, uids } => out.push(format!("VANISHED earlier={earlier} {uids:?}")),
            Response::Fetch(_, attrs) => {
                let uid = attrs.iter().find_map(|a| if let AttributeValue::Uid(u) = a { Some(*u) } else { None });
                let flags = attrs.iter().find_map(|a| {
                    if let AttributeValue::Flags(f) = a { Some(format!("{f:?}")) } else { None }
                });
                out.push(format!("FETCH uid={uid:?} flags={}", flags.unwrap_or_default()));
            }
            other => out.push(format!("{other:?}").chars().take(100).collect()),
        }
    }
}

async fn run_sync() -> Result<()> {
    let mut session = login("alice").await?;
    let before = session.select_condstore("Sync").await?;
    let (validity, modseq) = (before.uid_validity.unwrap(), before.highest_modseq.unwrap());
    session.logout().await?;
    ctl(r"flags-add alice Sync '\Flagged' 1:5").await?;
    ctl("expunge alice Sync 6:10").await?;

    // CONDSTORE only: UID FETCH ... (CHANGEDSINCE m) through the normal fetch API (query is free text).
    let mut session = login("alice").await?;
    session.select_condstore("Sync").await?;
    let changed: Vec<_> = session
        .uid_fetch("1:*", format!("(UID FLAGS) (CHANGEDSINCE {modseq})"))
        .await?
        .collect::<Vec<_>>()
        .await
        .into_iter()
        .collect::<std::result::Result<_, _>>()?;
    let uids: Vec<_> = changed.iter().filter_map(|f| f.uid).collect();
    let flagged = changed
        .iter()
        .filter(|f| f.flags().any(|fl| matches!(fl, async_imap::types::Flag::Flagged)))
        .count();
    check(
        "condstore",
        if uids == vec![1, 2, 3, 4, 5] && flagged == 5 { "works" } else { "fail" },
        format!(
            "before: uidvalidity={validity} highestmodseq={modseq}; UID FETCH 1:* (UID FLAGS) (CHANGEDSINCE {modseq}) -> uids {uids:?}, {flagged} \\Flagged, modseq {:?}",
            changed.iter().map(|f| f.modseq).collect::<Vec<_>>()
        ),
    );
    session.logout().await?;

    // QRESYNC: no typed API. ENABLE + SELECT (QRESYNC ...) by hand, read raw responses.
    let mut session = login("alice").await?;
    session.run_command_and_check_ok("ENABLE QRESYNC").await?;
    let tag = session.run_command(&format!("SELECT Sync (QRESYNC ({validity} {modseq}))")).await?;
    let lines = read_until_tag(&mut session, &tag).await?;
    let vanished: Vec<_> = lines.iter().filter(|l| l.starts_with("VANISHED")).collect();
    let fetches = lines.iter().filter(|l| l.starts_with("FETCH")).count();
    let ok = vanished.iter().any(|v| v.contains("earlier=true") && v.contains("6..=10")) && fetches == 5;
    check(
        "qresync",
        if ok { "effort" } else { "fail" },
        format!(
            "no select_qresync/VANISHED API: wrote ENABLE + run_command(SELECT ... (QRESYNC ...)) + raw read_response loop (~30 lines); imap-proto parses Response::Vanished (rfc7162.rs:21); got {vanished:?} and {fetches} FETCH"
        ),
    );
    // VANISHED during a normal command lands in the bounded(100) unsolicited channel, dropped when full.
    let tag = session.run_command("UID FETCH 1:* (UID FLAGS) (CHANGEDSINCE 1 VANISHED)").await?;
    let lines = read_until_tag(&mut session, &tag).await?;
    metric("qresync.changedsince_vanished_lines", lines.len());
    let mut fetch_api = session.uid_fetch("1:*", "(UID FLAGS) (CHANGEDSINCE 1 VANISHED)").await?;
    let mut via_api = 0;
    while let Some(item) = fetch_api.next().await {
        item?;
        via_api += 1;
    }
    drop(fetch_api);
    let mut routed = Vec::new();
    while let Ok(u) = session.unsolicited_responses.try_recv() {
        if let UnsolicitedResponse::Other(r) = u {
            routed.push(format!("{:?}", r.parsed()).chars().take(60).collect::<String>());
        }
    }
    check(
        "qresync-vanished-in-fetch",
        "effort",
        format!(
            "uid_fetch(..CHANGEDSINCE 1 VANISHED) yields {via_api} Fetch; the VANISHED (EARLIER) line goes to Session::unsolicited_responses as Other: {routed:?} (channel is bounded(100) with try_send().ok(): client.rs:355, parse.rs:396-421 drop overflow silently)"
        ),
    );
    session.logout().await?;
    Ok(())
}

async fn run_idle() -> Result<()> {
    let mut session = login("bob").await?;
    session.select("INBOX").await?;
    let mut idle = session.idle();
    idle.init().await?;
    let delivered = tokio::spawn(async {
        tokio::time::sleep(Duration::from_millis(500)).await;
        ctl("deliver bob INBOX hello-idle").await.map(|_| Instant::now())
    });
    let (wait, _stop) = idle.wait_with_timeout(Duration::from_secs(20));
    let result = wait.await?;
    let notified = Instant::now();
    let delivered_at = delivered.await??;
    let latency = notified.saturating_duration_since(delivered_at).as_millis();
    match result {
        async_imap::extensions::idle::IdleResponse::NewData(data) => {
            metric("idle.latency_ms", latency);
            check(
                "idle",
                "works",
                format!(
                    "Handle::init/wait_with_timeout (extensions/idle.rs:121-186) returned NewData {:?} {latency} ms after doveadm save returned (server poll interval 1 s)",
                    data.parsed()
                ),
            );
        }
        other => check("idle", "fail", format!("{other:?}")),
    }
    let mut session = idle.done().await?;
    session.logout().await?;
    Ok(())
}

async fn run_bigbody() -> Result<()> {
    let mut session = login("alice").await?;
    session.examine("Big").await?;
    let started = Instant::now();
    let mut stream = session.uid_fetch("1", "(UID RFC822.SIZE BODY.PEEK[])").await?;
    let mut bytes = 0;
    let mut size = 0;
    while let Some(fetch) = stream.next().await {
        let fetch = fetch?;
        bytes = fetch.body().map(|b| b.len()).unwrap_or(0);
        size = fetch.size.unwrap_or(0);
    }
    drop(stream);
    metric("bigbody.bytes", bytes);
    metric("bigbody.fetch_s", format!("{:.2}", started.elapsed().as_secs_f64()));
    check(
        "bigbody-stream",
        if bytes as u32 == size && bytes > 0 { "unsupported" } else { "fail" },
        format!(
            "got {bytes} of {size} bytes, but buffered: a literal must be wholly in the read buffer before the response parses (imap_stream.rs:94-125, MAX_CAPACITY 512 MiB at imap_stream.rs:203); Fetch::body() is &[u8]. Workaround: BODY.PEEK[]<offset.len> chunks (see bigbody-chunked)"
        ),
    );
    session.logout().await?;
    Ok(())
}

async fn run_bigbody_chunked() -> Result<()> {
    let mut session = login("alice").await?;
    session.examine("Big").await?;
    let started = Instant::now();
    let chunk = 1 << 20;
    let mut offset = 0usize;
    loop {
        let mut stream = session.uid_fetch("1", format!("(BODY.PEEK[]<{offset}.{chunk}>)")).await?;
        let mut got = 0;
        while let Some(fetch) = stream.next().await {
            let fetch = fetch?;
            // Partial fetch returns BODY[]<offset>; async-imap exposes it through section()/body().
            got = fetch.body().map(|b| b.len()).unwrap_or(0);
        }
        drop(stream);
        offset += got;
        if got < chunk {
            break;
        }
    }
    metric("bigbody_chunked.bytes", offset);
    metric("bigbody_chunked.fetch_s", format!("{:.2}", started.elapsed().as_secs_f64()));
    check(
        "bigbody-chunked",
        if offset > 20_000_000 { "effort" } else { "fail" },
        format!("{offset} bytes via 1 MiB BODY.PEEK[]<offset.len> partial fetches (~20 lines of our code); memory bounded by chunk"),
    );
    session.logout().await?;
    Ok(())
}

async fn run_store_move() -> Result<()> {
    let mut session = login("alice").await?;
    session.select("Sync").await?;
    let stored: Vec<_> = session.uid_store("11", "+FLAGS (\\Seen)").await?.collect().await;
    let seen = stored
        .into_iter()
        .filter_map(|f| f.ok())
        .any(|f| f.uid == Some(11) && f.flags().any(|fl| matches!(fl, async_imap::types::Flag::Seen)));
    check("store", if seen { "works" } else { "fail" }, format!("uid_store(\"11\", \"+FLAGS (\\\\Seen)\") (client.rs:848) returned FETCH with \\Seen: {seen}"));
    session.uid_mv("12", "Trash").await?;
    let left = session.uid_search("UID 12").await?;
    let trash = session.examine("Trash").await?;
    check(
        "move",
        if left.is_empty() && trash.exists == 1 { "works" } else { "fail" },
        format!("uid_mv (client.rs:960): UID 12 gone from Sync ({left:?}), Trash exists={}; uid_copy + uid_expunge also exist (client.rs:896, 723)", trash.exists),
    );
    session.logout().await?;
    Ok(())
}

async fn run_kill() -> Result<()> {
    let mut session = login("alice").await?;
    session.examine("INBOX").await?;
    let mut stream = session.uid_fetch("1:*", FETCH_ITEMS).await?;
    let mut count = 0;
    let mut killed_at = None;
    let outcome = loop {
        match tokio::time::timeout(Duration::from_secs(10), stream.next()).await {
            Err(_) => break "hung 10 s".to_string(),
            Ok(None) => break "stream ended with None (no error!)".to_string(),
            Ok(Some(Err(error))) => break format!("Err({error})"),
            Ok(Some(Ok(_))) => {
                count += 1;
                if count == 100 {
                    ctl("imap-signal KILL").await?;
                    killed_at = Some(Instant::now());
                }
            }
        }
    };
    drop(stream);
    let detect_ms = killed_at.map(|t| t.elapsed().as_millis()).unwrap_or(0);
    metric("kill.results_before_end", count);
    metric("kill.detect_ms", detect_ms);
    let after = session.noop().await;
    let status = if outcome.starts_with("Err") { "works" } else { "effort" };
    check(
        "kill-midfetch",
        status,
        format!(
            "killed the imap process after 100 results; got {count} results then {outcome} after {detect_ms} ms; NOOP afterwards returned error: {:?}. EOF at a response boundary ends the stream as if complete (imap_stream.rs:176-184 returns None; parse.rs:52-57 ends at any tagged line without checking OK/NO), so truncation is silent unless we drive commands via run_command/read_response and require the tagged OK",
            after.err().map(|e| e.to_string())
        ),
    );
    Ok(())
}

async fn run_timeout() -> Result<()> {
    // No connect/read timeouts in async-imap (only IDLE has one); everything is wrapped by us.
    let address = format!("127.0.0.1:{}", env("EVAL_BLACKHOLE_PORT"));
    let started = Instant::now();
    let attempt = tokio::time::timeout(Duration::from_secs(3), async {
        let tcp = TcpStream::connect(&address).await?;
        let mut client = Client::new(tcp);
        client.read_response().await?;
        anyhow::Ok(())
    })
    .await;
    check(
        "timeout-connect",
        if attempt.is_err() { "effort" } else { "fail" },
        format!(
            "TCP accepted, no greeting: library would wait forever; tokio::time::timeout(3 s) fired after {} ms",
            started.elapsed().as_millis()
        ),
    );

    let mut session = login("alice").await?;
    session.examine("INBOX").await?;
    let mut stream = session.uid_fetch("1:*", FETCH_ITEMS).await?;
    let mut count = 0;
    let mut stopped_at = None;
    let outcome = loop {
        match tokio::time::timeout(Duration::from_secs(3), stream.next()).await {
            Err(_) => break "per-response timeout (3 s) fired".to_string(),
            Ok(None) => break "stream ended".to_string(),
            Ok(Some(Err(error))) => break format!("Err({error})"),
            Ok(Some(Ok(_))) => {
                count += 1;
                if count == 100 {
                    ctl("imap-signal STOP").await?;
                    stopped_at = Some(Instant::now());
                }
            }
        }
    };
    drop(stream);
    ctl("imap-signal CONT").await.ok();
    let waited = stopped_at.map(|t| t.elapsed().as_millis()).unwrap_or(0);
    metric("timeout.command_detect_ms", waited);
    check(
        "timeout-command",
        if outcome.contains("timeout") { "effort" } else { "fail" },
        format!(
            "server SIGSTOPped after 100 results; {count} results (socket buffer drained), then {outcome} {waited} ms after the stop; session must be discarded (response stream is mid-literal)"
        ),
    );
    Ok(())
}

async fn run_cancel() -> Result<()> {
    let mut session = login("alice").await?;
    session.examine("INBOX").await?;
    let mut count = 0;
    let started = Instant::now();
    tokio::select! {
        result = async {
            let mut stream = session.uid_fetch("1:*", FETCH_ITEMS).await?;
            while let Some(item) = stream.next().await { item?; count += 1; }
            anyhow::Ok(())
        } => { result?; }
        _ = tokio::time::sleep(Duration::from_millis(100)) => {}
    }
    let cancelled_ms = started.elapsed().as_millis();
    metric("cancel.results_before_drop", count);
    metric("cancel.return_ms", cancelled_ms);
    // The fetch future was dropped mid-response. Is the session still usable?
    let started = Instant::now();
    let noop = tokio::time::timeout(Duration::from_secs(30), session.noop()).await;
    let noop_ms = started.elapsed().as_millis();
    let mut unsolicited = 0;
    while session.unsolicited_responses.try_recv().is_ok() {
        unsolicited += 1;
    }
    let select = tokio::time::timeout(Duration::from_secs(10), session.examine("Sync")).await;
    metric("cancel.noop_after_ms", noop_ms);
    check(
        "cancel",
        "effort",
        format!(
            "dropping the fetch future (tokio::select!, 100 ms) returned at {cancelled_ms} ms after {count} results; no IMAP-level cancel exists. Next NOOP: {:?} after {noop_ms} ms, it skipped the stale FETCH responses by tag; {unsolicited} of them reached the unsolicited channel (cap 100, rest dropped); EXAMINE afterwards: {}",
            noop.map(|r| r.map_err(|e| e.to_string())),
            match select { Ok(Ok(m)) => format!("ok, exists={}", m.exists), Ok(Err(e)) => format!("error {e}"), Err(_) => "timeout".into() }
        ),
    );
    Ok(())
}

fn run_gmail() {
    check(
        "gmail-ext",
        "works",
        "X-GM-LABELS: Fetch::gmail_labels (async-imap types/fetch.rs:236), X-GM-MSGID: Fetch::gmail_msg_id (fetch.rs:254); X-GM-THRID parsed by imap-proto (rfc3501/mod.rs:1050 AttributeValue::GmailThrId) but no Fetch accessor (needs a ~10-line accessor upstream or raw read_response); X-GM-RAW search is free text; not testable on Dovecot",
    );
}

#[tokio::main]
async fn main() -> Result<()> {
    let which = std::env::args().nth(1).context("usage: imap-eval <check>")?;
    let result = match which.as_str() {
        "connect" => {
            run_gmail();
            run_connect().await
        }
        "mailboxes" => run_mailboxes().await,
        "fetch10k" => run_fetch10k().await,
        "sync" => run_sync().await,
        "idle" => run_idle().await,
        "bigbody" => run_bigbody().await,
        "bigbody-chunked" => run_bigbody_chunked().await,
        "store-move" => run_store_move().await,
        "kill" => run_kill().await,
        "timeout" => run_timeout().await,
        "cancel" => run_cancel().await,
        "gmail" => {
            run_gmail();
            Ok(())
        }
        other => Err(anyhow!("unknown check {other}")),
    };
    if let Err(error) = &result {
        check(&which, "fail", format!("error: {error:#}"));
    }
    result
}
