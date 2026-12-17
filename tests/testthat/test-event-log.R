test_that("only newline-terminated events enter the snapshot", {
  path <- tempfile()
  on.exit(unlink(path), add = TRUE)
  expect_identical(read_event_log(path)$lines, character())
  writeBin(raw(), path)
  expect_identical(read_event_log(path)$lines, character())

  for (tail in c("CANCEL ", "CANCEL 1", "CANCEL 12", "CANCEL 12\r")) {
    text <- paste0("TICK 12\n", tail)
    writeBin(charToRaw(text), path)
    snapshot <- read_event_log(path)
    expect_identical(snapshot$lines, "TICK 12")
    expect_identical(snapshot$text, text)
  }
  writeBin(charToRaw("TICK 12\nCANCEL 12\r\n"), path)
  expect_identical(read_event_log(path)$lines, c("TICK 12", "CANCEL 12"))
})

test_that("completed malformed and duplicate records remain visible", {
  path <- tempfile()
  on.exit(unlink(path), add = TRUE)
  writeBin(charToRaw("CANCEL \nCANCEL 2\nCANCEL 2\nclosed 10"), path)
  expect_identical(read_event_log(path)$lines, c("CANCEL ", "CANCEL 2", "CANCEL 2"))
})
