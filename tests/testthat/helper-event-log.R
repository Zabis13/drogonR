# Capture the path before serializing the callback for the child Rscript.
# cat(file = ...) can redirect concurrent Rprintf output into the event
# log. Write each record directly to a binary connection instead.
event_log_writer <- function(path) {
  force(path)
  function(record) {
    con <- file(path, open = "ab")
    on.exit(close(con))
    writeBin(charToRaw(paste0(record, "\n")), con)
  }
}
# The child needs only the captured path and base functions. Do not
# serialize the test helper environment or its attached package parent.
environment(event_log_writer) <- baseenv()

# A child may still be appending the last record. Read a fixed byte
# prefix once and keep the original text for failure diagnostics.
read_event_log <- function(path) {
  size <- file.size(path)
  text <- if (is.na(size) || size == 0) "" else rawToChar(readBin(path, "raw", size))
  lines <- strsplit(text, "\n", fixed = TRUE)[[1L]]
  if (!endsWith(text, "\n")) lines <- utils::head(lines, -1L)
  list(lines = sub("\r$", "", lines), text = text)
}
