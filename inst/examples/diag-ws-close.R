#!/usr/bin/env Rscript
# From the drogonR root: Rscript --vanilla inst/examples/diag-ws-close.R 100 all 2
# Arguments: trials per mode, client|close|rst|frames|all, CPU workers, [trace].
args <- commandArgs(trailingOnly = TRUE)
trials <- if (length(args)) as.integer(args[1L]) else 100L
mode <- if (length(args) > 1L) args[2L] else "client"
workers <- if (length(args) > 2L) as.integer(args[3L]) else 0L
native <- length(args) == 4L
stopifnot(length(args) <= 4L, !native || args[4L] == "trace",
          is.finite(trials), trials > 0L, workers >= 0L, is.finite(workers),
          mode %in% c("client", "close", "rst", "frames", "all"))
modes <- if (mode == "all") c("client", "close", "rst") else mode
for (pkg in c("drogonR", "httr2", "processx", "later", "websocket")) {
  if (!requireNamespace(pkg, quietly = TRUE)) stop("Missing package: ", pkg)
  cat(pkg, as.character(packageVersion(pkg)), "\n")
}
source("tests/testthat/helper-ws.R")
server <- normalizePath("tests/testthat/server-script.R", mustWork = TRUE)
os <- Sys.info()[["sysname"]]
poller <- switch(os, Darwin = "kqueue", Linux = "epoll", "unknown")
cat(R.version.string, find.package("drogonR"), "\n")
cat(os, Sys.info()[["release"]], Sys.info()[["machine"]], "expected poller:", poller, "\n")
if (os == "Darwin") cat("macOS", system2("sw_vers", "-productVersion", stdout = TRUE), "\n")

if (native && (os != "Linux" || !nzchar(Sys.which("strace"))))
  stop("Native tracing requires Linux and strace with stack tracing.")
if (mode != "client" && !nzchar(Sys.which("ruby")))
  stop("The controlled peer requires Ruby.")
cat("Trials per mode:", trials, "modes:", modes, "CPU workers:", workers,
    "native tracing:", native, "\n")

# Per-thread strace files avoid interleaved syscall lines. Match the descriptor
# carrying GET /ws, not the HTTP readiness probe. The kernel can drop endpoint
# names on reset. Keep the fd and the thread in the log for that case.
native_events <- function(prefix, trial, port) {
  logs <- Sys.glob(paste0(prefix, ".*"))
  result <- character()
  for (f in logs) {
    x <- readLines(f, warn = FALSE)
    first <- grep("readv\\(", x)
    first <- first[grepl("\\x47\\x45\\x54\\x20\\x2f\\x77\\x73", x[first], fixed = TRUE)]
    if (!length(first)) next
    fd <- sub("^.*readv\\(([0-9]+).*", "\\1", x[first[1L]])
    calls <- grep("^[0-9]+[.][0-9]+ ", x)
    for (j in which(calls >= first[1L])) {
      k <- calls[j]
      line <- x[k]
      if (!grepl(sprintf("((readv|write|shutdown|close)\\(|EPOLL_CTL_DEL, )%s[<,)]", fd),
                 line)) next
      stamp <- sub(" .*", "", line)
      end <- if (j < length(calls)) calls[j + 1L] - 1L else length(x)
      stack <- x[k:end]
      label <- if (any(grepl("TcpConnectionImpl.*handleClose", stack)))
        "handleClose-in-stack " else ""
      # Prefix only. TCP may split a frame or deliver multiple frames at once.
      if (grepl(" (readv|write)\\(", line)) {
        head <- strsplit(line, '"', fixed = TRUE)[[1L]]
        if (length(head) >= 2L) {
          op <- switch(substr(head[2L], 1L, 4L),
                       "\\x81" = "Text", "\\x82" = "Binary", "\\x88" = "Close",
                       "\\x89" = "Ping", "\\x8a" = "Pong", "")
          if (nzchar(op)) label <- paste0(label, "frame-prefix=", op, " ")
        }
      }
      result <- c(result, sprintf("%s native trial=%d port=%d tid=%s fd=%s %s%s",
        stamp, trial, port, sub(".*[.]", "", f), fd, label, sub("^[^ ]+ ", "", line)))
      if (grepl(" close\\(", line)) break
    }
  }
  if (!length(result)) message("No matching WS readv trace. Native events unavailable.")
  result
}

