# drogonR

[![R-hub](https://github.com/Zabis13/drogonR/actions/workflows/rhub.yaml/badge.svg)](https://github.com/Zabis13/drogonR/actions/workflows/rhub.yaml)
[![R-hub check on the R Consortium cluster](https://github.com/r-hub2/separate-jaguar-drogonR/actions/workflows/rhub-rc.yaml/badge.svg)](https://github.com/r-hub2/separate-jaguar-drogonR/actions/workflows/rhub-rc.yaml)

High-performance HTTP server for R, powered by the
[Drogon](https://github.com/drogonframework/drogon) C++ framework.

drogonR provides a `plumber`-style API for building REST services and
APIs from R, with substantially higher throughput. The Drogon, Trantor
and JsonCpp sources are bundled and built statically — no external
installation of Drogon is required.

> Development version 0.2.0. See the R-hub badges above for check results.

## Architecture

```
[Drogon I/O threads]  →  [Bounded queue]    →  [R main thread]
        ↑                                              ↓
  Accept HTTP                                  Execute R handler
  Parse request                                Build R response
  HTTP/1.1                                           ↓
        ←──────────── [Response callback] ←───────────
```

* Drogon runs in its own C++ thread; R handlers are dispatched on the
  main R thread via a thread-safe queue.
* Native HTTP handlers run in a separate pool controlled by `cpp_workers`.
  Native WebSocket handlers run directly on the I/O thread.
* On Linux, multiple Rscript processes can listen on the same
  port via `SO_REUSEPORT`. Each has its own R state and request queue.

## Benchmarks

Historical loopback measurements with `wrk -t4 -c50 -d30s` on an AMD
Ryzen 5 5600 (6 cores). The harness measures one server at a time.
Native and cpp-shared use four I/O threads. The shim uses the default
one. Each runs in a single process. The routes return a small JSON
object and a string. The plumber paths wrap scalars in JSON arrays,
so the response bytes differ across implementations.

* **cpp-shared** — `dr_get_cpp()`, handler is a C function in another
  R package, R is not in the request hot path.
* **native** — `dr_app() + dr_get()`, handler is an R closure.
* **plumber-shim** — `drogonR::pr_run(plumber_obj)`, plumber router
  served via drogonR's dispatcher.
* **plumber** — vanilla `plumber::pr_run()`, baseline.

|                                 | drogonR cpp-shared | drogonR native | drogonR plumber-shim | plumber |
|---------------------------------|-------------------:|---------------:|---------------------:|--------:|
| `/ping`      requests/sec       |        **239 428** |        116 159 |               94 400 |   1 078 |
| `/ping`      avg latency        |             200 µs |         822 µs |               591 µs | 44.5 ms |
| `/ping-text` requests/sec       |        **234 753** |        218 163 |               99 276 |   1 069 |
| `/ping-text` avg latency        |             202 µs |         252 µs |               583 µs | 44.9 ms |

These short handlers primarily measure dispatch and serialization costs.
Benchmark your own routes when handler time dominates.

The bench scripts live at `tools/bench/run.sh` (all four servers) and
`tools/bench/profile.sh` (single-route `perf record -g` flame).
Reproduce with `bash tools/bench/run.sh` and `ROUTE=/ping bash
tools/bench/profile.sh`. For an in-depth look at the three drogonR
variants see `vignette("drogonR", package = "drogonR")`.

## Installation

### From source (development)

```r
# Once published:
# install.packages("drogonR")

# From a local checkout:
install.packages("/path/to/drogonR", repos = NULL, type = "source")
```

### Build requirements

* C++17 compiler (GCC ≥ 7, Clang ≥ 5)
* GNU make
* Optional OpenSSL development headers for outbound `wss://` connections

The Unix configure script probes for OpenSSL. The server listener
serves HTTP and `ws://`. Use a reverse proxy for inbound TLS.
You can select the build explicitly.

```bash
R CMD INSTALL --configure-args="--with-openssl"    drogonR
R CMD INSTALL --configure-args="--without-openssl" drogonR
```

## Quick start

```r
library(drogonR)

app <- dr_app() |>
  dr_get("/health", function(req) {
    dr_json(list(status = "ok"))
  }) |>
  dr_get("/users/:id", function(req) {
    # Path parameters: req$params is a named character vector.
    # `:id`, `<id>` and `{id}` are accepted interchangeably.
    dr_json(list(user_id = req$params[["id"]]))
  }) |>
  dr_post("/echo", function(req) {
    body <- dr_body(req, as = "json")
    dr_json(list(received = body))
  })

dr_serve(app, host = "127.0.0.1", port = 8080L, threads = 4L)
```

Try `curl http://127.0.0.1:8080/users/42` from another terminal.
`dr_serve()` returns immediately. In a standalone Rscript, append
`repeat later::run_now(timeoutSecs = 3600)` to keep the process alive
and dispatch callbacks. Interactive R handles this at the prompt.
Call `dr_stop()` in the serving session when finished. An in-process
server needs a fresh R session to start again.

The default bind address is `0.0.0.0` (all IPv4 interfaces).
`localhost` selects `127.0.0.1`. Numeric IPv6 addresses are also accepted.
For request timing, read `attr(req, "accepted_at")`,
`attr(req, "request_start")` and `attr(req, "enqueued_at")` in seconds
since the Unix epoch. See `vignette("mode-native", package = "drogonR")`.

### Response helpers

* `dr_text(body)` — `text/plain; charset=utf-8`
* `dr_html(body)` — `text/html; charset=utf-8`
* `dr_json(x)`   — `application/json`, with a fast C++ path for the
  common shapes
* `dr_redirect(location, status = 302L)` — sets `Location:` and an
  empty body
* `dr_file(path, download_as = NULL)` — reads a file, auto-detects
  the MIME from a built-in table, optionally adds
  `Content-Disposition: attachment`

### Multi-process workers

The default `workers = 1` works on all platforms. On macOS, Windows and
other non-Linux systems, `dr_serve()` raises an error for `workers > 1`.

On Linux, `workers > 1` starts fresh Rscript processes through
`processx`. The parent supervises them. Load models and other per-worker
state in `on_worker_start`. Each process has its own rate limits,
WebSocket rooms and C++ worker pool.

```r
dr_serve(app, port = 8080L, workers = 8L,
         on_worker_start = function() {
           model <<- readRDS("model.rds")
         })

dr_status()   # data frame of worker pids and liveness
```

`dr_stop()` SIGTERMs every worker (with SIGKILL fallback after 2s) and
reaps them.

### Backpressure

Under overload, the request queue between Drogon and R is bounded by
`max_queue` (default `1024`). Once full, incoming requests are
rejected with `503 Service Unavailable` directly from a Drogon I/O
thread — no R-side cost — instead of growing memory unboundedly:

```r
dr_serve(app, port = 8080L, max_queue = 256L)
```

### Streaming responses

For Server-Sent-Events feeds, LLM token streams, or any endpoint
where the client cares about first-byte time more than last-byte
time, return a `dr_stream()` (or the SSE convenience wrapper
`dr_stream_sse()`) instead of a normal response. The dispatcher
opens a chunked response and pumps the generator on the main R
thread one chunk at a time. On client disconnect the generator is
called once with `cancelled = TRUE` so it can release per-stream
state.

```r
app <- dr_app() |>
  dr_get("/sse", function(req) {
    dr_stream_sse(
      state = list(i = 0L, n = 5L),
      generator = function(state, cancelled) {
        if (cancelled) {
          return(list(data = "", state = state, done = TRUE))
        }
        state$i <- state$i + 1L
        list(data  = sprintf("tick %d", state$i),
             state = state, done = state$i >= state$n)
      })
  })
```

See `vignette("streaming", package = "drogonR")` for the full API,
threading caveats, and cancellation contract.

### Rate limiting

Cap how many requests are allowed in a rolling window. The check
runs on the I/O thread before R is invoked; over-budget requests
get HTTP 429 with a `Retry-After` header.

```r
app <- dr_app() |>
  dr_get("/health",    function(req) "ok") |>
  dr_get("/api/users", function(req) dr_json(list(users = c("Ada", "Sam")))) |>
  # 100 req / 60 s, per-route, applied to anything under /api/
  dr_rate_limit(capacity = 100L, window = 60, routes = "/api/")
```

Algorithms: `"sliding_window"` (default), `"fixed_window"`,
`"token_bucket"`. Scope: `"per_route"` (default — each matched route
gets its own bucket) or `"global"` (one bucket shared across the
match set within each worker). For per-IP throttling, use
a reverse proxy. See `vignette("rate-limiting",
package = "drogonR")`.

### Bandwidth shaping

Where rate limiting caps *requests*, `bandwidth` caps *bytes*. Each
connection gets its own token bucket, enforced on the I/O thread as
the response is written — it covers every response body, including
static files, chunked streams and WebSocket frames.

```r
# 1 MiB/s per connection, allowing a 2 MiB burst from idle.
dr_serve(app, port = 8080,
         bandwidth       = 1024 * 1024,
         bandwidth_burst = 2 * 1024 * 1024)
```

The limit is per connection, not a server-wide total; `bandwidth = 0`
(the default) disables shaping. The default burst is twice the rate.

### WebSocket

Register a full-duplex WebSocket endpoint with `dr_ws()`. Unlike the
request/response routes, a connection is long-lived: the server can
push to the client with `dr_ws_send()`. The main R thread receives each
complete text or binary message once. Drogon assembles fragments and
handles Ping, Pong and Close internally.

```r
app <- dr_app() |>
  dr_ws("/ws/echo",
        on_connect = function(conn) dr_ws_send(conn, "welcome"),
        on_message = function(conn, msg, binary) dr_ws_send(conn, msg, binary),
        on_close   = function(conn, code, clean) {
          message("closed with code ", code, ", clean = ", clean)
        })
```

Use `dr_ws_close(conn)` to initiate a close. Existing one-argument
`on_close(conn)` handlers still work. For outbound connections use
`dr_ws_connect()`, `dr_ws_client_send()` and `dr_ws_client_close()`.
See `vignette("websocket", package = "drogonR")` for examples, close
codes and the limits of binary data in R strings.

Broadcast rooms fan a message out to many connections at once, so you
don't have to track handles yourself:

```r
app <- dr_app() |>
  dr_ws("/chat",
        on_connect = function(conn) dr_ws_join(conn, "lobby"),
        on_message = function(conn, msg, binary)
          dr_ws_broadcast("lobby", msg))
```

For a backend that owns the socket and streams from C/C++ (e.g. an LLM
emitting tokens), `dr_ws_cpp(app, path, package, callable)` serves
complete messages with a compiled handler on Drogon's I/O thread, bypassing
R entirely. The handler signature is `drogonr_ws_handler_t` in
`inst/include/drogonR.h`; its `send` callback is thread-safe and may be
called from a detached backend thread.

`dr_ws_cpp()` also accepts three optional guards for backends that
batch many connections into one decode loop (the way `llama-server`
uses `-np N` and its slot timeouts):

```r
app <- dr_app() |>
  dr_ws_cpp("/ws/llm", "myllm", "handler",
            max_conns    = 32,   # refuse the 33rd with WS close 1013
            idle_timeout = 60,   # close after 60s with no outgoing frame
            max_lifetime = 600)  # hard ceiling regardless of activity
```

They are the transport's safety net — a stalled decode thread can't
leak connections, and a scheduler can't oversubscribe the KV-cache —
so a scheduler layered on this ABI doesn't have to re-implement them
itself. All three default to `0` (off).

## License

drogonR itself is released under the MIT license.

Bundled dependencies retain their own licenses. See [LICENSE.note](LICENSE.note)
for Drogon, Trantor, JsonCpp and wepoll, and the
[mman-win32 license](src/mman-win32/LICENSE) for the Windows mmap shim.
