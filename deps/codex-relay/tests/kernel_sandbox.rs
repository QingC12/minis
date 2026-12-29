//! Local sandbox tests for the C ABI of codex-relay-core.
//!
//! These spin up a tiny loopback HTTP server and exercise the real reqwest /
//! rustls / hyper pipeline used by the iOS kernel: request header forwarding,
//! byte-exact body, SSE line splitting, HTTP status / response headers, error
//! propagation and cancellation. Run with `cargo test`.

use std::ffi::{CStr, CString};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use codex_relay_core::*;

fn c(s: &str) -> CString {
    CString::new(s).expect("no NUL in test string")
}

fn take_string(ptr: *mut std::os::raw::c_char) -> String {
    assert!(!ptr.is_null(), "expected non-null string");
    let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_owned();
    unsafe { codex_relay_free_string(ptr) };
    s
}

/// Starts a one-shot loopback server that captures the request and replies
/// with `response` (prefixed with `status_line` and `extra_headers`).
fn spawn_server(
    status_line: &'static str,
    extra_headers: &'static str,
    response: &'static str,
) -> (String, mpsc::Receiver<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
    let addr = listener.local_addr().unwrap();
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let (mut stream, _) = listener.accept().expect("accept");
        let mut raw = Vec::new();
        let mut byte = [0u8; 1];
        let mut header_end = None;
        loop {
            match stream.read(&mut byte) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    raw.push(byte[0]);
                    if raw.ends_with(b"\r\n\r\n") {
                        header_end = Some(raw.len());
                        break;
                    }
                }
            }
        }
        let head_len = header_end.unwrap_or(raw.len());
        let head = String::from_utf8_lossy(&raw[..head_len]).to_string();
        let content_length: usize = head
            .lines()
            .find_map(|l| {
                let (k, v) = l.split_once(':')?;
                if k.eq_ignore_ascii_case("content-length") {
                    v.trim().parse().ok()
                } else {
                    None
                }
            })
            .unwrap_or(0);
        while raw.len() < head_len + content_length {
            match stream.read(&mut byte) {
                Ok(0) | Err(_) => break,
                Ok(_) => raw.push(byte[0]),
            }
        }
        let body = String::from_utf8_lossy(&raw[head_len..head_len + content_length]).to_string();
        let _ = tx.send(format!("{head}\n{body}"));

        let reply = format!(
            "HTTP/1.1 {status_line}\r\nContent-Type: text/event-stream\r\n{extra_headers}Connection: close\r\n\r\n{response}"
        );
        let _ = stream.write_all(reply.as_bytes());
        let _ = stream.flush();
    });
    (format!("http://{addr}/v1/responses"), rx)
}

fn drain_lines(handle: *mut CodexRelayHandle) -> Vec<String> {
    let mut lines = Vec::new();
    loop {
        let ptr = codex_relay_next_line(handle, 5000);
        if ptr.is_null() {
            break;
        }
        lines.push(take_string(ptr));
    }
    lines
}

