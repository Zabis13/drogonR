# Exercise startup coordination without creating a process or opening a port.
fake_child <- function(pid) {
  alive <- TRUE
  list(get_pid = function() pid, is_alive = function() alive,
       get_exit_status = function() if (!alive) -9L,
       kill = function() alive <<- FALSE, wait = function(timeout) NULL)
}

test_that("readiness needs a response from every worker", {
  children <- list(fake_child(41L), fake_child(42L))
  events <- character()
  attr(children, "mark") <- function(stage) events <<- c(events, stage)
  replies <- c(41L, 41L, 42L)
  calls <- 0L
  probe <- function(port) {
    calls <<- calls + 1L
    replies[[calls]]
  }
  expect_null(wait_ready(children, 21000L, 10, probe))
  expect_equal(calls, 3L)
  expect_length(events, 6L)
  expect_match(events[6L], "HTTP #3 200 responder PID=42")
})

test_that("debug logs the complete startup and normal success is silent", {
  original <- Sys.getenv("DROGONR_TEST_DEBUG", unset = NA_character_)
  on.exit(if (is.na(original)) Sys.unsetenv("DROGONR_TEST_DEBUG") else
    Sys.setenv(DROGONR_TEST_DEBUG = original))
  output <- character()
  run <- function() start_test_server(
    launch = function(port, path) {
      startup_logger(path)("R event loop active")
      list(fake_child(41L))
    },
    pick_port = function(exclude) 21000L,
    wait = function(children, port, timeout) {
      n <- 0L
      wait_ready(children, port, timeout, probe = function(port) {
        n <<- n + 1L
        if (n == 1L) stop("connection refused")
        41L
      })
    },
    emit = function(lines) output <<- c(output, lines)
  )
  Sys.unsetenv("DROGONR_TEST_DEBUG")
  run()
  expect_length(output, 0L)
  Sys.setenv(DROGONR_TEST_DEBUG = "1")
  run()
  expect_true(any(grepl("R event loop active", output)))
  expect_true(any(grepl("HTTP #1 error: connection refused", output)))
  expect_true(any(grepl("HTTP #2 200 responder PID=41", output)))
  expect_true(all(grepl("^\\[\\+[0-9]+[.][0-9]{3}s\\] PID=", output)))
})

test_that("startup stops the first child before retrying on another port", {
  first <- fake_child(41L)
  second <- fake_child(42L)
  ports <- integer()
  output <- character()
  launch <- function(port, path) {
    ports <<- c(ports, port)
    if (length(ports) == 1L) return(list(first))
    expect_false(first$is_alive())
    list(second)
  }
  start <- function() start_test_server(
    launch,
    pick_port = function(exclude) setdiff(21000:21001, exclude)[1L],
    wait = function(children, port, timeout) {
      if (port == 21000L) "startup timeout"
    },
    can_bind = function(port) FALSE,
    emit = function(lines) output <<- c(output, lines)
  )
  server <- start()
  expect_true("startup timeout" %in% output)
  expect_true("Port 21000 still occupied after child exit" %in% output)
  expect_true("Retrying once on port 21001" %in% output)
  expect_true(any(grepl("Startup retry succeeded on port 21001", output)))
  expect_identical(ports, 21000:21001)
  expect_identical(server$port, 21001L)
  expect_true(second$is_alive())
})

test_that("a live child or unknown exit status prevents a retry", {
  for (failure in c("did not exit", "exit status unconfirmed")) {
    child <- fake_child(41L)
    if (failure == "did not exit") child$kill <- function() NULL
    child$get_exit_status <- function() NULL
    other <- fake_child(42L)
    attempts <- 0L
    start <- function() start_test_server(
      launch = function(port, path) {
        attempts <<- attempts + 1L
        list(child, other)
      },
      pick_port = function(exclude) 21000L,
      wait = function(...) "timeout",
      can_bind = function(port) TRUE
    )
    expect_error(start(), paste("PID=41", failure))
    expect_identical(attempts, 1L)
    expect_false(other$is_alive())
  }
})

test_that("two failed starts report both attempts and leave no children", {
  children <- list(fake_child(41L), fake_child(42L))
  attempts <- 0L
  start <- function() start_test_server(
    launch = function(port, path) {
      attempts <<- attempts + 1L
      children[attempts]
    },
    pick_port = function(exclude) setdiff(21000:21001, exclude)[1L],
    wait = function(children, port, timeout) paste("failed on", port),
    can_bind = function(port) TRUE,
    emit = function(lines) NULL
  )
  err <- tryCatch(start(), error = identity)
  expect_match(conditionMessage(err), "failed on 21000")
  expect_match(conditionMessage(err), "failed on 21001")
  expect_identical(attempts, 2L)
  expect_false(any(vapply(children, function(p) p$is_alive(), logical(1))))
})
