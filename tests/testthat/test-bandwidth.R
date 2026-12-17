# End-to-end checks for dr_serve(bandwidth =): per-connection egress
# shaping enforced on the Drogon I/O thread.
#
# Heavy: spawns a real Rscript server per test.
#
# Sizes are kept small deliberately -- the point is to observe the delay
# a token bucket imposes, and a payload just past the burst does that as
# well as a huge one while keeping the suite fast.

# 256 KiB of payload behind a 64 KiB/s bucket: the burst covers the
# first 64 KiB, the remaining 192 KiB take ~3s.
KIB       <- 1024L
PAYLOAD_N <- 256L * KIB
RATE      <- 64L * KIB

bw_spawn <- function(bandwidth = 0, burst = NULL) {
  setup <- function(app) {
    # Random bytes, not a run of 'x': a compressible body would be gzipped
    # down to a few hundred bytes, fit entirely inside the burst, and the
    # shaping under test would never engage.
    set.seed(42)
    body <- rawToChar(as.raw(sample(33:126, 256L * 1024L, replace = TRUE)))
    dr_get(app, "/big",   function(req) dr_response(body))
    dr_get(app, "/small", function(req) dr_response("ok"))
    app
  }
  spawn_server(setup, bandwidth = bandwidth, bandwidth_burst = burst)
}

bw_fetch <- function(port, path = "/big", timeout = 30) {
  t0 <- Sys.time()
  resp <- httr2::request(sprintf("http://127.0.0.1:%d%s", port, path)) |>
    httr2::req_timeout(timeout) |>
    # Ask for the body verbatim. httr2 defaults to Accept-Encoding: gzip,
    # and shaping the compressed stream is not what these tests measure.
    httr2::req_headers(`Accept-Encoding` = "identity") |>
    httr2::req_perform()
  list(elapsed = as.numeric(difftime(Sys.time(), t0, units = "secs")),
       size    = length(httr2::resp_body_raw(resp)))
}

test_that("an unshaped server returns the whole body promptly", {
  skip_on_cran_strict()
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")

  proc <- bw_spawn()
  on.exit(stop_server(proc), add = TRUE)
  port <- attr(proc, "port")

  r <- bw_fetch(port)
  expect_equal(r$size, PAYLOAD_N)
  # No shaping: this is a loopback transfer, well under a second.
  expect_lt(r$elapsed, 2)
})

test_that("bandwidth shaping delays a body larger than the burst", {
  skip_on_cran_strict()
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")

  proc <- bw_spawn(bandwidth = RATE, burst = RATE)
  on.exit(stop_server(proc), add = TRUE)
  port <- attr(proc, "port")

  r <- bw_fetch(port)

  # The body must still arrive intact -- shaping delays bytes, it never
  # drops them. A truncated read here is the regression that matters.
  expect_equal(r$size, PAYLOAD_N)

  # 256 KiB through a 64 KiB bucket refilling at 64 KiB/s: 64 KiB is free,
  # the other 192 KiB cost ~3s. Bounds are loose enough for a loaded CI
  # box but tight enough to fail if shaping silently does nothing.
  expect_gt(r$elapsed, 1.5)
  expect_lt(r$elapsed, 10)
})

test_that("a body within the burst is not delayed", {
  skip_on_cran_strict()
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")

  # Bucket larger than the payload: shaping is configured but never bites.
  proc <- bw_spawn(bandwidth = RATE, burst = PAYLOAD_N * 2)
  on.exit(stop_server(proc), add = TRUE)
  port <- attr(proc, "port")

  r <- bw_fetch(port)
  expect_equal(r$size, PAYLOAD_N)
  expect_lt(r$elapsed, 2)
})
