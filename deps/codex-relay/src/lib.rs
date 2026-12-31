//! codex-relay-core: Codex CLI transport kernel for Minis.
//!
//! Sends Responses API requests through the same client stack family as
//! codex-rs 0.180.0 (reqwest 0.12 -> hyper/h2 -> rustls 0.23 with the aws-lc-rs
//! crypto provider), so TLS ClientHello / ALPN and HTTP/2 settings come from the
//! Rust stack rather than NSURLSession.
//!
//! Scope of the kernel (L1 transport only):
//!   * headers are supplied by Swift (Authorization, User-Agent, Originator,
//!     session-id/thread-id/x-codex-*), with Host and Content-Length left to
//!     hyper so they always match the actual connection and byte length;
//!   * the body is supplied pre-serialized and sent byte-for-byte;
//!   * response lines are surfaced without trailing CR/LF, matching
//!     `URLSession.AsyncBytes.lines`, so Minis' SSE parser is unchanged;
//!   * response headers are retained so Swift can build a URLResponse for
//!     HTTP error mapping (e.g. 429 Retry-After).
//!
//! Threading: one global tokio multi-thread runtime and one shared reqwest
//! Client (connection pooling across turns, like codex-rs). The C API is
//! blocking/pull-based and must be called off the main/cooperative threads.
//! `codex_relay_cancel` / `codex_relay_free` may be called from any thread.

use std::collections::VecDeque;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int, c_long};
use std::panic::AssertUnwindSafe;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, Once, OnceLock};
use std::time::{Duration, Instant};

mod trust_anchors;

use futures_util::{FutureExt, StreamExt};
use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
use tokio::task::AbortHandle;

enum Item {
    /// One SSE line, without the trailing newline / CR.
    Line(String),
    /// Stream ended cleanly.
    Done,
}

struct Inner {
    items: VecDeque<Item>,
    head: bool,
    status: c_int,
    headers_json: Option<String>,
    finished: bool,
    error: Option<String>,
    abort: Option<AbortHandle>,
}

struct Shared {
    inner: Mutex<Inner>,
    cv: Condvar,
}

impl Shared {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(Inner {
                items: VecDeque::new(),
                head: false,
                status: -1,
                headers_json: None,
                finished: false,
                error: None,
                abort: None,
            }),
            cv: Condvar::new(),
        })
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn set_head(&self, status: u16, headers_json: String) {
        let mut inner = self.lock();
        if inner.finished {
            return;
        }
        inner.status = status as c_int;
        inner.headers_json = Some(headers_json);
        inner.head = true;
        drop(inner);
        self.cv.notify_all();
    }

    fn push_line(&self, text: String) {
        let mut inner = self.lock();
        if inner.finished {
            return;
        }
        inner.items.push_back(Item::Line(text));
        drop(inner);
        self.cv.notify_all();
    }

    fn finish(&self) {
        let mut inner = self.lock();
        if inner.finished {
            return;
        }
        inner.items.push_back(Item::Done);
        inner.finished = true;
        inner.abort = None;
        drop(inner);
        self.cv.notify_all();
    }

    fn fail(&self, message: String) {
        let mut inner = self.lock();
        if inner.finished {
            return;
        }
        inner.error = Some(message);
        inner.finished = true;
        inner.abort = None;
        drop(inner);
        self.cv.notify_all();
    }

    /// Aborts the running task (if any) and marks the stream finished so all
    /// blocked readers wake up. Safe to call repeatedly.
    fn cancel(&self) {
        let abort = {
            let mut inner = self.lock();
            inner.finished = true;
            inner.items.clear();
            inner.abort.take()
        };
        self.cv.notify_all();
        if let Some(handle) = abort {
            handle.abort();
        }
    }

    fn timeout_fail(&self, message: String) {
        let abort = {
            let mut inner = self.lock();
            inner.error = Some(message);
            inner.finished = true;
            inner.abort.take()
        };
        self.cv.notify_all();
        if let Some(handle) = abort {
            handle.abort();
        }
    }
}

pub struct CodexRelayHandle {
    shared: Arc<Shared>,
}

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();

fn ensure_crypto_provider() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        // Install codex-rs's rustls provider before reqwest builds ClientConfig;
        // reqwest prefers CryptoProvider::get_default() when one is installed.
        #[cfg(feature = "aws-lc-provider")]
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
        #[cfg(all(not(feature = "aws-lc-provider"), feature = "ring-provider"))]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

