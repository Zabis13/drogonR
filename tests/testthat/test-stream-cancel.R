# End-to-end: client disconnects mid-stream, generator gets one final
# call with cancelled = TRUE, and the dispatcher tears the session
# down. Heavy: real server in a child Rscript, raw socket client.

free_port <- function() sample(20000:65000, 1)

wait_ready <- function(port, path = "/__ping__", timeout = 10) {
  Sys.sleep(0.5)
  deadline <- Sys.time() + timeout
  url <- sprintf("http://127.0.0.1:%d%s", port, path)
  repeat {
    ok <- tryCatch({
      r <- httr2::request(url) |>
        httr2::req_timeout(1) |>
        httr2::req_error(is_error = function(resp) FALSE) |>
        httr2::req_perform()
      !is.null(r)
    }, error = function(e) FALSE)
    if (isTRUE(ok)) return(invisible(TRUE))
    if (Sys.time() > deadline) {
      stop(sprintf("server did not become reachable on :%d within %ds",
                   port, timeout))
    }
    Sys.sleep(0.1)
  }
}

spawn_server <- function(setup, port) {
  script <- testthat::test_path("server-script.R")
  rds    <- tempfile("drogonR-test-", fileext = ".rds")
  saveRDS(list(setup = setup, port = port), rds)
  proc <- processx::process$new(
    command = file.path(R.home("bin"), "Rscript"),
    args    = c("--vanilla", script, rds),
    stdout  = "|", stderr = "|")
  attr(proc, "rds") <- rds
  proc
}

stop_server <- function(proc) {
  rds <- attr(proc, "rds")
  if (proc$is_alive()) {
    tryCatch(proc$kill(), error = function(e) NULL)
  }
  if (!is.null(rds) && file.exists(rds)) unlink(rds, force = TRUE)
}

test_that("stream generator sees cancelled = TRUE after client disconnect", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")

  log_path <- tempfile("drogonR-stream-cancel-", fileext = ".log")
  on.exit(if (file.exists(log_path)) unlink(log_path), add = TRUE)

  port <- free_port()

  setup <- local({
    record <- event_log_writer(log_path)
    function(app) {
      app |>
        dr_get("/__ping__", function(req) "pong") |>
        dr_get("/sse", function(req) {
          dr_stream(
            state = list(i = 0L),
            next_chunk = function(state, cancelled) {
              if (cancelled) {
                record(sprintf("CANCEL %d", state$i))
                return(list(chunk = "", state = state, done = TRUE))
              }
              state$i <- state$i + 1L
              record(sprintf("TICK %d", state$i))
              list(chunk = sprintf("data: %d\n\n", state$i),
                   state = state, done = FALSE)
            })
        })
    }
  })

  failed <- new.env(parent = emptyenv()); failed$any <- FALSE
  proc <- spawn_server(setup, port)
  on.exit({
    if (failed$any) {
      out <- tryCatch(proc$read_output(), error = function(e) "")
      err <- tryCatch(proc$read_error(),  error = function(e) "")
      if (nzchar(out)) message("---- child stdout ----\n", out)
      if (nzchar(err)) message("---- child stderr ----\n", err)
    }
    stop_server(proc)
  }, add = TRUE)

  wait_ready(port, "/__ping__")

  # Raw socket: send a minimal HTTP/1.1 GET, read just enough to know
  # at least two SSE frames have arrived, then close abruptly. Using
  # httr2 here is awkward because we want to forcibly drop the
  # connection mid-stream.
  con <- socketConnection("127.0.0.1", port = port,
                          blocking = TRUE, open = "r+b", timeout = 5)
  # NB: no `Connection: close` — Drogon won't start chunked streaming
  # for a connection it's already going to close, so the dispatcher
  # never pumps next_chunk(). Default is keep-alive on HTTP/1.1.
  writeLines(
    c("GET /sse HTTP/1.1",
      sprintf("Host: 127.0.0.1:%d", port),
      "", ""),
    con, sep = "\r\n")

  # Drain bytes until we've seen "data: 2" go by (= two frames sent).
  # Then close. SSE bodies are chunked; we don't need to parse the
  # chunked framing — substring search on the raw bytes is enough.
  buf <- raw(0)
  deadline <- Sys.time() + 5
  saw_two <- FALSE
  while (Sys.time() < deadline) {
    chunk <- readBin(con, what = "raw", n = 4096L)
    if (length(chunk) > 0L) {
      buf <- c(buf, chunk)
      txt <- rawToChar(buf)
      if (grepl("data: 2", txt, fixed = TRUE)) {
        saw_two <- TRUE
        break
      }
    } else {
      Sys.sleep(0.02)
    }
  }
  close(con)
  if (!saw_two) {
    failed$any <- TRUE
    message("saw_two=FALSE bytes_read=", length(buf),
            " log_exists=", file.exists(log_path))
    if (file.exists(log_path)) {
      message("---- log after read ----\n", read_event_log(log_path)$text)
    }
    if (length(buf) > 0L) {
      message("---- first 400 bytes of response ----\n",
              substr(rawToChar(buf), 1L, 400L))
    }
  }
  expect_true(saw_two, info = "did not receive two SSE frames in time")

  # Poll only for readiness. A prefix such as "CANCEL 1" may grow
  # into "CANCEL 12" before the child writes the newline.
  deadline <- Sys.time() + 5
  cancel_seen <- FALSE
  cancel_pattern <- "^CANCEL [0-9]+$"
  while (Sys.time() < deadline) {
    cancel_seen <- any(grepl(cancel_pattern, read_event_log(log_path)$lines))
    if (cancel_seen) break
    Sys.sleep(0.05)
  }

  # Check for duplicate callbacks and further ticks in one final snapshot.
  Sys.sleep(0.5)
  snapshot <- read_event_log(log_path)
  tick <- grepl("^TICK [0-9]+$", snapshot$lines)
  cancel <- grepl(cancel_pattern, snapshot$lines)
  ticks_after <- sum(tick)
  cancels <- sum(cancel)
  cancel_at <- if (cancels == 1L) {
    as.numeric(sub("^CANCEL ", "", snapshot$lines[cancel]))
  } else NA_real_

  # Preserve the original allowance for one in-flight tick.
  valid <- all(tick | cancel) && is.finite(cancel_at) &&
    cancel_at <= .Machine$integer.max
  frozen <- valid && ticks_after <= cancel_at + 1
  if (!cancel_seen || !frozen) failed$any <- TRUE
  detail <- function(reason) {
    paste0(reason, " (cancels=", cancels, ", cancel_at=", cancel_at,
           ", ticks_after=", ticks_after, ")\n---- raw log ----\n",
           snapshot$text, "---- EOF ----")
  }
  expect_true(cancel_seen, info = detail("No complete CANCEL within 5 seconds"))
  expect_equal(cancels, 1L, info = detail("CANCEL must fire exactly once"))
  reason <- if (any(!tick & !cancel)) {
    paste("Unexpected event log line", which(!tick & !cancel)[1L])
  } else if (!valid) {
    "Invalid or missing CANCEL record"
  } else {
    "Generator kept ticking after CANCEL"
  }
  expect_true(frozen, info = detail(reason))
})
