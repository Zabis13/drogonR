# The bind is only a preflight check. Verify the responder after startup.
can_bind_test_port <- function(port) {
  socket <- tryCatch(suppressWarnings(serverSocket(port)), error = function(e) NULL)
  if (is.null(socket)) return(FALSE)
  close(socket)
  TRUE
}

free_port <- function(exclude = integer()) {
  for (port in sample(20000:32000, 32L)) {
    if (!(port %in% exclude) && can_bind_test_port(port)) return(port)
  }
  stop("No free test port among 32 candidates in 20000-32000", call. = FALSE)
}

stop_server <- function(proc) {
  pid <- proc$get_pid()
  if (proc$is_alive()) proc$kill()
  proc$wait(1000L)
  if (!isFALSE(proc$is_alive())) stop("PID=", pid, " did not exit")
  status <- proc$get_exit_status()
  if (length(pid) != 1L || is.na(pid) || pid <= 0L ||
      !identical(proc$get_pid(), pid) ||
      length(status) != 1L || !is.finite(status)) {
    stop("PID=", pid, " exit status unconfirmed")
  }
  invisible(sprintf("PID=%d exit=%d", pid, status))
}

# Publish only once the R event loop runs. Static files are served directly
# by Drogon, outside the R queue, middleware and rate-limit buckets.
install_test_ready <- function(app, mark) {
  force(mark)
  dir <- tempfile("drogonR-ready-")
  stopifnot(dir.create(dir))
  drogonR::dr_static(app, "/__drogonr_ready__", dir)
  later::later(function() {
    mark("R event loop active")
    tmp <- file.path(dir, "pending")
    writeBin(charToRaw(paste0("ready-", Sys.getpid())), tmp)
    stopifnot(file.rename(tmp, file.path(dir, "pid.txt")))
  })
  invisible(app)
}

# Use a fresh connection so that a previous keep-alive response cannot
# identify a new listener. Never follow a redirect to another service.
probe_test_server <- function(port) {
  url <- sprintf("http://127.0.0.1:%d/__drogonr_ready__/pid.txt", port)
  response <- httr2::request(url) |>
    httr2::req_options(fresh_connect = TRUE, forbid_reuse = TRUE,
                       followlocation = FALSE, proxy = "") |>
    httr2::req_timeout(1) |>
    httr2::req_error(is_error = function(resp) FALSE) |>
    httr2::req_perform()
  body <- rawToChar(httr2::resp_body_raw(response))
  status <- httr2::resp_status(response)
  if (status != 200L || !grepl("^ready-[0-9]+$", body)) {
    stop(sprintf("unexpected HTTP %d response %s",
                 status, dQuote(substr(body, 1L, 100L))),
         call. = FALSE)
  }
  as.integer(sub("^ready-", "", body))
}

startup_report <- function(children, port, reason, last_error) {
  bind <- if (can_bind_test_port(port)) "available" else "unavailable"
  worker_logs <- attr(children, "logs")
  logs <- vapply(children, function(p) {
    status <- tryCatch(p$get_exit_status(), error = function(e) NA_integer_)
    info <- sprintf("PID=%d exit=%s", p$get_pid(),
                    if (is.null(status) && isTRUE(p$is_alive())) "running"
                    else if (!length(status) || is.na(status)) "unknown"
                    else as.character(status))
    if (!is.null(worker_logs)) return(info)
    paste(info, "---- stdout ----", tryCatch(p$read_output(), error = conditionMessage),
          "---- stderr ----", tryCatch(p$read_error(), error = conditionMessage), sep = "\n")
  }, character(1))
  for (name in names(worker_logs)) {
    lines <- tryCatch(readLines(worker_logs[[name]], warn = FALSE),
                      error = conditionMessage)
    logs <- c(logs, paste("---- worker", name, "----"), lines)
  }
  paste(sprintf("%s (port=%d, bind before launch=available, bind now=%s)",
                reason, port, bind),
        paste("Last HTTP error:", last_error), paste(logs, collapse = "\n"),
        sep = "\n")
}