fn runtime() -> Option<&'static tokio::runtime::Runtime> {
    if let Some(rt) = RUNTIME.get() {
        return Some(rt);
    }
    let built = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("codex-relay")
        .enable_all()
        .build();
    match built {
        Ok(rt) => {
            let _ = RUNTIME.set(rt);
            RUNTIME.get()
        }
        Err(_) => None,
    }
}

fn http_client(rt: &tokio::runtime::Runtime) -> Result<&'static reqwest::Client, String> {
    if let Some(c) = CLIENT.get() {
        return Ok(c);
    }
    ensure_crypto_provider();
    let _guard = rt.enter();
    // Keep the rustls/h2 TLS stack aligned with codex-rs and reuse a small
    // idle pool (2 connections/host) so multi-turn tool loops avoid a fresh
    // TLS 1.3 + HTTP/2 handshake on every POST. A stale keep-alive connection
    // closed by the relay is recovered by the one-shot fresh-connection retry
    // in `run()` below, which also protects against NSURLError -1005 on the
    // URLSession fallback. System roots stay enabled; the official Let's
    // Encrypt ISRG X1/YR roots are appended so iOS trust stores without YR
    // still verify LE chains.
    let mut builder = reqwest::Client::builder()
        .use_rustls_tls()
        .pool_max_idle_per_host(2)
        .connect_timeout(Duration::from_secs(30));
    match reqwest::Certificate::from_pem_bundle(
        trust_anchors::LETS_ENCRYPT_ANCHORS_PEM.as_bytes(),
    ) {
        Ok(anchors) => {
            for cert in anchors {
                builder = builder.add_root_certificate(cert);
            }
        }
        Err(err) => {
            // Never abort client creation on an embedded-anchor parse error:
            // system roots still work, and Swift falls back to URLSession.
            eprintln!("codex-relay: embedded trust anchor parse failed: {err}");
        }
    }
    let client = builder
        .build()
        .map_err(|e| format!("client build failed: {}", error_chain(&e)))?;
    let _ = CLIENT.set(client);
    Ok(CLIENT.get().expect("client just set"))
}

/// Formats the full `std::error::Error` source chain so iOS logs show the
/// underlying TLS/DNS/h2 cause (e.g. `UnknownIssuer`, `connection reset`)
/// instead of only reqwest's one-line `error sending request for url`.
fn error_chain(err: &(dyn std::error::Error + 'static)) -> String {
    let mut out = err.to_string();
    let mut current = err.source();
    while let Some(source) = current {
        out.push_str(" | caused by: ");
        out.push_str(&source.to_string());
        current = source.source();
    }
    out
}

/// True only for pre-response send errors that can be safely retried on a
/// fresh connection. Never called after response headers arrive, so a retry
/// cannot duplicate a billed model request or replay an SSE stream.
fn is_transport_retryable(chain: &str) -> bool {
    let lower = chain.to_ascii_lowercase();
    ["error sending request", "connection reset", "connection closed",
     "incomplete frame", "shutdown", "broken pipe", "eof occurred"]
        .iter().any(|needle| lower.contains(needle))
}

fn cstr_to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr).to_str().ok().map(str::to_owned) }
}

fn parse_headers(json: &str) -> Vec<(String, String)> {
    let value: serde_json::Value = match serde_json::from_str(json) {
        Ok(v) => v,
        Err(_) => return Vec::new(),
    };
    let Some(map) = value.as_object() else {
        return Vec::new();
    };
    map.iter()
        .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_owned())))
        .collect()
}

fn response_headers_json(response: &reqwest::Response) -> String {
    let mut map = serde_json::Map::new();
    for (name, value) in response.headers().iter() {
        if let Ok(text) = value.to_str() {
            let key = name.as_str().to_string();
            if let Some(existing) = map.get(&key).and_then(|v| v.as_str()) {
                let joined = format!("{existing}, {text}");
                map.insert(key, serde_json::Value::String(joined));
            } else {
                map.insert(key, serde_json::Value::String(text.to_owned()));
            }
        }
    }
    serde_json::to_string(&map).unwrap_or_else(|_| "{}".to_owned())
}

