#!/usr/bin/env Rscript
# Linux, from the package root. Use only against this local test server.
# Run the protocol groups for Ping/Pong, fragmentation and closing handshakes.
if (Sys.info()[["sysname"]] != "Linux" || !nzchar(Sys.which("docker")))
  stop("Linux and Docker are required.")
if (!requireNamespace("processx", quietly = TRUE)) stop("Install processx first.")

echo_setup <- function(app) {
  app |>
    dr_get("/__ping__", function(req) "pong") |>
    dr_ws("/ws", on_message = function(conn, msg, binary)
      dr_ws_send(conn, msg, binary))
}

main <- function() {
  port <- sample(20000:65000, 1L)
  dir <- tempfile("drogonR-autobahn-", tmpdir = "/tmp")
  stopifnot(dir.create(dir, mode = "0700"))
  config <- file.path(dir, "config")
  reports <- file.path(dir, "reports")
  stopifnot(dir.create(config), dir.create(reports))
  message("Reports: ", reports)
  url <- sprintf("ws://127.0.0.1:%d/ws", port)
  spec <- list(outdir = "/reports", servers = list(list(agent = "drogonR", url = url)),
               cases = c("2.*", "5.*", "7.*"), "exclude-cases" = list(),
               "exclude-agent-cases" = setNames(list(), character()))
  jsonlite::write_json(spec, file.path(config, "client.json"), auto_unbox = TRUE)
  cfg <- tempfile(fileext = ".rds")
  on.exit(unlink(cfg))
  saveRDS(list(setup = echo_setup, port = port), cfg)
  proc <- processx::process$new(file.path(R.home("bin"), "Rscript"),
    c("--vanilla", "tests/testthat/server-script.R", cfg),
    stdout = file.path(dir, "server.out"), stderr = file.path(dir, "server.err"))
  on.exit(if (proc$is_alive()) proc$kill(), add = TRUE)
  deadline <- Sys.time() + 10
  repeat {
    if (!proc$is_alive() || Sys.time() > deadline)
      stop("Server startup failed. See ", file.path(dir, "server.err"))
    ready <- tryCatch({
      r <- httr2::request(sprintf("http://127.0.0.1:%d/__ping__", port)) |>
        httr2::req_timeout(1) |> httr2::req_perform()
      httr2::resp_status(r) == 200L
    }, error = function(e) FALSE)
    if (ready) break
    Sys.sleep(0.1)
  }
  processx::run("docker", c("run", "--rm", "--network", "host",
    "-v", paste0(config, ":/config:ro"), "-v", paste0(reports, ":/reports"),
    "crossbario/autobahn-testsuite:25.10.1", "wstest", "--mode", "fuzzingclient",
    "--spec", "/config/client.json"), echo = TRUE)
  if (!proc$is_alive()) stop("The test server exited during the run.")
  message("Inspect ", file.path(reports, "index.html"), " for per-case verdicts.")
}
main()
