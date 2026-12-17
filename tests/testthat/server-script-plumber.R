# Helper Rscript launched by test-plumber-shim-server.R via processx.
#
# Like server-script.R but loads a plumber.R file and runs it through
# drogonR::pr_run() so the integration test exercises the real
# pr_run() entry point in a fresh R session (avoids inherited later
# state / drogon globals from the supervisor).
#
# Invocation: Rscript --vanilla server-script-plumber.R <plumber_R_path> <port>

source(Sys.getenv("DROGONR_TEST_HELPER"))
mark <- child_startup()
args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 2L) {
  writeLines("server-script-plumber: expected 2 args (plumber.R, port)",
             con = stderr())
  quit(status = 2L, save = "no", runLast = FALSE)
}
plumber_path <- args[[1L]]
port         <- as.integer(args[[2L]])

suppressPackageStartupMessages({
  library(drogonR)
  mark("drogonR loaded")
  library(plumber)
  mark("plumber loaded")
})

pr <- plumber::pr(plumber_path)
mark("Plumber router loaded")
# pr_run() creates its own app. Add the mount after route conversion.
local({
  serve <- drogonR::dr_serve
  testthat::local_mocked_bindings(
    dr_serve = function(app, ...) {
      install_test_ready(app, mark)
      mark("Plumber routes configured")
      serve(app, ...)
      mark("dr_serve returned")
    },
    .package = "drogonR"
  )
  drogonR::pr_run(pr, host = "localhost", port = port)
})
