# End-to-end path parameter tests.
#
# Path-pattern parser accepts three placeholder syntaxes:
#   :name   <name>   {name}
# The R-side translates each into a Drogon regex with positional
# captures and a parallel param_names vector; the C++ dispatcher
# rebuilds a named character vector for `req$params`.

GET <- function(port, path) {
  httr2::request(sprintf("http://127.0.0.1:%d%s", port, path)) |>
    httr2::req_error(is_error = function(resp) FALSE) |>
    httr2::req_perform()
}

test_that("all three placeholder syntaxes capture the same value", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")

  proc <- spawn_server(function(app) {
    app |>
      dr_get("/colon/:id",  function(req) req$params[["id"]]) |>
      dr_get("/angle/<id>", function(req) req$params[["id"]]) |>
      dr_get("/brace/{id}", function(req) req$params[["id"]])
  })
  on.exit(stop_server(proc), add = TRUE)
  port <- attr(proc, "port")

  for (kind in c("colon", "angle", "brace")) {
    r <- GET(port, sprintf("/%s/42", kind))
    expect_equal(httr2::resp_status(r), 200L)
    expect_equal(httr2::resp_body_string(r), "42")
  }
})

test_that("multiple path parameters in one route", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")

  proc <- spawn_server(function(app) {
    app |>
      dr_get("/a/:x/b/:y", function(req) {
        sprintf("%s|%s", req$params[["x"]], req$params[["y"]])
      })
  })
  on.exit(stop_server(proc), add = TRUE)
  port <- attr(proc, "port")

  r <- GET(port, "/a/foo/b/bar")
  expect_equal(httr2::resp_status(r), 200L)
  expect_equal(httr2::resp_body_string(r), "foo|bar")
})

test_that("regex metacharacters in literal segments are escaped", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")

  proc <- spawn_server(function(app) {
    app |>
      dr_get("/v1.0/users/:id", function(req) req$params[["id"]])
  })
  on.exit(stop_server(proc), add = TRUE)
  port <- attr(proc, "port")

  # Exact path matches and literal dot is treated literally.
  r_ok <- GET(port, "/v1.0/users/abc")
  expect_equal(httr2::resp_status(r_ok), 200L)
  expect_equal(httr2::resp_body_string(r_ok), "abc")

  # /v1X0/... must NOT match (would only match if '.' were a regex wildcard).
  r_no <- GET(port, "/v1X0/users/abc")
  expect_equal(httr2::resp_status(r_no), 404L)
})

test_that("non-matching paths return 404", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")

  proc <- spawn_server(function(app) {
    app |> dr_get("/users/:id", function(req) req$params[["id"]])
  })
  on.exit(stop_server(proc), add = TRUE)
  port <- attr(proc, "port")

  # Wrong prefix.
  expect_equal(httr2::resp_status(GET(port, "/nope/x")), 404L)
  # Trailing extra segment must not match a single-segment placeholder.
  expect_equal(httr2::resp_status(GET(port, "/users/x/extra")), 404L)
})

test_that("static route exposes empty named character for req$params", {
  skip_on_os("windows")
  skip_if_not_installed("httr2")

  proc <- spawn_server(function(app) {
    app |>
      dr_get("/static", function(req) {
        # Encode the structure so we can assert on it from outside.
        sprintf("type=%s|len=%d|named=%s",
                typeof(req$params),
                length(req$params),
                as.character(!is.null(names(req$params))))
      })
  })
  on.exit(stop_server(proc), add = TRUE)
  port <- attr(proc, "port")

  r <- GET(port, "/static")
  expect_equal(httr2::resp_status(r), 200L)
  # Empty STRSXP with names attribute set in C++.
  expect_equal(httr2::resp_body_string(r),
               "type=character|len=0|named=TRUE")
})

test_that("duplicate parameter names raise at registration", {
  # R-side parser check; no server needed.
  app <- dr_app()
  expect_error(dr_get(app, "/a/:x/b/:x", function(req) "x"),
               "duplicate path parameter")
})
