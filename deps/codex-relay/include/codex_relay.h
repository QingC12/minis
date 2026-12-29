#ifndef CODEX_RELAY_H
#define CODEX_RELAY_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque handle to one in-flight /responses stream.
typedef struct CodexRelayHandle CodexRelayHandle;

/// Starts a streaming POST request on the shared Rust runtime and blocks until
/// the response headers arrive (or the request fails).
///
/// - url:          full endpoint URL, e.g. https://relay.example/v1/responses
/// - headers_json: JSON object mapping header name -> value (UTF-8). Values are
///                 passed to the wire verbatim (Authorization lives here).
/// - body:         raw UTF-8 JSON body. Sent byte-for-byte; the kernel does not
///                 re-serialize it, so key ordering produced by the caller stays.
/// - timeout_ms:   how long to wait for response headers; negative = no limit.
///
/// Never returns NULL: failures are reported through codex_relay_status (-1) and
/// codex_relay_last_error().
CodexRelayHandle *codex_relay_start(const char *url,
                                    const char *headers_json,
                                    const char *body,
                                    long timeout_ms);

/// HTTP status of the response, or -1 when no response was received.
int codex_relay_status(const CodexRelayHandle *handle);

/// JSON object of the response headers (e.g. for 429 Retry-After / rate-limit
/// fields). Caller releases the returned string with codex_relay_free_string().
char *codex_relay_response_headers(const CodexRelayHandle *handle);

/// Blocks until the next SSE line (split on '\n', trailing '\r' stripped) or the
/// stream ends. Returns a malloc'ed UTF-8 string that must be released with
/// codex_relay_free_string(), or NULL at end-of-stream / on error / timeout.
/// - timeout_ms: negative = wait indefinitely; >= 0 = poll bound in milliseconds.
char *codex_relay_next_line(CodexRelayHandle *handle, long timeout_ms);

/// Human-readable text of the last transport/stream error ("" when none).
/// Caller releases with codex_relay_free_string().
char *codex_relay_last_error(const CodexRelayHandle *handle);

/// Aborts the in-flight request and unblocks any pending codex_relay_next_line.
void codex_relay_cancel(CodexRelayHandle *handle);

/// Releases the handle (cancels if still running). Safe to call once.
void codex_relay_free(CodexRelayHandle *handle);

/// Frees strings returned by codex_relay_next_line / codex_relay_last_error.
void codex_relay_free_string(char *s);

/// Static kernel version banner (do not free).
const char *codex_relay_version(void);

#ifdef __cplusplus
}
#endif

#endif /* CODEX_RELAY_H */
