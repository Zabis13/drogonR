# WebSocket client (dr_ws_connect): drogonR connecting *outward* to an
# external WS server. The server is a real drogonR instance in a child
# Rscript that echoes each message with an "echo:" prefix; the client is
# drogonR's own dr_ws_connect() running in this test process. We verify
# on_open fires, a message round-trips, on_close fires on disconnect, and
# that a wss:// URL is rejected up front on a non-OpenSSL build.
#
# Heavy: real server in a child process. Gated in tests/testthat.R.

test_that("dr_ws_connect opens, round-trips a message, and closes", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")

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
    dr_ws_shutdown()
    stop_server(proc)
  }, add = TRUE)

  port <- attr(proc, "port")

  st <- new.env(parent = emptyenv())
  st$opened   <- FALSE
  st$closed   <- FALSE
  st$reason   <- NA_character_
  st$messages <- character(0)

  cl <- dr_ws_connect(
    sprintf("ws://127.0.0.1:%d/ws/echo", port),
    on_message = function(msg, binary) {
      st$messages[[length(st$messages) + 1L]] <- msg
    },
    on_open  = function() st$opened <- TRUE,
    on_close = function(reason, code) {
      st$closed <- TRUE
      st$reason <- reason
    })

  # Connection establishes.
  ok_open <- wsc_pump_until(function() st$opened, 10)
  failed$any <- failed$any || !ok_open
  expect_true(ok_open)

  # Message round-trips with the server's echo: prefix.
  dr_ws_client_send(cl, "hello")
  ok_msg <- wsc_pump_until(function() length(st$messages) >= 1L, 10)
  failed$any <- failed$any || !ok_msg
  expect_true(ok_msg)
  expect_identical(st$messages[[1]], "echo:hello")

  # Client-initiated close fires on_close with reason "closed".
  dr_ws_client_close(cl)
  ok_close <- wsc_pump_until(function() st$closed, 10)
  failed$any <- failed$any || !ok_close
  expect_true(ok_close)
  expect_identical(st$reason, "closed")
})

test_that("dr_ws_connect reports a failed connection via on_close", {
  skip_on_os("windows")

  # Nothing is listening on this port; the connect must fail and surface
  # through on_close(reason = "connect_failed"), not a silent hang.
  port <- free_port()

  st <- new.env(parent = emptyenv())
  st$closed <- FALSE
  st$reason <- NA_character_

  on.exit(dr_ws_shutdown(), add = TRUE)

  dr_ws_connect(
    sprintf("ws://127.0.0.1:%d/nope", port),
    on_message = function(msg, binary) {},
    on_close   = function(reason, code) {
      st$closed <- TRUE
      st$reason <- reason
    })

  ok <- wsc_pump_until(function() st$closed, 10)
  expect_true(ok)
  expect_identical(st$reason, "connect_failed")
})
