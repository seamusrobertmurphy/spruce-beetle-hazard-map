# Lay out R code without changing it: one statement per line, comments on their own line, styler spacing and indentation
tidy_code <- function(code) {
  pd <- utils::getParseData(parse(text = code, keep.source = TRUE), includeText = TRUE)
  lines <- strsplit(code, "\n", fixed = TRUE)[[1]]
  # statements joined by ; become separate lines, working from the end so earlier positions stay valid
  semi <- pd[pd$token == "';'", ]
  semi <- semi[order(-semi$line1, -semi$col1), ]
  for (i in seq_len(nrow(semi))) {
    l <- semi$line1[i]; c <- semi$col1[i]; s <- lines[l]
    indent <- sub("^(\\s*).*$", "\\1", s)
    lines[l] <- paste0(substr(s, 1, c - 1), "\n", indent, sub("^\\s+", "", substr(s, c + 1, nchar(s))))
  }
  code <- paste(unlist(strsplit(paste(lines, collapse = "\n"), "\n", fixed = TRUE)), collapse = "\n")
  # a comment after code moves to its own line above that code
  pd <- utils::getParseData(parse(text = code, keep.source = TRUE), includeText = TRUE)
  lines <- strsplit(code, "\n", fixed = TRUE)[[1]]
  com <- pd[pd$token == "COMMENT", ]
  com <- com[order(-com$line1), ]
  for (i in seq_len(nrow(com))) {
    l <- com$line1[i]; c <- com$col1[i]; s <- lines[l]
    before <- substr(s, 1, c - 1)
    if (grepl("\\S", before)) {
      indent <- sub("^(\\s*).*$", "\\1", s)
      lines[l] <- paste0(indent, com$text[i], "\n", sub("\\s+$", "", before))
    }
  }
  code <- paste(unlist(strsplit(paste(lines, collapse = "\n"), "\n", fixed = TRUE)), collapse = "\n")
  paste(styler::style_text(code, scope = "line_breaks"), collapse = "\n")
}
same_code <- function(a, b) identical(lapply(parse(text = a, keep.source = FALSE), deparse), lapply(parse(text = b, keep.source = FALSE), deparse))
# comment lines longer than width wrap onto further comment lines at the same indent
wrap_comments <- function(code, width = 100) {
  out <- character()
  for (l in strsplit(code, "\n", fixed = TRUE)[[1]]) {
    if (nchar(l) > width && grepl("^\\s*# ", l)) {
      indent <- sub("^(\\s*).*$", "\\1", l)
      out <- c(out, paste0(indent, "# ", strwrap(sub("^\\s*#\\s*", "", l), width = width - nchar(indent) - 2)))
    } else out <- c(out, l)
  }
  paste(out, collapse = "\n")
}
# tidy every R chunk of a Quarto file in place, keeping a chunk unchanged unless its tidied code parses identically
tidy_qmd <- function(path) {
  s <- readLines(path, warn = FALSE); out <- character(); i <- 1; n_done <- n_kept <- 0
  while (i <= length(s)) {
    if (grepl("^```\\{r", s[i])) {
      j <- i + 1; while (j <= length(s) && !grepl("^```\\s*$", s[j])) j <- j + 1
      body <- if (j > i + 1) s[(i + 1):(j - 1)] else character()
      opt <- body[cumsum(!grepl("^#\\|", body)) == 0]; code <- paste(body[(length(opt) + 1):length(body)], collapse = "\n")
      new <- tryCatch(wrap_comments(tidy_code(code)), error = function(e) NA)
      ok <- !is.na(new) && same_code(code, new)
      if (ok) n_done <- n_done + 1 else n_kept <- n_kept + 1
      out <- c(out, s[i], opt, if (ok) strsplit(new, "\n", fixed = TRUE)[[1]] else body[(length(opt) + 1):length(body)], s[j]); i <- j + 1
    } else { out <- c(out, s[i]); i <- i + 1 }
  }
  writeLines(out, path); c(tidied = n_done, unchanged = n_kept)
}
