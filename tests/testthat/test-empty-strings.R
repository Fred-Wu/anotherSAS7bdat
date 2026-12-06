# Make a small uncompressed SAS fixture with ISO-8859-1 payload bytes.
# Use an ASCII marker first so the test does not depend on haven's writer
# choosing a particular non-UTF-8 encoding.
empty_string_fixture <- function(path) {
  input <- data.frame(
    id = as.double(1:7),
    text = c("", "LATIN_MARKER_X", "    ", "  code", "ASCII", "", "LATIN_MARKER_X"),
    blank = rep("   ", 7L),
    stringsAsFactors = FALSE
  )
  suppressWarnings(haven::write_sas(input, path))
  bytes <- readBin(path, "raw", n = file.info(path)$size)
  marker <- charToRaw("LATIN_MARKER_X")
  positions <- grepRaw(marker, bytes, fixed = TRUE, all = TRUE)
  stopifnot(length(positions) == 2L)
  bytes[positions + length(marker) - 1L] <- as.raw(0xe9)
  writeBin(bytes, path)
  input$text[c(2L, 7L)] <- "LATIN_MARKER_\u00e9"
  input$text[3L] <- ""
  input$blank[] <- ""
  input
}

test_that("SAS reads preserve empty and populated strings with active conversion", {
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  expected <- empty_string_fixture(path)
  result <- collect_chunks(path, chunk_rows = 2L, encoding = "ISO-8859-1")
  expect_identical(plain_values(result$data), plain_values(expected))
  expect_identical(result$info$encoding, "ISO-8859-1")
  expect_equal(result$info$rows_decoded, nrow(expected))
})

test_that("Parquet preserves converted text and empty strings, not nulls", {
  skip_if_not_installed("haven", "2.5.5")
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  path <- tempfile(fileext = ".sas7bdat")
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(c(path, output)))
  expected <- empty_string_fixture(path)
  for (dictionary in c(TRUE, FALSE)) {
    result <- sas7bdat_to_parquet(path, output, chunk_rows = 2L,
                                 encoding = "ISO-8859-1", progress = FALSE,
                                 use_dictionary = dictionary)
    expect_true(result$completed)
    expect_equal(result$rows, nrow(expected))
    expect_equal(result$chunks, 4)
    actual <- arrow::read_parquet(output)
    expect_identical(plain_values(actual), plain_values(expected))
    expect_false(anyNA(actual$text))
    expect_false(anyNA(actual$blank))
    unlink(output)
  }
})