async fn run(url: String, headers: Vec<(String, String)>, body: String, shared: Arc<Shared>) {
    let rt = match runtime() {
        Some(rt) => rt,
        None => {
            shared.fail("tokio runtime unavailable".to_owned());
            return;
        }
    };
    let client = match http_client(rt) {
        Ok(c) => c.clone(),
        Err(msg) => {
            shared.fail(msg);
            return;
        }
    };

    let mut header_map = HeaderMap::new();
    for (name, value) in headers {
        // hyper computes Host and Content-Length from the actual body; a stale
        // Content-Length (body is augmented in Swift) would corrupt framing.
        if name.eq_ignore_ascii_case("host") || name.eq_ignore_ascii_case("content-length") {
            continue;
        }
        if let (Ok(n), Ok(v)) = (
            HeaderName::from_bytes(name.as_bytes()),
            HeaderValue::from_str(&value),
        ) {
            header_map.insert(n, v);
        }
    }

    // Pool reuse improves multi-turn latency; if a relay closed an idle
    // connection before we reused it, retry once on a fresh connection before
    // surfacing the error to Swift (which still has its own URLSession fallback).
    let bytes = body.into_bytes();
    let mut attempted_reconnect = false;
    let response = loop {
        match client
            .post(&url)
            .headers(header_map.clone())
            .body(bytes.clone())
            .send()
            .await
        {
            Ok(r) => break r,
            Err(err) => {
                let chain = error_chain(&err);
                if shared.lock().finished {
                    return;
                }
                if !attempted_reconnect && is_transport_retryable(&chain) {
                    attempted_reconnect = true;
                    continue;
                }
                shared.fail(format!("transport error: {}", chain));
                return;
            }
        }
    };

    let status = response.status().as_u16();
    let headers_json = response_headers_json(&response);
    shared.set_head(status, headers_json);

    let mut stream = response.bytes_stream();
    let mut buf: Vec<u8> = Vec::with_capacity(8192);

    loop {
        match stream.next().await {
            Some(Ok(chunk)) => {
                buf.extend_from_slice(&chunk);
                let mut drained = 0usize;
                while let Some(rel) = buf[drained..].iter().position(|&b| b == b'\n') {
                    let pos = drained + rel;
                    let raw = &buf[drained..pos];
                    let raw = raw.strip_suffix(b"\r").unwrap_or(raw);
                    let text = String::from_utf8_lossy(raw).into_owned();
                    shared.push_line(text);
                    drained = pos + 1;
                }
                if drained > 0 {
                    buf.drain(..drained);
                }
            }
            Some(Err(err)) => {
                shared.fail(format!("stream error: {}", error_chain(&err)));
                return;
            }
            None => break,
        }
    }

    if !buf.is_empty() {
        let trimmed = buf.strip_suffix(b"\r").unwrap_or(&buf);
        shared.push_line(String::from_utf8_lossy(trimmed).into_owned());
    }
    shared.finish();
}

fn make_handle(shared: Arc<Shared>) -> *mut CodexRelayHandle {
    Box::into_raw(Box::new(CodexRelayHandle { shared }))
}

fn error_handle(message: String) -> *mut CodexRelayHandle {
    let shared = Shared::new();
    shared.fail(message);
    make_handle(shared)
}

fn wait_until(
    shared: &Shared,
    deadline: Option<Instant>,
    mut ready: impl FnMut(&Inner) -> bool,
) -> bool {
    let mut inner = shared.lock();
    loop {
        if ready(&inner) {
            return true;
        }
        match deadline {
            Some(dl) => {
                let now = Instant::now();
                if now >= dl {
                    return false;
                }
                let (guard, _) = shared
                    .cv
                    .wait_timeout(inner, dl - now)
                    .unwrap_or_else(|e| e.into_inner());
                inner = guard;
            }
            None => {
                inner = shared
                    .cv
                    .wait(inner)
                    .unwrap_or_else(|e| e.into_inner());
            }
        }
    }
}

#[no_mangle]
pub extern "C" fn codex_relay_start(
    url: *const c_char,
    headers_json: *const c_char,
    body: *const c_char,
    timeout_ms: c_long,
) -> *mut CodexRelayHandle {
    let Some(url) = cstr_to_string(url) else {
        return error_handle("invalid url pointer".to_owned());
    };
    let Some(body) = cstr_to_string(body) else {
        return error_handle("invalid body pointer".to_owned());
    };
    let headers_json = cstr_to_string(headers_json).unwrap_or_else(|| "{}".to_owned());
    let headers = parse_headers(&headers_json);

    let Some(rt) = runtime() else {
        return error_handle("tokio runtime unavailable".to_owned());
    };
    if http_client(rt).is_err() {
        return error_handle("failed to initialize rustls HTTP client".to_owned());
    }

    let shared = Shared::new();
    let task_shared = Arc::clone(&shared);
    let panic_shared = Arc::clone(&shared);
    let task = rt.spawn(async move {
        let result = AssertUnwindSafe(run(url, headers, body, task_shared))
            .catch_unwind()
            .await;
        if result.is_err() {
            panic_shared.fail("internal panic in codex-relay transport".to_owned());
        }
    });
    let abort = task.abort_handle();
    {
        let mut inner = shared.lock();
        if inner.finished {
            abort.abort();
        } else {
            inner.abort = Some(abort);
        }
    }

    // Wait for the response head so the caller can branch on HTTP status before
    // consuming body lines (mirrors URLSession bytes(for:) semantics).
    let deadline = if timeout_ms < 0 {
        None
    } else {
        Some(Instant::now() + Duration::from_millis(timeout_ms as u64))
    };
    let ready = wait_until(&shared, deadline, |inner| inner.head || inner.finished);
    if !ready {
        shared.timeout_fail("timed out waiting for response headers".to_owned());
    }

    make_handle(shared)
}

