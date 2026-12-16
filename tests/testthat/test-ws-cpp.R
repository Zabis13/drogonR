# dr_ws_cpp: WebSocket routes served entirely by a compiled C backend
# (drogonRtestbackend) with no per-frame trip through R. Covers the
# IO-thread echo path and a detached-thread streaming path (which
# exercises the conn_id handle staying valid for lookup across threads).
# Heavy: builds the backend, spawns a real server, uses a real WS client.
# The spawn/wait helpers (free_port, spawn_ws_cpp_server,
# stop_ws_cpp_server, wait_ready_post) live in helper-ws.R so both this
# file and test-ws-batching.R can use them when run in isolation.

test_that("dr_ws_cpp: C backend echoes frames and greets on connect", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")
  skip_if_not_installed("websocket")
  libdir <- ensure_cpp_backend()

  port <- free_port()
  proc <- spawn_ws_cpp_server(
    list(list(kind = "ws", method = "GET", path = "/ws/echo",
              package = "drogonRtestbackend", callable = "ws_echo")),
    port, libdir)
  on.exit(stop_ws_cpp_server(proc), add = TRUE)
  wait_ready_post(port)

  h <- ws_open(port, "/ws/echo")
  # backend greets on connect
  expect_true(ws_wait_messages(h, 1L))
  expect_equal(h$messages[[1]], "cpp-welcome")

  # and echoes each frame
  h$ws$send("hello-cpp")
  expect_true(ws_wait_messages(h, 2L))
  expect_equal(h$messages[[2]], "hello-cpp")

  h$ws$close()

  # A native handler must never see Ping/Pong as application data. Check
  # continuation type and embedded zero bytes without going through R strings.
  ws_wire_client(port, function(con) {
    ws_read_packet(con, 1, "cpp-welcome")
    writeBin(c(ws_packet(2, as.raw(c(0, 1)), FALSE), ws_packet(9, "p"),
               ws_packet(10, "q"), ws_packet(0, as.raw(255))), con)
    ws_read_packet(con, 10, "p")
    ws_read_packet(con, 2, as.raw(c(0, 1, 255)))
    writeBin(ws_packet(8, ws_status_bytes(1000L)), con)
    ws_read_packet(con, 8, ws_status_bytes(1000L))
  }, path = "/ws/echo")
})

test_that("dr_ws_cpp: detached backend thread streams multiple frames", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("processx")
  skip_if_not_installed("websocket")
  libdir <- ensure_cpp_backend()

  port <- free_port()
  proc <- spawn_ws_cpp_server(
    list(list(kind = "ws", method = "GET", path = "/ws/stream",
              package = "drogonRtestbackend", callable = "ws_stream")),
    port, libdir)
  on.exit(stop_ws_cpp_server(proc), add = TRUE)
  wait_ready_post(port)

  h <- ws_open(port, "/ws/stream")
  # one message kicks off a detached thread that emits tok-1..tok-3;
  # this proves the conn_id handle stays valid across threads.
  h$ws$send("go")
  expect_true(ws_wait_messages(h, 3L, timeout = 10))
  expect_equal(h$messages, c("tok-1", "tok-2", "tok-3"))

  h$ws$close()
})