make_setup <- function(marker, trial, port) {
  force(marker); force(trial); force(port)
  function(app) {
    note <- function(conn, event) {
      cat(sprintf("%.6f server trial=%d port=%d id=%.0f %s\n",
                  as.numeric(Sys.time()), trial, port, as.numeric(conn), event),
          file = stderr())
    }
    app |>
      dr_get("/__ping__", function(req) "pong") |>
      dr_ws("/ws",
        on_connect = function(conn) note(conn, "on_connect"),
        on_message = function(conn, msg, binary) {
          bytes <- if (is.raw(msg)) msg else charToRaw(msg)
          note(conn, sprintf("on_message binary=%s bytes=%d hex=%s", binary,
                             length(bytes), paste(sprintf("%02X", as.integer(bytes)), collapse = "")))
          dr_ws_send(conn, msg, binary)
        },
        on_close = function(conn, code, clean) {
          note(conn, sprintf("on_close entered code=%s clean=%s", code, clean))
          cat("closed\n", file = marker, append = TRUE)
          note(conn, "marker written")
        })
  }
}

probe <- function(i, mode) {
  port <- sample(20000:65000, 1L)
  marker <- tempfile("ws-close-")
  cfg <- tempfile(fileext = ".rds")
  err <- tempfile()
  out <- tempfile()
  prefix <- tempfile("ws-syscalls-")
  on.exit(unlink(c(marker, cfg, err, out, Sys.glob(paste0(prefix, ".*")))), add = TRUE)
  saveRDS(list(setup = make_setup(marker, i, port), port = port), cfg)
  cmd <- file.path(R.home("bin"), "Rscript")
  argv <- c("--vanilla", server, cfg)
  if (native) {
    argv <- c("-ff", "-ttt", "-yy", "-xx", "-k", "--kill-on-exit",
              "-s", "96", "-e", "trace=readv,write,shutdown,close,epoll_ctl",
              "-o", prefix, cmd, argv)
    cmd <- "strace"
  }
  proc <- processx::process$new(cmd, argv, stdout = out, stderr = err)
  events <- character()
  note <- function(event) {
    events <<- c(events, sprintf("%.6f client trial=%d port=%d %s",
                                as.numeric(Sys.time()), i, port, event))
  }
  on.exit({
    if (proc$is_alive()) proc$kill()
    proc$wait(1500L)
    child <- c(readLines(err, warn = FALSE), readLines(out, warn = FALSE))
    timed <- grepl("^[0-9]+[.][0-9]+ server ", child)
    if (native) events <- c(events, native_events(prefix, i, port))
    cat(c(child[!timed], sort(c(events, child[timed]))), sep = "\n")
  }, add = TRUE, after = FALSE)

  ping <- function() tryCatch({
    r <- httr2::request(sprintf("http://127.0.0.1:%d/__ping__", port)) |>
      httr2::req_timeout(1) |> httr2::req_perform()
    httr2::resp_status(r) == 200L
  }, error = function(e) FALSE)
  Sys.sleep(0.5)
  deadline <- Sys.time() + 10
  while (!ping()) {
    if (!proc$is_alive() || Sys.time() > deadline) stop("Server startup failed")
    Sys.sleep(0.1)
  }
  if (mode == "client") {
    h <- ws_open(port, "/ws")
    if (!h$open) stop("WS open failed")
    note("open")
    h$ws$send("hi")
    if (!ws_wait_messages(h, 1L)) stop("Echo timeout")
    note("echo received, calling close()")
    start <- as.numeric(Sys.time())
    h$ws$close()
  } else {
    peer <- processx::run("ruby", c("inst/examples/diag-ws-peer.rb", as.character(port),
                           as.character(i), mode), timeout = 12000, error_on_status = FALSE)
    log <- strsplit(peer$stdout, "\n", fixed = TRUE)[[1L]]
    events <- c(events, log)
    if (peer$status != 0L) stop("Peer failed: ", peer$stderr)
    start <- as.numeric(sub(" .*", "", grep(" disconnect ", log, value = TRUE)))
    reply <- grep(" reply_close=", log, value = TRUE)
    stopifnot(length(start) == 1L, length(reply) == 1L)
    outcome <- sub(".* outcome=", "", reply)
    code <- sub(".* code=([^ ]+).*", "\\1", reply)
  }
  marked <- function() file.exists(marker) && length(readLines(marker, warn = FALSE)) >= 1L
  ok <- ws_pump_until(marked, timeout = max(0, start + 5 - as.numeric(Sys.time())))
  note(sprintf("marker=%s elapsed=%.6fs alive=%s", ok, as.numeric(Sys.time()) - start,
               proc$is_alive()))
  if (!ok) {
    note("post-timeout HTTP ping")
    alive <- ping()
    late <- ws_pump_until(marked, timeout = 1)
    note(sprintf("HTTP=%s late_marker=%s", alive, late))
  }
  if (mode == "client") {
    if (!h$closed) ws_pump_until(function() h$closed, timeout = 1)
    code <- as.character(h$close_code)
    outcome <- if (!h$closed) "no_callback" else if (identical(code, "1006"))
      "abnormal" else "close_callback"
    note(sprintf("closed=%s code=%s error=%s reply_close=unverified",
                 h$closed, code, h$error))
  }
  # Leave a short observation window for duplicate callbacks and TCP teardown.
  Sys.sleep(if (native) 0.2 else 0.05)
  count <- if (file.exists(marker)) length(readLines(marker, warn = FALSE)) else 0L
  hooks <- readLines(err, warn = FALSE)
  extra <- sum(grepl(" on_message ", hooks)) - (if (mode == "frames") 2L else 1L)
  details <- grep("on_close entered", hooks, value = TRUE)
  peer_status <- if (length(details)) sub(".*entered ", "", details[1L]) else "missing"
  status <- if (!ok) "MARKER_TIMEOUT" else if (count != 1L) "CLOSE_COUNT" else "OK"
  sprintf("marker=%s callbacks=%d extra_messages=%d outcome=%s code=%s server(%s)",
          status, count, extra, outcome, code, peer_status)
}

