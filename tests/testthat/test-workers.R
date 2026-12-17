# Multi-process worker tests. The test process itself is the
# supervisor — it calls dr_serve(workers > 1) directly, then drives
# real HTTP traffic, then dr_stop() to reap the children. This works
# in a single R session because the supervisor never starts Drogon
# locally (which can only run once per process); only worker children
# do, and each child is a fresh R session.

# RDS preserves the shared app environment. Mount the PID file in each
# worker's own tempdir before that process registers its routes.
worker_setup <- function(app, hook, path, helper) {
  force(app)
  force(hook)
  force(path)
  force(helper)
  function() {
    source(helper, local = TRUE)
    mark <- startup_logger(path)
    mark("Worker hook entered (configuration and drogonR loaded)")
    if (!is.null(hook)) hook()
    install_test_ready(app, mark)
    mark("Worker hook completed")
  }
}
# Load the helpers in the worker, keeping the supervisor's test environment
# out of the RDS payload.
environment(worker_setup) <- baseenv()

start_workers <- function(app, workers = 2L, on_worker_start = NULL, ...) {
  helper <- normalizePath(testthat::test_path("helper-server.R"))
  logs <- c(stdout = tempfile(), stderr = tempfile())
  on.exit(unlink(logs))
  launch <- function(port, path) {
    mark <- startup_logger(path)
    setup <- worker_setup(app, on_worker_start, path, helper)
    # dr_serve() starts workers with inherited stdout and stderr. Redirect
    # just for the spawn, restoring the supervisor's descriptors on return.
    stopifnot(file.create(logs))
    out <- processx::conn_create_file(logs[["stdout"]], write = TRUE)
    on.exit(close(out), add = TRUE)
    err <- processx::conn_create_file(logs[["stderr"]], write = TRUE)
    on.exit(close(err), add = TRUE)
    old_out <- processx::conn_set_stdout(out, drop = FALSE)
    on.exit({
      processx::conn_set_stdout(old_out)
      close(old_out)
    }, add = TRUE)
    old_err <- processx::conn_set_stderr(err, drop = FALSE)
    on.exit({
      processx::conn_set_stderr(old_err)
      close(old_err)
    }, add = TRUE)
    mark(sprintf("Starting %d workers", workers))
    suppressMessages(dr_serve(app, port = port, workers = workers,
                              on_worker_start = setup, ...))
    mark("Supervisor dr_serve returned")
    children <- drogonR:::.drogonR_state$worker_procs
    attr(children, "logs") <- logs
    children
  }
  server <- start_test_server(launch, cleanup = dr_stop, timeout = 20)
  server$port
}

count_listeners <- function(port) {
  # Count LISTEN sockets on a given port across /proc/net/tcp{,6}.
  # SO_REUSEPORT means each worker gets its own listening socket on the
  # same port, so this returns N for `workers = N`. We rely on the
  # invariant, not on observed traffic distribution (which the kernel
  # is free to skew).
  port_hex <- toupper(sprintf("%04X", port))
  n <- 0L
  for (f in c("/proc/net/tcp", "/proc/net/tcp6")) {
    if (!file.exists(f)) next
    lines <- readLines(f, warn = FALSE)
    if (length(lines) < 2L) next
    rows <- lines[-1]
    fields <- strsplit(trimws(rows), "\\s+")
    for (row in fields) {
      if (length(row) < 4L) next
      local <- row[2]                              # "ADDR:PORT"
      st <- row[4]                                 # state, 0A == LISTEN
      if (identical(st, "0A") &&
          identical(sub(".*:", "", local), port_hex)) {
        n <- n + 1L
      }
    }
  }
  n
}

test_that("workers > 1 binds N listeners on the same port (SO_REUSEPORT)", {
  skip_on_os("windows")
  skip_if(!file.exists("/proc/net/tcp"), "needs /proc/net/tcp (Linux)")
  skip_if_not_installed("httr2")
  skip_if_not_installed("parallel")

  app <- dr_app() |>
    dr_get("/ok", function(req) "ok")
  port <- start_workers(app, workers = 3L)
  on.exit(dr_stop(), add = TRUE)

  expect_equal(count_listeners(port), 3L)
})

test_that("on_worker_start runs once per worker before serving", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("parallel")

  marker_dir <- tempfile("drogonR-mark-")
  dir.create(marker_dir)
  on.exit(unlink(marker_dir, recursive = TRUE), add = TRUE)

  app <- dr_app() |>
    dr_get("/ok", function(req) "ok")
  start_workers(app, on_worker_start = function() {
    cat("started\n", file = file.path(marker_dir, Sys.getpid()), append = TRUE)
  })
  on.exit(dr_stop(), add = TRUE)
  # Ignore markers left by a failed startup attempt.
  pids <- dr_status()$pid
  expect_length(pids, 2L)
  for (pid in pids) {
    expect_identical(readLines(file.path(marker_dir, pid)), "started")
  }
})

