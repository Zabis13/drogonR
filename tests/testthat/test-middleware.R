# Middleware chain unit tests. No server, no sockets — just exercise
# the dr_use() / .dr_run_chain() / .dr_wrap_handler() composition
# directly, so these stay light and CRAN-safe.

mk_req <- function() drogonR:::.dr_make_request(list(
  method = "GET", path = "/", body = "", headers = character(),
  query = character()))

run <- function(app, handler) {
  drogonR:::.dr_wrap_handler(handler, app)(list(
    method = "GET", path = "/", body = "", headers = character(),
    query = character()))
}

test_that("middleware and error hooks preserve path captures and timestamps", {
  input <- structure(list(method = "GET", path = "/users/42", body = "",
                          params = c(id = "42")), accepted_at = 1,
                     request_start = 2, enqueued_at = 3)
  snapshot <- function(req) {
    paste(req$params[["id"]], attr(req, "accepted_at"),
          attr(req, "request_start"), attr(req, "enqueued_at"))
  }
  app <- dr_app() |> dr_use(function(req, nxt) nxt())
  expect_identical(drogonR:::.dr_wrap_handler(snapshot, app)(input)$body,
                   "42 1 2 3")
  app <- dr_app() |> dr_on_error(function(req, err) snapshot(req))
  fail <- function(req) stop("failed")
  expect_identical(drogonR:::.dr_wrap_handler(fail, app)(input)$body,
                   "42 1 2 3")
})

test_that("streams survive middleware and error wrapping", {
  app <- dr_app() |>
    dr_use(function(req, nxt) nxt()) |>
    dr_use(function(req, nxt) nxt())
  stream <- dr_stream(function(state, cancelled) list(chunk = "ok", done = TRUE))
  expect_identical(run(app, function(req) stream), stream)
  sse <- dr_stream_sse(function(state, cancelled) list(data = "ok", done = TRUE))
  app <- dr_app() |> dr_on_error(function(req, err) sse)
  expect_identical(run(app, function(req) stop("failed")), sse)
})

test_that("dr_use validates inputs", {
  app <- dr_app()
  expect_error(dr_use(app, "not a function"), "must be a function")
  expect_error(dr_use("not an app", function(req, nxt) nxt()),
               "drogon_app object")
})

test_that("dr_use does not warn or message", {
  app <- dr_app()
  # The old stub printed a "not yet implemented" message; the live
  # version must be silent.
  expect_silent(dr_use(app, function(req, nxt) nxt()))
})

test_that("middleware chain reaches handler when each calls nxt()", {
  app <- dr_app() |>
    dr_use(function(req, nxt) nxt()) |>
    dr_use(function(req, nxt) nxt())
  res <- run(app, function(req) "ok")
  expect_equal(res$status, 200L)
  expect_equal(res$body, "ok")
})

test_that("middleware short-circuit prevents handler from running", {
  hit <- FALSE
  app <- dr_app() |>
    dr_use(function(req, nxt) dr_response("blocked", status = 401L))
  res <- run(app, function(req) { hit <<- TRUE; "should not be returned" })
  expect_false(hit)
  expect_equal(res$status, 401L)
  expect_equal(res$body, "blocked")
})

test_that("middleware runs in registration order", {
  trace <- character()
  app <- dr_app() |>
    dr_use(function(req, nxt) { trace <<- c(trace, "a"); nxt() }) |>
    dr_use(function(req, nxt) { trace <<- c(trace, "b"); nxt() }) |>
    dr_use(function(req, nxt) { trace <<- c(trace, "c"); nxt() })
  run(app, function(req) { trace <<- c(trace, "h"); "ok" })
  expect_equal(trace, c("a", "b", "c", "h"))
})

test_that("middleware can modify the downstream response", {
  app <- dr_app() |>
    dr_use(function(req, nxt) {
      res <- nxt()
      res$headers[["X-Tag"]] <- "wrapped"
      res
    })
  res <- run(app, function(req) dr_response("ok"))
  expect_equal(res$headers[["X-Tag"]], "wrapped")
  expect_equal(res$body, "ok")
})

test_that("error in middleware becomes a 500", {
  app <- dr_app() |>
    dr_use(function(req, nxt) stop("mw blew up"))
  res <- run(app, function(req) "unreached")
  expect_equal(res$status, 500L)
  expect_match(res$body, "mw blew up")
})

test_that("error in handler bubbles up; outer mw can catch via tryCatch", {
  caught <- NULL
  app <- dr_app() |>
    dr_use(function(req, nxt) {
      tryCatch(nxt(),
               error = function(e) {
                 caught <<- conditionMessage(e)
                 dr_response("recovered", status = 503L)
               })
    })
  res <- run(app, function(req) stop("handler boom"))
  expect_equal(caught, "handler boom")
  expect_equal(res$status, 503L)
  expect_equal(res$body, "recovered")
})

test_that("no middleware: handler runs directly", {
  app <- dr_app()
  res <- run(app, function(req) "bare")
  expect_equal(res$body, "bare")
})