wait_ready <- function(children, port, timeout, probe = probe_test_server) {
  deadline <- startup_clock() + timeout
  mark <- attr(children, "mark")
  if (is.null(mark)) mark <- function(stage) NULL
  count <- 0L
  pids <- vapply(children, function(p) as.integer(p$get_pid()), integer(1))
  missing <- pids
  alive <- function() all(vapply(children, function(p) p$is_alive(), logical(1)))
  last_error <- "none"
  report <- function(reason) {
    startup_report(children, port,
                   paste0(reason, "; missing PID(s): ", paste(missing, collapse = ", ")),
                   last_error)
  }
  repeat {
    if (!alive()) break
    count <- count + 1L
    mark(sprintf("HTTP #%d GET /__drogonr_ready__/pid.txt port=%d", count, port))
    result <- tryCatch(probe(port), error = identity)
    if (inherits(result, "error")) {
      last_error <- conditionMessage(result)
      mark(sprintf("HTTP #%d error: %s", count, last_error))
    } else {
      mark(sprintf("HTTP #%d 200 responder PID=%d", count, result))
      if (!result %in% pids) return(report(paste("Unexpected responder PID", result)))
      missing <- setdiff(missing, result)
      if (!alive()) break
      if (!length(missing)) return(NULL)
    }
    if (!alive()) break
    if (startup_clock() >= deadline) {
      return(report(sprintf("Not ready within %ds", timeout)))
    }
    children[[1L]]$wait(100L)
  }
  report("Child exited during startup")
}

# Only retry the startup phase. Keep both reports if the second attempt fails.
start_test_server <- function(launch, cleanup = NULL, timeout = 10,
                              pick_port = free_port, wait = wait_ready,
                              can_bind = can_bind_test_port,
                              emit = startup_output) {
  debug <- identical(Sys.getenv("DROGONR_TEST_DEBUG"), "1")
  origin <- startup_clock()
  path <- tempfile("drogonR-startup-")
  on.exit(unlink(path))
  active <- FALSE
  on.exit(if (active) shutdown(), add = TRUE, after = FALSE)
  mark <- startup_logger(path)
  port <- integer()
  reports <- character()
  shutdown <- function() {
    # dr_stop() can signal a worker without waiting for its final exit.
    problem <- if (!is.null(cleanup)) tryCatch(cleanup(), error = identity)
    exits <- lapply(children, function(p) tryCatch(stop_server(p), error = identity))
    if (inherits(problem, "error")) exits <- c(exits, list(problem))
    failed <- vapply(exits, inherits, logical(1), "error")
    exits[failed] <- lapply(exits[failed], conditionMessage)
    detail <- paste("After cleanup:", paste(unlist(exits), collapse = ", "))
    if (any(failed)) {
      stop(paste(c(reports, detail, "Startup aborted"), collapse = "\n"), call. = FALSE)
    }
    detail
  }
  for (attempt in 1:2) {
    port <- tryCatch(pick_port(port), error = function(e) {
      stop(paste(c(reports, conditionMessage(e)), collapse = "\n"), call. = FALSE)
    })
    header <- sprintf("Startup attempt %d (port=%d)", attempt, port)
    if (attempt == 2L) {
      emit(paste("Retrying once on port", port))
      unlink(path)
    }
    mark(paste(header, "launch requested"))
    children <- tryCatch(launch(port, path), error = function(e) {
      stop(paste(c(reports, header, startup_timeline(path, origin),
                   conditionMessage(e)), collapse = "\n"), call. = FALSE)
    })
    active <- TRUE
    attr(children, "mark") <- mark
    pids <- vapply(children, function(p) p$get_pid(), integer(1))
    mark(paste("Started child PID(s)", paste(pids, collapse = ", ")))
    failure <- wait(children, port, timeout)
    if (is.null(failure)) {
      mark("All expected PIDs ready")
      if (attempt == 2L) emit(reports)
      if (debug) emit(startup_timeline(path, origin))
      if (attempt == 2L) {
        emit(sprintf("Startup retry succeeded on port %d (PID=%s)", port,
                     paste(pids, collapse = ",")))
      }
      active <- FALSE
      return(list(port = port, children = children))
    }
    reports <- c(reports, header, failure, startup_timeline(path, origin))
    active <- FALSE
    reports <- c(reports, shutdown())
    if (!can_bind(port)) {
      reports <- c(reports, sprintf("Port %d still occupied after child exit", port))
    }
  }
  stop(paste(reports, collapse = "\n"), call. = FALSE)
}

