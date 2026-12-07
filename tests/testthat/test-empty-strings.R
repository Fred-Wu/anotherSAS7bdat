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

# Gaps before, between and after populated cells, including a gap crossing
# the 256-row sampling boundary and an entirely blank last selected column.
sparse_empty_fixture <- function(path) {
  n <- 610L
  input <- data.frame(blank = rep("   ", n), text = rep("", n),
                      id = as.double(seq_len(n)), tail = rep("   ", n),
                      stringsAsFactors = FALSE)
  input$text[c(3L, 255L, 259L, 299L, 301L, 605L)] <-
    c("J189", "  code", ".", "caf\u00e9", "hello", "last")
  input$id[c(17L, 256L)] <- NA_real_
  suppressWarnings(haven::write_sas(input, path))
  input$blank[] <- input$tail[] <- ""
  input
}

test_that("omitted callbacks preserve gaps, source order and the row-end marker", {
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  expected <- sparse_empty_fixture(path)
  for (cols in list(names(expected), c("tail", "text", "blank", "id"),
                    c("text", "blank"), "text", "tail")) {
    actual <- collect_chunks(path, chunk_rows = 300L, columns = cols)
    expect_identical(plain_values(actual$data), plain_values(expected[cols]))
    expect_equal(vapply(actual$chunks, nrow, integer(1)), c(300L, 300L, 10L))
    expect_equal(actual$info$rows_decoded, nrow(expected))
    expect_equal(actual$info$estimation_rows, 256)
  }
  # Logical fixed-size accounting must still include omitted blank cells.
  actual <- collect_chunks(path, chunk_rows = 300L, chunk_bytes = 1024,
                           columns = c("blank", "tail"))
  expect_identical(plain_values(actual$data), plain_values(expected[c("blank", "tail")]))
  rows <- vapply(actual$chunks, nrow, integer(1))
  full <- ceiling(1024 / actual$info$estimated_row_bytes)
  expect_true(length(rows) > 1L)
  expect_true(all(head(rows, -1L) == full))
  expect_lte(tail(rows, 1L), full)
  # Exercise blank-only slices of populated arenas, including a nonzero
  # starting offset, as well as deliveries combining multiple native batches.
  cols <- c("text", "tail")
  reader <- sas7bdat_open(path, chunk_rows = 250L, columns = cols)
  on.exit(sas7bdat_close(reader), add = TRUE)
  start <- 1L
  for (n in c(250L, 4L, 1L, 3L, 349L, 50L)) {
    chunk <- sas7bdat_read_chunk(reader, n)
    end <- min(start + n - 1L, nrow(expected))
    expect_identical(plain_values(chunk), plain_values(expected[start:end, cols]))
    expect_false(anyNA(chunk$text))
    expect_false(anyNA(chunk$tail))
    start <- end + 1L
    if (n == 250L)
      expect_equal(wait_for_decoded(reader, nrow(expected))$rows_decoded, nrow(expected))
  }
  expect_null(sas7bdat_read_chunk(reader))
  expect_equal(sas7bdat_info(reader)$rows_delivered, nrow(expected))
})

test_that("Parquet preserves omitted character cells across batches and selection", {
  skip_if_not_installed("haven", "2.5.5")
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  path <- tempfile(fileext = ".sas7bdat")
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(c(path, output)))
  expected <- sparse_empty_fixture(path)
  cols <- c("tail", "id", "text", "blank")
  result <- sas7bdat_to_parquet(path, output, chunk_rows = 300L, columns = cols,
                               progress = FALSE)
  expect_true(result$completed)
  expect_equal(result$rows, nrow(expected))
  expect_equal(result$chunks, 3L)
  actual <- arrow::read_parquet(output)
  expect_identical(plain_values(actual), plain_values(expected[cols]))
  expect_false(anyNA(actual$blank))
  expect_false(anyNA(actual$tail))
})

test_that("Arrow text offsets are rebased across partial and combined slices", {
  skip_if_not_installed("haven", "2.5.5")
  skip_if_not_installed("arrow", "18.1.0")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  expected <- sparse_empty_fixture(path)
  cols <- c("tail", "id", "text", "blank")
  reader <- sas7bdat_open(path, chunk_rows = 250L, columns = cols, dates = FALSE)
  on.exit(sas7bdat_close(reader), add = TRUE)
  tags <- rep("", length(cols))
  start <- 1L
  for (n in c(250L, 7L, 350L, 50L)) {
    exported <- anotherSAS7bdat:::native_arrow_next(reader$ptr, n, FALSE, tags)
    batch <- arrow::RecordBatch$import_from_c(exported$array, exported$schema)
    actual <- as.data.frame(batch)
    end <- min(start + n - 1L, nrow(expected))
    expect_identical(plain_values(actual), plain_values(expected[start:end, cols]))
    expect_false(anyNA(actual$text))
    expect_false(anyNA(actual$blank))
    expect_false(anyNA(actual$tail))
    start <- end + 1L
    # Complete the prefetched batches before varying the request size. The
    # 350-row delivery spans a partial batch and the next batch, both with
    # non-empty payloads; the final delivery has only trailing empty strings.
    if (n == 250L)
      expect_equal(wait_for_decoded(reader, nrow(expected))$rows_decoded, nrow(expected))
  }
  expect_null(anotherSAS7bdat:::native_arrow_next(reader$ptr, 1L, FALSE, tags))
  expect_equal(sas7bdat_info(reader)$rows_delivered, nrow(expected))
})
