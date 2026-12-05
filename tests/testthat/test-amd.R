test_that("the reader rejects a zero page count even when observation pages remain", {
  source <- amd_source("uncompressed")
  populated <- amd_write(source, page_count = 0L)
  source$pages <- list()
  header_only <- amd_write(source)
  on.exit(unlink(c(populated, header_only)))

  for (path in c(populated, header_only)) {
    expect_error(sas7bdat_open(path), "Invalid file")
    expect_error(sas7bdat_read(path, callback = invisible), "Invalid file")
  }
})

test_that("Parquet conversion rejects a zero page count before publishing output", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet())
  path <- amd_write(amd_source("uncompressed"), page_count = 0L)
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(c(path, output)))

  expect_error(sas7bdat_to_parquet(path, output, progress = FALSE), "Invalid file")
  expect_false(file.exists(output))
})

test_that("the reader requires every declared page even when all observations are present", {
  source <- amd_source("rle")
  trailing_page <- amd_empty_data_page(source$page_size)
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))

  # All 120 observations precede this final, empty DATA page.
  last <- length(source$pages) + 1L
  for (bytes in c(0L, source$page_size - 1L)) {
    source$pages[[last]] <- trailing_page[seq_len(bytes)]
    amd_write(source, path)
    expect_error(sas7bdat_open(path), "Unable to read")
    expect_error(sas7bdat_read(path, callback = invisible), "Unable to read")
  }

  # Bytes after the declared pages are allowed.
  for (extra in 0:1) {
    source$pages[[last]] <- c(trailing_page, raw(extra))
    amd_write(source, path)
    expect_equal(sas7bdat_read(path, callback = invisible)$rows, 120)
  }
})

test_that("Parquet conversion rejects a missing trailing page before publishing output", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet())
  source <- amd_source("rle")
  path <- amd_write(source, page_count = length(source$pages) + 1L)
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(c(path, output)))

  expect_error(sas7bdat_to_parquet(path, output, progress = FALSE), "Unable to read")
  expect_false(file.exists(output))
})

test_that("opening stops at observation pages when initial text is complete", {
  for (compression in c("uncompressed", "rle", "rdc")) {
    source <- amd_source(compression)
    path <- amd_write(source)
    reader <- sas7bdat_open(path)
    info <- sas7bdat_info(reader)
    sas7bdat_close(reader)
    unlink(path)
    expect_equal(info$rows_decoded, 0)
    # Header, first metadata/data page and the first pass-2 page only.
    # Independent of the remaining pages, including compressed observations.
    expect_lt(info$bytes_read, length(source$header) + 3 * source$page_size)
    expect_lt(info$seeks, 10)
  }
})

test_that("AMD fallback preserves R values, metadata, missing tags and dates", {
  for (compression in c("uncompressed", "rle", "rdc")) {
    for (layout in c("all", "ordered", "forward")) {
      path <- amd_write(amd_fixture(compression, layout))
      for (dates in c(FALSE, TRUE)) {
        expected <- collect_chunks(example_path(compression), dates = dates)
        result <- collect_chunks(path, chunk_rows = 7L, dates = dates)
        expect_identical(result$data, expected$data, info = paste(compression, layout, dates))
        for (name in names(expected$data)) {
          if (is.numeric(expected$data[[name]])) {
            expect_identical(writeBin(as.numeric(result$data[[name]]), raw()),
                             writeBin(as.numeric(expected$data[[name]]), raw()))
          }
        }
        expect_identical(result$info$columns, expected$info$columns)
        expect_identical(result$info$label, expected$info$label)
        expect_identical(result$info$compression, expected$info$compression)
        selected <- rev(names(expected$data))[1:4]
        subset <- collect_chunks(path, chunk_rows = 13L, chunk_bytes = 500L,
                                 columns = selected, dates = dates)
        expect_identical(subset$data, expected$data[selected])
      }
      unlink(path)
    }
  }
})

test_that("text after an observation subheader is collected before stopping", {
  for (compression in c("rle", "rdc")) {
    source <- amd_source(compression)
    page <- source$pages[[1L]]
    headers <- amd_subheaders(page)
    text <- which(vapply(headers, function(sh) sh$signature == 0xfffffffd, logical(1)))
    pointers <- lapply(headers, function(sh) page[sh$pointer + seq_len(12L)])
    pointers <- c(pointers[-text], pointers[text])
    page[24L + seq_len(12L * length(pointers))] <- do.call(c, pointers)
    source$pages[[1L]] <- page
    path <- amd_write(source)
    expect_identical(collect_chunks(path)$data, collect_chunks(example_path(compression))$data)
    unlink(path)
  }
})

test_that("fallback inside moved-row schema setup restores both active pages", {
  for (compression in c("rle", "rdc")) {
    path <- amd_write(amd_move_first_row(amd_fixture(compression, "ordered")))
    for (dates in c(FALSE, TRUE)) {
      expect_identical(collect_chunks(path, dates = dates)$data,
                       collect_chunks(example_path(compression), dates = dates)$data)
    }
    unlink(path)
  }
})

