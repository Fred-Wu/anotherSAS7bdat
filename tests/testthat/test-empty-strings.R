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
  outputs <- character()
  on.exit(unlink(c(path, outputs)))
  expected <- empty_string_fixture(path)
  for (dictionary in c(TRUE, FALSE)) {
    # Windows may retain an open file after reading; never reuse its path.
    output <- tempfile(fileext = ".parquet")
    outputs <- c(outputs, output)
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

test_that("R character buffers handle density changes, sparse runs and byte targets", {
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  n <- 1500L
  dense <- rep(c("I10", "J189", "caf\u00e9"), length.out = n)
  dense[701:850] <- ""
  later <- rep("", n)
  later[301:1000] <- "later"
  sparse <- rep("", n)
  sparse[c(2L, 257L, 511L, 1301L, 1499L)] <- c("a", ".", "  code", "caf\u00e9", "z")
  expected <- data.frame(dense = dense, sparse = sparse, later = later,
                         id = as.double(seq_len(n)), blank = rep("", n))
  suppressWarnings(haven::write_sas(expected, path))
  for (bytes in list(NULL, "32 KiB")) {
    cols <- c("blank", "sparse", "id", "later", "dense")
    result <- collect_chunks(path, chunk_rows = 600L, chunk_bytes = bytes, columns = cols)
    expect_identical(plain_values(result$data), plain_values(expected[cols]))
    expect_equal(result$info$rows_decoded, n)
    expect_equal(result$info$rows_delivered, n)
    expect_false(anyNA(result$data$sparse))
    expect_false(anyNA(result$data$blank))
  }
})

test_that("Arrow can consume sparse batches prefetched by the R reader", {
  skip_if_not_installed("haven", "2.5.5")
  skip_if_not_installed("arrow", "18.1.0")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  expected <- sparse_empty_fixture(path)
  cols <- c("tail", "text", "blank", "id")
  reader <- sas7bdat_open(path, chunk_rows = 250L, columns = cols, dates = FALSE)
  on.exit(sas7bdat_close(reader), add = TRUE)
  first <- sas7bdat_read_chunk(reader)
  expect_identical(plain_values(first), plain_values(expected[1:250, cols]))
  expect_equal(wait_for_decoded(reader, nrow(expected))$rows_decoded, nrow(expected))
  exported <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 257L, FALSE, rep("", length(cols)))
  batch <- arrow::RecordBatch$import_from_c(exported$array, exported$schema)
  expect_identical(plain_values(as.data.frame(batch)), plain_values(expected[251:507, cols]))
  last <- sas7bdat_read_chunk(reader)
  expect_identical(plain_values(last), plain_values(expected[508:610, cols]))
  expect_null(sas7bdat_read_chunk(reader))
})

test_that("all R read interfaces preserve interleaved Unicode and partial reads", {
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  n <- 820L
  unicode <- c("\u4e2d\u6587", "\u65e5\u672c\u8a9e", "\ud55c\uae00",
               "\U0001f600", "e\u0301", "\u00a0", "  code", ".", "0")
  input <- data.frame(
    id = as.double(seq_len(n)),
    dense = rep(c(unicode, ""), length.out = n),
    sparse = rep("", n),
    blank = rep("", n),
    stringsAsFactors = FALSE
  )
  input$sparse[c(1L, 256L, 257L, 510L, 512L, 700L, 750L, 800L, 820L)] <- unicode
  input$dense[401:520] <- ""
  attr(input$dense, "label") <- "Unicode \u4e2d\u6587"
  suppressWarnings(haven::write_sas(input, path))
  cols <- c("blank", "dense", "id", "sparse")
  expected <- input[cols]
  # Independent expected values, not just one revised reader versus another.
  for (bytes in list(NULL, "16 KiB")) {
    full <- sas7bdat_read_all(path, chunk_rows = 300L, chunk_bytes = bytes, columns = cols)
    expect_identical(plain_values(full), plain_values(expected))
    expect_identical(attr(full$dense, "label"), attr(input$dense, "label"))
    expect_false(anyNA(full$blank))
    expect_identical(utf8ToInt(full$dense[4L]), utf8ToInt(unicode[4L]))
    expect_identical(utf8ToInt(full$dense[5L]), utf8ToInt(unicode[5L]))
    start <- 1L
    summary <- sas7bdat_read(path, chunk_rows = 300L, chunk_bytes = bytes, columns = cols,
      callback = function(chunk) {
        end <- start + nrow(chunk) - 1L
        expect_identical(plain_values(chunk), plain_values(expected[start:end, cols]))
        expect_identical(attr(chunk$dense, "label"), attr(input$dense, "label"))
        start <<- end + 1L
        FALSE # stop after one chunk; do not materialise the entire file
      })
    expect_false(summary$completed)
    expect_equal(summary$chunks, 1)
    expect_equal(summary$rows, start - 1L)
    expect_lt(summary$rows, n)
    reader <- sas7bdat_open(path, chunk_rows = 300L, chunk_bytes = bytes, columns = cols)
    on.exit(sas7bdat_close(reader), add = TRUE)
    start <- 1L
    for (limit in c(1L, 255L, 2L, 300L, 7L)) {
      chunk <- sas7bdat_read_chunk(reader, limit)
      end <- start + nrow(chunk) - 1L
      expect_lte(nrow(chunk), limit)
      expect_identical(plain_values(chunk), plain_values(expected[start:end, cols]))
      expect_identical(attr(chunk$dense, "label"), attr(input$dense, "label"))
      start <- end + 1L
    }
    sas7bdat_close(reader)
    expect_equal(sas7bdat_info(reader)$rows_delivered, start - 1L)
    expect_equal(sas7bdat_info(reader)$file_closes, 1)
  }
})

