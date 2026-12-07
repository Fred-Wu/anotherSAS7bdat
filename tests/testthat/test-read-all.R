test_that("full reads match chunked reads for all codecs and selected column orders", {
  for (compression in c("uncompressed", "rle", "rdc")) {
    path <- example_path(compression)
    for (dates in c(TRUE, FALSE)) {
      cols <- rev(names(collect_chunks(path, chunk_rows = 120L, dates = dates)$data))
      reader <- sas7bdat_open(path, chunk_rows = 120L, columns = cols, dates = dates)
      expected <- sas7bdat_read_chunk(reader)
      sas7bdat_close(reader)
      for (bytes in list(NULL, "1 KiB")) {
        actual <- sas7bdat_read_all(path, chunk_rows = 17L, chunk_bytes = bytes,
                                    columns = cols, dates = dates)
        expect_identical(actual, expected)
        for (name in cols[vapply(expected, is.numeric, logical(1))]) {
          expect_identical(writeBin(as.numeric(actual[[name]]), raw()),
                           writeBin(as.numeric(expected[[name]]), raw()))
        }
      }
    }
  }
})

test_that("full reads preserve sparse values across batches and empty schemas", {
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  empty <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(c(path, empty)))
  expected <- sparse_empty_fixture(path)
  for (cols in list(names(expected), c("tail", "text", "id"), "blank")) {
    actual <- sas7bdat_read_all(path, chunk_rows = 257L, columns = cols)
    expect_identical(plain_values(actual), plain_values(expected[cols]))
    expect_equal(nrow(actual), nrow(expected))
    expect_s3_class(actual, "data.frame")
  }
  suppressWarnings(haven::write_sas(expected[FALSE, ], empty))
  actual <- sas7bdat_read_all(empty, columns = c("id", "blank"))
  expect_s3_class(actual, "data.frame")
  expect_identical(names(actual), c("id", "blank"))
  expect_equal(nrow(actual), 0L)
  expect_identical(as.numeric(actual$id), numeric())
  expect_identical(as.character(actual$blank), character())
})

test_that("full reads propagate parser failure and close the reader", {
  path <- amd_write(amd_source("uncompressed"), page_count = 0L)
  on.exit(unlink(path))
  expect_error(sas7bdat_read_all(path), "Invalid file")
  short <- amd_source("uncompressed")
  last <- length(short$pages)
  short$pages[[last]] <- head(short$pages[[last]], -1L)
  amd_write(short, path)
  expect_error(sas7bdat_read_all(path, chunk_rows = 1L), "Unable to read")
  source <- example_path("rle")
  reader <- sas7bdat_open(source)
  on.exit(sas7bdat_close(reader), add = TRUE)
  sas7bdat_read_chunk(reader, 1L)
  expect_error(anotherSAS7bdat:::native_read_all(reader$ptr, 10L, TRUE),
               "newly opened reader")
  expect_equal(nrow(sas7bdat_read_all(source, chunk_rows = 7L)), 120L)
})
