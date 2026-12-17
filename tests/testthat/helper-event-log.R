# A child may still be appending the last record. Read a fixed byte
# prefix once and keep the original text for failure diagnostics.
read_event_log <- function(path) {
  size <- file.size(path)
  text <- if (is.na(size) || size == 0) "" else rawToChar(readBin(path, "raw", size))
  lines <- strsplit(text, "\n", fixed = TRUE)[[1L]]
  if (!endsWith(text, "\n")) lines <- utils::head(lines, -1L)
  list(lines = sub("\r$", "", lines), text = text)
}