test_that("fallback preserves deleted-row accounting", {
  for (compression in c("rle", "rdc")) {
    source <- amd_fixture(compression, "ordered")
    page <- source$pages[[1L]]
    headers <- amd_subheaders(page)
    row <- Filter(function(sh) page[sh$pointer + 9L] == as.raw(4), headers)[[1L]]
    row_size <- Filter(function(sh) sh$signature == 0xf7f7f7f7, headers)[[1L]]
    page[row$pointer + 9L] <- as.raw(5) # DELETED_ROW
    page <- amd_set_uint(page, row_size$offset + 28L, 1L, 4L)
    source$pages[[1L]] <- page
    path <- amd_write(source)
    original <- collect_chunks(example_path(compression))$data
    expected <- original[-1L, ]
    for (name in names(expected)) attributes(expected[[name]]) <- attributes(original[[name]])
    rownames(expected) <- NULL
    expect_identical(collect_chunks(path)$data, expected)
    unlink(path)
  }
})

test_that("AMD fallback preserves Parquet values, types, metadata and missing tags", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet())
  for (compression in c("uncompressed", "rle", "rdc")) {
    for (layout in c("all", "ordered")) {
      path <- amd_write(amd_fixture(compression, layout))
      for (dates in c(FALSE, TRUE)) {
        outputs <- replicate(2L, tempfile(fileext = ".parquet"))
        inputs <- c(example_path(compression), path)
        for (i in seq_along(inputs)) {
          result <- sas7bdat_to_parquet(inputs[i], outputs[i], chunk_rows = 17L,
            chunk_bytes = 1000L, dates = dates, missing_tags = TRUE, progress = FALSE)
          expect_true(result$completed)
          expect_equal(result$rows, 120)
        }
        tables <- lapply(outputs, arrow::read_parquet, as_data_frame = FALSE)
        expect_true(tables[[1L]]$Equals(tables[[2L]]))
        expect_identical(tables[[1L]]$schema$ToString(), tables[[2L]]$schema$ToString())
        expect_identical(tables[[1L]]$schema$metadata, tables[[2L]]$schema$metadata)
        unlink(outputs)
      }
      unlink(path)
    }
  }
})

test_that("missing and out-of-bounds text references still fail, including empty ones", {
  for (field in c("name", "format", "informat", "label")) {
    for (fault in c("index", "empty_index", "bounds")) {
      source <- amd_fixture("rdc", "ordered")
      page <- source$pages[[1L]]
      subheaders <- amd_subheaders(page)
      if (field == "name") {
        sh <- Filter(function(x) x$signature == 0xffffffff, subheaders)[[1L]]
        ref <- sh$offset + 12L
      } else {
        sh <- Filter(function(x) x$signature == 0xfffffbfe, subheaders)[[1L]]
        ref <- sh$offset + c(format = 34L, informat = 28L, label = 40L)[[field]]
      }
      if (fault == "bounds") {
        page <- amd_set_uint(page, ref + 2L, 65535L)
        page <- amd_set_uint(page, ref + 4L, 1L)
      } else {
        page <- amd_set_uint(page, ref, 65535L)
        if (fault == "empty_index") page <- amd_set_uint(page, ref + 4L, 0L)
      }
      source$pages[[1L]] <- page
      path <- amd_write(source)
      expect_error(sas7bdat_open(path), "Invalid file", info = paste(field, fault))
      unlink(path)
    }
  }
})

test_that("corrupt skipped pages fail when consumed, without discarding valid earlier rows", {
  source <- amd_source("rle")
  # Page 2 contains compressed observations. A bad pointer is not needed at
  # open, but must fail when read. Partial reads no longer validate the tail.
  source$pages[[3L]] <- amd_set_uint(source$pages[[3L]], 24L,
                                   source$page_size + 1L, 4L)
  path <- amd_write(source)
  on.exit(unlink(path))
  reader <- sas7bdat_open(path, chunk_rows = 1L)
  expect_identical(as.numeric(sas7bdat_read_chunk(reader)$id), 1)
  sas7bdat_close(reader)
  expect_error(collect_chunks(path), "Invalid file")
})

test_that("a corrupt AMD block fails during required fallback", {
  source <- amd_fixture("rdc", "ordered")
  index <- length(source$pages) - 1L
  page <- source$pages[[index]]
  text_offset <- amd_uint(page, 24L, 4L)
  page <- amd_set_uint(page, text_offset + 4L, 0L) # Invalid text remainder
  source$pages[[index]] <- page
  path <- amd_write(source)
  on.exit(unlink(path))
  expect_error(sas7bdat_open(path), "Invalid file")
  # Error cleanup must not poison subsequent readers.
  expect_equal(nrow(collect_chunks(example_path("rdc"))$data), 120L)
})