#[test]
fn sse_streaming_preserves_headers_body_and_lines() {
    let body = r#"{"model":"gpt-5","stream":true,"prompt_cache_key":"00000000-0000-5000-8000-000000000001"}"#;
    let headers = r#"{"User-Agent":"codex_cli_rs/0.180.0 (iOS 26.5; arm64) codex_cli","Version":"0.180.0","Openai-Beta":"responses=experimental","Originator":"codex_cli_rs","Chatgpt-Account-Id":"11111111-1111-5111-8111-111111111111","session-id":"00000000-0000-5000-8000-000000000001","x-codex-window-id":"22222222-2222-5222-8222-222222222222","Authorization":"Bearer test-key","Content-Length":"99999"}"#;
    let sse = "data: {\"type\":\"response.created\"}\r\n\r\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"hello\"}\r\n\r\ndata: [DONE]\r\n\r\n";
    let (url, rx) = spawn_server("200 OK", "", sse);

    let handle = codex_relay_start(c(&url).as_ptr(), c(headers).as_ptr(), c(body).as_ptr(), 5000);
    assert!(!handle.is_null());
    assert_eq!(codex_relay_status(handle), 200);
    let resp_headers = take_string(codex_relay_response_headers(handle));
    assert!(resp_headers.contains("text/event-stream"), "{resp_headers}");

    let lines = drain_lines(handle);
    assert_eq!(
        lines,
        vec![
            r#"data: {"type":"response.created"}"#,
            "",
            r#"data: {"type":"response.output_text.delta","delta":"hello"}"#,
            "",
            "data: [DONE]",
            ""
        ]
    );
    assert!(take_string(codex_relay_last_error(handle)).is_empty());
    codex_relay_free(handle);

    let request = rx.recv_timeout(Duration::from_secs(5)).expect("request seen");
    assert!(request.starts_with("POST /v1/responses HTTP/1.1"), "{request}");
    for expected in [
        "user-agent: codex_cli_rs/0.180.0 (iOS 26.5; arm64) codex_cli",
        "version: 0.180.0",
        "openai-beta: responses=experimental",
        "originator: codex_cli_rs",
        "chatgpt-account-id: 11111111-1111-5111-8111-111111111111",
        "x-codex-window-id: 22222222-2222-5222-8222-222222222222",
        "authorization: Bearer test-key",
    ] {
        assert!(
            request.to_ascii_lowercase().contains(&expected.to_ascii_lowercase()),
            "missing {expected} in {request}"
        );
    }
    assert!(request.contains(body), "body not preserved byte-for-byte");
    // Stale Content-Length from Swift must be dropped so hyper computes it.
    assert!(!request.contains("99999"), "stale content-length leaked");
}

#[test]
fn http_error_status_and_headers_are_forwarded() {
    let err_body = r#"{"error":{"message":"rate limit exceeded"}}"#;
    let (url, _rx) = spawn_server("429 Too Many Requests", "Retry-After: 12\r\n", err_body);
    let handle = codex_relay_start(
        c(&url).as_ptr(),
        c("{}").as_ptr(),
        c("{}").as_ptr(),
        5000,
    );
    assert!(!handle.is_null());
    assert_eq!(codex_relay_status(handle), 429);
    let resp_headers = take_string(codex_relay_response_headers(handle));
    assert!(resp_headers.contains("12"), "{resp_headers}");
    let lines = drain_lines(handle);
    assert_eq!(lines, vec![err_body.to_string()]);
    codex_relay_free(handle);
}

#[test]
fn cancel_unblocks_pending_reader() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
    let addr = listener.local_addr().unwrap();
    let url = format!("http://{addr}/v1/responses");
    thread::spawn(move || {
        let (mut stream, _) = listener.accept().expect("accept");
        let mut buf = [0u8; 4096];
        let _ = stream.read(&mut buf);
        let _ = stream.write_all(
            b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: first\r\n\r\n",
        );
        let _ = stream.flush();
        thread::sleep(Duration::from_secs(10));
    });

    let handle = codex_relay_start(c(&url).as_ptr(), c("{}").as_ptr(), c("{}").as_ptr(), 5000);
    assert!(!handle.is_null());
    assert_eq!(codex_relay_status(handle), 200);
    let first = take_string(codex_relay_next_line(handle, 5000));
    assert_eq!(first, "data: first");

    let t0 = Instant::now();
    codex_relay_cancel(handle);
    let ptr = codex_relay_next_line(handle, 5000);
    assert!(ptr.is_null(), "reader must stop after cancel");
    assert!(t0.elapsed() < Duration::from_secs(2), "cancel took too long");
    codex_relay_free(handle);
}

#[test]
fn transport_failure_reports_error() {
    let handle = codex_relay_start(
        c("http://127.0.0.1:1/v1/responses").as_ptr(),
        c("{}").as_ptr(),
        c("{}").as_ptr(),
        5000,
    );
    assert!(!handle.is_null());
    assert_eq!(codex_relay_status(handle), -1);
    let err = take_string(codex_relay_last_error(handle));
    assert!(err.contains("transport error"), "{err}");
    codex_relay_free(handle);
}