# RDS is only needed until the child has read it and answered the probe.
spawn_script <- function(script, arguments, libdir = NULL) {
  env <- Sys.getenv()
  env["R_LIBS"] <- paste(unique(c(libdir, .libPaths())), collapse = .Platform$path.sep)
  env["DROGONR_TEST_HELPER"] <- normalizePath(testthat::test_path("helper-server.R"))
  server <- start_test_server(function(port, path) {
    env["DROGONR_TEST_TRACE"] <- path
    args <- c("--vanilla", testthat::test_path(script), arguments(port))
    startup_logger(path)(paste("Starting Rscript", script))
    list(processx::process$new(
      command = file.path(R.home("bin"), "Rscript"),
      args = args,
      env = env, stdout = "|", stderr = "|"))
  })
  proc <- server$children[[1L]]
  attr(proc, "port") <- server$port
  proc
}

spawn_config <- function(script, config, libdir = NULL) {
  rds <- tempfile("drogonR-test-", fileext = ".rds")
  on.exit(unlink(rds))
  spawn_script(script, function(port) {
    config$port <- port
    saveRDS(config, rds)
    rds
  }, libdir)
}

spawn_server <- function(setup, ...) {
  spawn_config("server-script.R", list(setup = setup, ...))
}

spawn_cpp_server <- function(routes, libdir, cpp_workers = 4L) {
  spawn_config("server-script-cpp.R",
               list(routes = routes, cpp_workers = cpp_workers), libdir)
}

# Skip a test on CRAN (heavy / networking tests should call this).
skip_on_cran_strict <- function() {
  testthat::skip_if(identical(Sys.getenv("NOT_CRAN"), ""),
                    "skipping on CRAN")
}

# DROGONR_TEST_DEBUG=1 prints every server startup. Normally only failures
# and recovered retries reach stderr. Keep diagnostics out of testthat
# message conditions, which can disappear when the test passes.
startup_output <- function(lines) {
  writeLines(lines, stderr())
  flush(stderr())
}

# cli (used by testthat) exposes its monotonic progress timer internally.
# Resolve it in each R process: a native symbol cannot travel through RDS.
startup_clock <- function() .Call(get("clic_get_time", asNamespace("cli")))

startup_logger <- function(path, now = startup_clock) {
  force(path)
  force(now)
  function(stage) {
    # One append per event. Closing the file flushes the line immediately,
    # including when a child stalls before the next stage.
    line <- sprintf("%.6f PID=%d %s\n", now(), Sys.getpid(),
                    gsub("[\r\n]+", " ", stage))
    con <- file(path, open = "ab")
    on.exit(close(con))
    writeBin(charToRaw(line), con)
  }
}

startup_timeline <- function(path, origin) {
  lines <- readLines(path, warn = FALSE)
  at <- as.numeric(sub(" .*", "", lines))
  idx <- order(at)
  elapsed <- at[idx] - origin
  events <- sub("^[^ ]+ ", "", lines[idx])
  # Keep the raw trace complete. In CI show each distinct HTTP outcome
  # once, with its frequency and the time of the last occurrence.
  http <- which(grepl("^PID=[0-9]+ HTTP #[0-9]+ ", events))
  key <- sub(" HTTP #[0-9]+ ", " HTTP ", events[http])
  keep <- rep(TRUE, length(events))
  for (group in split(http, key)) {
    n <- length(group)
    if (n < 2L) next
    i <- group[1L]
    events[i] <- sprintf("%s (x%d, last +%.3fs)", events[i], n, elapsed[group[n]])
    keep[group[-1L]] <- FALSE
  }
  sprintf("[+%.3fs] %s", elapsed[keep], events[keep])
}

child_startup <- function() {
  mark <- startup_logger(Sys.getenv("DROGONR_TEST_TRACE"))
  mark("Rscript started")
  mark
}