#[no_mangle]
pub extern "C" fn codex_relay_status(handle: *const CodexRelayHandle) -> c_int {
    if handle.is_null() {
        return -1;
    }
    let h = unsafe { &*handle };
    h.shared.lock().status
}

/// JSON object of response headers ("" / "{}" before headers arrive).
#[no_mangle]
pub extern "C" fn codex_relay_response_headers(
    handle: *const CodexRelayHandle,
) -> *mut c_char {
    let json = if handle.is_null() {
        "{}".to_owned()
    } else {
        let h = unsafe { &*handle };
        let inner = h.shared.lock();
        inner.headers_json.clone().unwrap_or_else(|| "{}".to_owned())
    };
    match CString::new(json) {
        Ok(c) => c.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn codex_relay_next_line(
    handle: *mut CodexRelayHandle,
    timeout_ms: c_long,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let h = unsafe { &*handle };
    let deadline = if timeout_ms < 0 {
        None
    } else {
        Some(Instant::now() + Duration::from_millis(timeout_ms as u64))
    };

    let ready = wait_until(&h.shared, deadline, |inner| {
        !inner.items.is_empty() || inner.finished
    });
    if !ready {
        return std::ptr::null_mut();
    }

    let item = {
        let mut inner = h.shared.lock();
        inner.items.pop_front()
    };

    match item {
        Some(Item::Line(text)) => {
            let cleaned = if text.contains('\0') {
                text.replace('\0', "")
            } else {
                text
            };
            match CString::new(cleaned) {
                Ok(c) => c.into_raw(),
                Err(_) => std::ptr::null_mut(),
            }
        }
        // Queue empty (finished/cancelled) or Done sentinel consumed: EOF.
        Some(Item::Done) | None => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn codex_relay_last_error(handle: *const CodexRelayHandle) -> *mut c_char {
    let message = if handle.is_null() {
        "null handle".to_owned()
    } else {
        let h = unsafe { &*handle };
        h.shared.lock().error.clone().unwrap_or_default()
    };
    match CString::new(message.replace('\0', "")) {
        Ok(c) => c.into_raw(),
        Err(_) => CString::new("")
            .map(CString::into_raw)
            .unwrap_or(std::ptr::null_mut()),
    }
}

#[no_mangle]
pub extern "C" fn codex_relay_cancel(handle: *mut CodexRelayHandle) {
    if handle.is_null() {
        return;
    }
    let h = unsafe { &*handle };
    h.shared.cancel();
}

#[no_mangle]
pub extern "C" fn codex_relay_free(handle: *mut CodexRelayHandle) {
    if handle.is_null() {
        return;
    }
    let h = unsafe { Box::from_raw(handle) };
    h.shared.cancel();
}

#[no_mangle]
pub extern "C" fn codex_relay_free_string(s: *mut c_char) {
    if !s.is_null() {
        unsafe {
            drop(CString::from_raw(s));
        }
    }
}

#[no_mangle]
pub extern "C" fn codex_relay_version() -> *const c_char {
    // Static NUL-terminated storage; valid for the process lifetime.
    concat!("codex-relay-core 0.1.0 (reqwest 0.12 / rustls 0.23 / aws-lc-rs / h2)", "\0")
        .as_ptr() as *const c_char
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn header_parsing_drops_non_strings() {
        let v = parse_headers(r#"{"User-Agent":"codex_cli_rs/0.180.0","n":1}"#);
        assert_eq!(v, vec![("User-Agent".to_owned(), "codex_cli_rs/0.180.0".to_owned())]);
    }

    #[test]
    fn retryable_transport_errors_are_classified() {
        assert!(is_transport_retryable("error sending request for url | caused by: connection reset"));
        assert!(is_transport_retryable("request failed | caused by: connection closed before message completed"));
        assert!(is_transport_retryable("h2 protocol error: stream shutdown"));
        assert!(!is_transport_retryable("invalid peer certificate: UnknownIssuer"));
        assert!(!is_transport_retryable("operation aborted"));
    }
}