test_that("legacy multibyte decoding and conversion errors match expected SAS values", {
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  marker <- charToRaw("MULTIBYTE_MARKER")
  input <- data.frame(text = c("", rawToChar(marker), "", rawToChar(marker)),
                      tail = rep("", 4L), stringsAsFactors = FALSE)
  suppressWarnings(haven::write_sas(input, path))
  bytes <- readBin(path, "raw", n = file.size(path))
  positions <- grepRaw(marker, bytes, fixed = TRUE, all = TRUE)
  stopifnot(length(positions) == 2L)
  cases <- list(
    list(encoding = "GB18030", raw = as.raw(c(0xd6, 0xd0, 0xce, 0xc4)), text = "\u4e2d\u6587"),
    list(encoding = "SHIFT-JIS", raw = as.raw(c(0x93, 0xfa, 0x96, 0x7b)), text = "\u65e5\u672c"),
    list(encoding = "CP949", raw = as.raw(c(0xc7, 0xd1, 0xb1, 0xdb)), text = "\ud55c\uae00"),
    # Incomplete lead byte: the original ReadStat converter accepts EINVAL
    # and returns the converted prefix rather than treating it as an error.
    list(encoding = "GB18030", raw = as.raw(c(0x41, 0x81)), text = "A")
  )
  write_payload <- function(value) {
    altered <- bytes
    replacement <- c(value, rep(as.raw(0x20), length(marker) - length(value)))
    for (position in positions)
      altered[position + seq_along(marker) - 1L] <- replacement
    writeBin(altered, path)
  }
  for (case in cases) {
    write_payload(case$raw)
    expected <- c("", case$text, "", case$text)
    expect_identical(as.character(sas7bdat_read_all(path, chunk_rows = 1L,
      encoding = case$encoding)$text), expected)
    expect_identical(as.character(collect_chunks(path, chunk_rows = 2L,
      encoding = case$encoding)$data$text), expected)
    seen <- character()
    sas7bdat_read(path, chunk_rows = 1L, encoding = case$encoding,
      callback = function(chunk) seen <<- c(seen, as.character(chunk$text)))
    expect_identical(seen, expected)
  }
  # Supply four bytes with an invalid third byte. Windows Riconv can report
  # shorter invalid GB18030 inputs as incomplete (EINVAL), which ReadStat
  # intentionally accepts as a truncated prefix.
  write_payload(as.raw(c(0x81, 0x30, 0x41, 0x30)))
  expect_error(sas7bdat_read_all(path, chunk_rows = 1L, encoding = "GB18030"),
               "[Cc]onvert|[Ee]ncoding")
  expect_error(collect_chunks(path, chunk_rows = 1L, encoding = "GB18030"),
               "[Cc]onvert|[Ee]ncoding")
  expect_error(sas7bdat_read(path, chunk_rows = 1L, encoding = "GB18030",
    callback = function(chunk) TRUE), "[Cc]onvert|[Ee]ncoding")
})
