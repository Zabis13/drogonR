# drogonR worker entry point.
#
# Invocation: Rscript --vanilla worker.R <rds_path> <worker_id>
#
# processx starts a fresh Rscript for each worker. The supervisor passes
# the application and listener settings through a shared RDS file.

args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 2L) {
  writeLines("drogonR worker: expected 2 arguments (rds_path, worker_id)",
             con = stderr())
  quit(status = 2L, save = "no", runLast = FALSE)
}
rds_path  <- args[[1L]]
worker_id <- as.integer(args[[2L]])

cfg <- readRDS(rds_path)

# Distinct PRNG stream per worker. Under fork+mcparallel, parallel did this
# for us via L'Ecuyer-CMRG; with Rscript we have to do it ourselves so two
# workers with the same handler don't produce identical "random" output.
set.seed(Sys.getpid() + worker_id * 1009L)

suppressPackageStartupMessages(library(drogonR))

if (!is.null(cfg$on_worker_start)) {
  ok <- tryCatch({ cfg$on_worker_start(); TRUE },
                 error = function(e) {
                   writeLines(
                     paste0("drogonR worker ", worker_id,
                            " on_worker_start failed: ",
                            conditionMessage(e)),
                     con = stderr())
                   FALSE
                 })
  if (!isTRUE(ok)) {
    quit(status = 1L, save = "no", runLast = FALSE)
  }
}

# Initialization ran above. Restore process-local C callables after the
# RDS round trip, including streaming and WebSocket backends.
cfg$on_worker_start <- NULL
for (key in c("cpp_routes", "cpp_stream_routes", "ws_routes")) {
  routes <- cfg$app[[key]]
  for (i in seq_along(routes)) {
    route <- routes[[i]]
    if (is.null(route$package)) next
    loadNamespace(route$package)
    field <- if (key == "ws_routes") "cpp_ptr" else "ptr"
    routes[[i]][[field]] <- .Call(drogonR:::drogonR_resolve_ccallable,
                                  route$package, route$callable)
  }
  cfg$app[[key]] <- routes
}

# Use the same route registration and limit configuration as workers = 1.
suppressMessages(do.call(dr_serve, cfg))

# No REPL in the worker — drive later's loop ourselves so the dispatcher
# fires when Drogon enqueues a request.
repeat later::run_now(timeoutSecs = 3600)