test_that("on_worker_start failure: child exits, supervisor sees dead pids", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("parallel")

  port <- free_port()
  app <- dr_app() |>
    dr_get("/x", function(req) "x")
  suppressMessages(dr_serve(app, port = port, threads = 1L, workers = 2L,
           on_worker_start = function() stop("nope")))
  on.exit(dr_stop(), add = TRUE)

  # This test expects startup to fail. Never retry it.
  for (child in drogonR:::.drogonR_state$worker_procs) child$wait(2000L)
  s <- suppressMessages(dr_status())
  expect_equal(nrow(s), 2L)
  expect_true(all(!s$alive))
})

test_that("dr_status reports live workers", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("parallel")

  app <- dr_app() |>
    dr_get("/ok", function(req) "ok")
  start_workers(app)
  on.exit(dr_stop(), add = TRUE)

  s <- dr_status()
  expect_equal(nrow(s), 2L)
  expect_named(s, c("pid", "alive"))
  expect_true(all(s$alive))
  expect_type(s$pid, "integer")
})

test_that("dr_stop reaps workers and clears state", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  skip_if_not_installed("parallel")

  app <- dr_app() |>
    dr_get("/ok", function(req) "ok")
  start_workers(app)
  on.exit(dr_stop(), add = TRUE)

  children <- drogonR:::.drogonR_state$worker_procs
  pids_before <- dr_status()$pid
  expect_length(pids_before, 2L)

  dr_stop()
  for (child in children) child$wait(1000L)
  expect_equal(nrow(dr_status()), 0L)

  # Children should no longer exist on the OS. (kill -0 returns
  # nonzero for unknown / dead pids.)
  for (pid in pids_before) {
    rc <- suppressWarnings(system2("kill", c("-0", pid),
                                   stdout = FALSE, stderr = FALSE))
    expect_false(isTRUE(rc == 0L))
  }
})

test_that("workers install WebSocket routes and per-worker rate limits", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  app <- dr_app() |>
    dr_get("/limited", function(req) "ok") |>
    dr_rate_limit(capacity = 1L, window = 60, routes = "/limited") |>
    dr_ws("/ws", function(conn, msg, binary) dr_ws_send(conn, msg))
  port <- start_workers(app, host = "127.0.0.1", bandwidth = 1024 * 1024)
  on.exit(dr_stop(), add = TRUE)
  ws_wire_client(port, function(con) {
    writeBin(ws_packet(1, "echo"), con)
    ws_read_packet(con, 1, "echo")
    writeBin(ws_packet(8, ws_status_bytes(1000)), con)
    ws_read_packet(con, 8, ws_status_bytes(1000))
  })
  req <- httr2::request(sprintf("http://127.0.0.1:%d/limited", port)) |>
    httr2::req_error(is_error = function(resp) FALSE) |>
    httr2::req_timeout(5)
  codes <- replicate(3, httr2::resp_status(httr2::req_perform(req)))
  expect_equal(codes[1], 200)
  expect_true(429 %in% codes)
})

test_that("workers restore native streaming and WebSocket handlers", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")
  ensure_cpp_backend()
  app <- dr_app() |>
    dr_post_cpp_stream("/tick", "drogonRtestbackend", "tick") |>
    dr_ws_cpp("/ws", "drogonRtestbackend", "ws_echo")
  port <- start_workers(app, host = "localhost")
  on.exit(dr_stop(), add = TRUE)
  resp <- httr2::request(sprintf("http://127.0.0.1:%d/tick", port)) |>
    httr2::req_body_raw(charToRaw("2")) |>
    httr2::req_timeout(5) |>
    httr2::req_perform()
  expect_match(httr2::resp_body_string(resp), "data: 2", fixed = TRUE)
  ws_wire_client(port, function(con) {
    ws_read_packet(con, 1, "cpp-welcome")
    writeBin(ws_packet(8, ws_status_bytes(1000)), con)
    ws_read_packet(con, 8, ws_status_bytes(1000))
  })
})

test_that("workers > 1 errors on Windows", {
  skip_if(.Platform$OS.type != "windows",
          "only meaningful on Windows")
  app <- dr_app() |> dr_get("/", function(req) "ok")
  expect_error(dr_serve(app, workers = 2L),
               "not supported on Windows")
})
