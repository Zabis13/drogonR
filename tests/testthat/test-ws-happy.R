# Happy-path WebSocket: server echoes each message back with an "echo:"
# prefix; client sends two messages and verifies both round-trip in
# order. Heavy: real server in a child Rscript, real WS client via the
# `websocket` package.

# Drive the websocket client's event loop until `pred()` is TRUE or we
# time out. The websocket package dispatches callbacks via later, so we
# have to run the loop ourselves in a non-interactive session.
pump_until <- function(pred, timeout = 10) {
  deadline <- Sys.time() + timeout
  while (!isTRUE(pred())) {
    later::run_now(timeoutSecs = 0.1)
    if (Sys.time() > deadline) return(FALSE)
  }
  TRUE
}

test_that("dr_ws echoes messages back to the client", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")
  skip_if_not_installed("websocket")

  setup <- function(app) {
    app |>
      dr_ws("/ws/echo",
            on_message = function(conn, msg, binary) {
              dr_ws_send(conn, paste0("echo:", msg))
            })
  }

  failed <- new.env(parent = emptyenv()); failed$any <- FALSE
  proc <- spawn_server(setup)
  on.exit({
    if (failed$any) {
      out <- tryCatch(proc$read_output(), error = function(e) "")
      err <- tryCatch(proc$read_error(),  error = function(e) "")
      if (nzchar(out)) message("---- child stdout ----\n", out)
      if (nzchar(err)) message("---- child stderr ----\n", err)
    }
    stop_server(proc)
  }, add = TRUE)

  port <- attr(proc, "port")

  received <- character(0)
  opened   <- FALSE
  url <- sprintf("ws://127.0.0.1:%d/ws/echo", port)
  ws <- websocket::WebSocket$new(url, autoConnect = FALSE)
  ws$onOpen(function(event) opened <<- TRUE)
  ws$onMessage(function(event) received[[length(received) + 1L]] <<- event$data)
  ws$connect()

  if (!pump_until(function() opened)) failed$any <- TRUE
  expect_true(opened)

  ws$send("hello")
  ws$send("world")

  ok <- pump_until(function() length(received) >= 2L)
  if (!ok) failed$any <- TRUE
  expect_true(ok)
  expect_equal(received, c("echo:hello", "echo:world"))

  ws$close()
  pump_until(function() FALSE, timeout = 0.5)  # let close flush
})
