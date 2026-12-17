# WebSocket broadcast rooms: a chat-room server joins every connection to
# one room on connect and broadcasts each incoming message to all members.
# Verifies every connected client receives a message sent by any one of
# them. Heavy: real server in a child Rscript, real WS clients.

ws_reqs <- function() {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")
  skip_if_not_installed("websocket")
}

test_that("a message from one client is broadcast to all room members", {
  ws_reqs()

  setup <- function(app) {
    app |>
      dr_ws("/chat",
            on_connect = function(conn) dr_ws_join(conn, "lobby"),
            on_message = function(conn, msg, binary)
              dr_ws_broadcast("lobby", msg))
  }

  failed <- new.env(parent = emptyenv()); failed$any <- FALSE
  proc   <- spawn_server(setup)
  on.exit({
    if (failed$any) {
      err <- tryCatch(proc$read_error(), error = function(e) "")
      if (nzchar(err)) message("---- child stderr ----\n", err)
    }
    stop_server(proc)
  }, add = TRUE)

  port <- attr(proc, "port")

  # Open three clients into the same room.
  clients <- lapply(1:3, function(i) ws_open(port, "/chat"))

  # Client 1 sends one message; every client (incl. the sender) should
  # receive exactly it, since all three are in the lobby.
  clients[[1]]$ws$send("hi-all")

  ok <- ws_pump_until(function()
    all(vapply(clients, function(h) length(h$messages) >= 1L, logical(1))),
    timeout = 10)
  if (!ok) failed$any <- TRUE
  expect_true(ok)

  for (h in clients) expect_equal(h$messages, "hi-all")

  for (h in clients) h$ws$close()
})

test_that("dr_ws_leave removes a connection from the broadcast set", {
  ws_reqs()

  # Server protocol: sending "join"/"leave" toggles room membership;
  # sending "ping" broadcasts "pong" to the room. A client that left must
  # not receive the pong.
  setup <- function(app) {
    app |>
      dr_ws("/chat",
            on_connect = function(conn) dr_ws_join(conn, "lobby"),
            on_message = function(conn, msg, binary) {
              if (msg == "leave")      dr_ws_leave(conn, "lobby")
              else if (msg == "ping")  dr_ws_broadcast("lobby", "pong")
            })
  }

  failed <- new.env(parent = emptyenv()); failed$any <- FALSE
  proc   <- spawn_server(setup)
  on.exit({
    if (failed$any) {
      err <- tryCatch(proc$read_error(), error = function(e) "")
      if (nzchar(err)) message("---- child stderr ----\n", err)
    }
    stop_server(proc)
  }, add = TRUE)

  port <- attr(proc, "port")

  a <- ws_open(port, "/chat")
  b <- ws_open(port, "/chat")

  # b leaves the room; give the server a beat to process it.
  b$ws$send("leave")
  ws_pump_until(function() FALSE, timeout = 0.5)

  # a triggers a broadcast. Only a (still in the room) should get "pong".
  a$ws$send("ping")
  ok <- ws_pump_until(function() length(a$messages) >= 1L, timeout = 10)
  if (!ok) failed$any <- TRUE
  expect_true(ok)
  # settle: let any (erroneous) delivery to b arrive too.
  ws_pump_until(function() FALSE, timeout = 0.5)

  expect_equal(a$messages, "pong")
  expect_equal(length(b$messages), 0L)

  a$ws$close(); b$ws$close()
})