main <- function() {
  jobs <- list()
  on.exit({
    for (job in jobs) if (job$is_alive()) job$kill()
  })
  for (w in seq_len(workers)) {
    jobs[[w]] <- processx::process$new(file.path(R.home("bin"), "Rscript"),
      c("--vanilla", "-e", "x <- seq_len(50000L); repeat invisible(sum(sqrt(x)))"),
      cleanup = TRUE)
  }
  results <- character()
  for (i in seq_len(trials)) {
    for (m in modes) {
      if (length(jobs) && !all(vapply(jobs, function(j) j$is_alive(), logical(1))))
        stop("CPU worker exited unexpectedly")
      result <- tryCatch(probe(i, m), error = function(e) {
        message("Trial error: ", conditionMessage(e))
        "ERROR"
      })
      results <- c(results, paste(m, result))
      cat(sprintf("Trial %d/%d %s %s\n", i, trials, m, result))
      if (result == "ERROR") break
    }
    if (result == "ERROR") break
  }
  cat("\nSummary (OK refers to the marker only)\n")
  totals <- table(results)
  cat(sprintf("%4d %s\n", as.integer(totals), names(totals)), sep = "")
  any(!grepl(" marker=OK ", results, fixed = TRUE))
}

if (main()) quit(status = 1L, save = "no")
