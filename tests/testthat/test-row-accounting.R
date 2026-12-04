test_that("row accounting preserves selected values and exact byte boundaries", {
  skip_if_not_installed("haven", "2.5.5")
  paths <- c(tempfile(fileext = ".sas7bdat"), tempfile(fileext = ".sas7bdat"))
  on.exit(unlink(paths))
  tags <- c(LETTERS, "_")
  missing <- vapply(tags, function(tag) {
    bytes <- writeBin(NA_real_, raw(), size = 8L, endian = "little")
    bytes[5L] <- charToRaw(tag)
    readBin(bytes, "double", n = 1L, size = 8L, endian = "little")
  }, double(1))
  input <- data.frame(
    ignored_first = rep(123, 580),
    value = rep(c(1.5, NA_real_, missing), 20),
    text = rep(c("", "caf\u00e9", "\u4e2d\u6587", strrep("x", 700)), 145),
    later = as.double(seq_len(580)),
    ignored_last = rep(strrep("unused", 100), 580)
  )
  suppressWarnings(haven::write_sas(input, paths[1L]))
  expected <- as.data.frame(haven::read_sas(paths[1L]))
  # Calibrate the platform-dependent fixed character estimate on empty text.
  calibration <- input[1L, , drop = FALSE]
  calibration$text <- ""
  suppressWarnings(haven::write_sas(calibration, paths[2L]))

  for (selected in list(c("later", "text", "value"), "text", c("later", "value"))) {
    fixed <- collect_chunks(paths[2L], columns = selected, dates = FALSE)$info$estimated_row_bytes
    sizes <- rep(fixed, nrow(input))
    if ("text" %in% selected) sizes <- sizes + nchar(enc2utf8(expected$text), type = "bytes")
    for (target in list(NULL, fixed * 4, fixed * 4 + 1)) {
      reader <- sas7bdat_open(paths[1L], chunk_rows = 37L, chunk_bytes = target,
                             columns = selected, dates = FALSE)
      tryCatch({
        start <- 1L
        request <- 0L
        while (start <= nrow(input)) {
          request <- request + 1L
          n <- c(37L, 1L, 3L, 128L, 2L)[(request - 1L) %% 5L + 1L]
          end <- min(nrow(input), start + n - 1L)
          if (!is.null(target)) {
            hit <- which(cumsum(sizes[start:end]) >= target)[1L]
            if (!is.na(hit)) end <- start + hit - 1L
          }
          chunk <- sas7bdat_read_chunk(reader, n)
          reference <- expected[start:end, selected, drop = FALSE]
          expect_identical(names(chunk), selected)
          expect_equal(plain_values(chunk), plain_values(reference))
          for (name in intersect(selected, c("value", "later"))) {
            expect_identical(writeBin(as.vector(chunk[[name]]), raw()),
                             writeBin(as.vector(reference[[name]]), raw()))
          }
          start <- end + 1L
        }
        expect_null(sas7bdat_read_chunk(reader))
        info <- sas7bdat_info(reader)
        expect_equal(info$rows_decoded, nrow(input))
        expect_equal(info$rows_delivered, nrow(input))
        expect_equal(info$estimation_rows, 256)
      }, finally = sas7bdat_close(reader))
    }
  }
})
