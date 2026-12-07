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

test_that("short trailing pages follow ReadStat's metadata scan", {
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))

  # The forward scan reaches the appended page in the RLE fixture. In the
  # uncompressed fixture it stops at an earlier DATA page and scans backwards.
  for (compression in c("rle", "uncompressed")) {
    source <- amd_source(compression)
    expected <- collect_chunks(example_path(compression))$data
    last <- length(source$pages) + 1L
    page <- amd_empty_data_page(source$page_size)
    # The page type ends at byte 18 in these 32-bit files.
    for (bytes in c(0L, 17L)) {
      source$pages[[last]] <- page[seq_len(bytes)]
      amd_write(source, path)
      expect_error(sas7bdat_open(path), "Unable to read")
      expect_error(sas7bdat_read(path, callback = invisible), "Unable to read")
    }
    for (bytes in c(18L, source$page_size - 1L, source$page_size, source$page_size + 1L)) {
      source$pages[[last]] <- c(page, as.raw(0))[seq_len(bytes)]
      amd_write(source, path)
      expect_identical(collect_chunks(path)$data, expected)
    }

    # ReadStat reads the entire body of a metadata page, even after the rows.
    source$pages[[last]] <- raw(source$page_size - 1L)
    amd_write(source, path)
    expect_error(sas7bdat_open(path), "Unable to read")
  }
})

test_that("a short DATA page needed for observations fails during reading", {
  source <- amd_source("uncompressed")
  last <- length(source$pages)
  source$pages[[last]] <- head(source$pages[[last]], -1L)
  path <- amd_write(source)
  on.exit(unlink(path))

  reader <- sas7bdat_open(path, chunk_rows = 1L)
  on.exit(sas7bdat_close(reader), add = TRUE, after = FALSE)
  expect_identical(as.numeric(sas7bdat_read_chunk(reader)$id), 1)
  expect_error(while (!is.null(sas7bdat_read_chunk(reader))) {}, "Unable to read")
})

test_that("a partial COMP page preserves on-demand AMD opening I/O", {
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  open_info <- function(path) {
    reader <- sas7bdat_open(path)
    on.exit(sas7bdat_close(reader))
    sas7bdat_info(reader)
  }
  expected <- collect_chunks(example_path("rdc"))
  for (source in list(amd_source("rdc"), amd_fixture("rdc", "ordered"))) {
    last <- length(source$pages) + 1L
    page <- amd_set_uint(raw(source$page_size), 16L, 0x9000)
    source$pages[[last]] <- page
    amd_write(source, path)
    full <- open_info(path)
    source$pages[[last]] <- head(page, -1L)
    amd_write(source, path)
    short <- open_info(path)
    expect_lte(short$bytes_read, full$bytes_read + 2)
    expect_lte(short$seeks, full$seeks + 1)
    expect_equal(short$rows_decoded, 0)

    result <- collect_chunks(path)
    expect_identical(result$data, expected$data)
    expect_identical(result$info$columns, expected$info$columns)
  }
})

test_that("Parquet conversion follows ReadStat's handling of short trailing pages", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet())
  source <- amd_source("rle")
  path <- amd_write(source, page_count = length(source$pages) + 1L)
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(c(path, output)))

  expect_error(sas7bdat_to_parquet(path, output, progress = FALSE), "Unable to read")
  expect_false(file.exists(output))

  source$pages[[length(source$pages) + 1L]] <- head(amd_empty_data_page(source$page_size), -1L)
  amd_write(source, path)
  reference <- tempfile(fileext = ".parquet")
  on.exit(unlink(reference), add = TRUE)
  sas7bdat_to_parquet(example_path("rle"), reference, progress = FALSE)
  result <- sas7bdat_to_parquet(path, output, progress = FALSE)
  expect_true(result$completed)
  expect_equal(result$rows, 120)
  expect_identical(arrow::read_parquet(output), arrow::read_parquet(reference))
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
    # rbind() on hms columns can drop labels and SAS formats. Use the
    # original single native chunk as the metadata-preserving full-read oracle.
    original_reader <- sas7bdat_open(example_path(compression), chunk_rows = 120L)
    original_full <- sas7bdat_read_chunk(original_reader)
    sas7bdat_close(original_reader)
    expected_full <- original_full[-1L, , drop = FALSE]
    for (name in names(expected_full))
      attributes(expected_full[[name]]) <- attributes(original_full[[name]])
    rownames(expected_full) <- NULL
    expect_identical(sas7bdat_read_all(path, chunk_rows = 17L), expected_full)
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

test_that("duplicate decoded names cannot suppress the mapped row-end callback", {
  # Reuse the name reference of the earlier text column for the final notes
  # column. Only metadata changes, not the original observation bytes.
  for (compression in c("uncompressed", "rle", "rdc")) {
    source <- amd_source(compression)
    page <- source$pages[[1L]]
    headers <- Filter(function(sh) sh$signature == 0xffffffff, amd_subheaders(page))
    refs <- unlist(lapply(headers, function(sh)
      sh$offset + 12L + 8L * (seq_len((sh$length - 20L) / 8L) - 1L)))
    stopifnot(length(refs) == 8L)
    page[refs[8L] + seq_len(6L)] <- page[refs[3L] + seq_len(6L)]
    source$pages[[1L]] <- page
    path <- amd_write(source)
    on.exit(unlink(path), add = TRUE)
    expected <- collect_chunks(example_path(compression), columns = "text",
                               chunk_rows = 120L)$chunks[[1L]]
    expect_true(any(expected$text == ""))
    actual <- sas7bdat_read_all(path, columns = "text", chunk_rows = 17L)
    expect_identical(actual, expected)
    reader <- sas7bdat_open(path, columns = "text", chunk_rows = 17L)
    on.exit(sas7bdat_close(reader), add = TRUE)
    first <- sas7bdat_read_chunk(reader, 7L)
    expected_first <- expected$text[1:7]
    attributes(expected_first) <- attributes(expected$text)
    expect_identical(first$text, expected_first)
    sas7bdat_close(reader)
    seen <- character()
    result <- sas7bdat_read(path, columns = "text", chunk_rows = 17L,
      callback = function(chunk) {
        seen <<- c(seen, as.character(chunk$text))
      })
    expect_true(result$completed)
    expect_equal(result$rows, 120)
    expect_identical(seen, as.character(expected$text))
  }
})
