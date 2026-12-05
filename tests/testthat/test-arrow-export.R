test_that("complete numeric Arrow exports transfer buffers and match copied values", {
  skip_if_not_installed("arrow", "18.1.0")
  for (compression in c("uncompressed", "rle", "rdc")) {
    for (dates in c(TRUE, FALSE)) {
      local({
        a <- sas7bdat_open(example_path(compression), chunk_rows = 17L, dates = dates)
        b <- sas7bdat_open(example_path(compression), chunk_rows = 17L, dates = dates)
        on.exit({sas7bdat_close(a); sas7bdat_close(b)})
        info <- sas7bdat_info(a)
        converted <- dates & vapply(info$columns$format, anotherSAS7bdat:::sas_date_kind,
                                    character(1)) %in%
          c("date", "datetime")
        transferable <- sum(info$columns$type == "double" & !converted)
        tags <- ifelse(info$columns$type == "double",
                       paste0(info$columns$name, "__test_tag"), "")
        retained <- list()
        repeat {
          x <- anotherSAS7bdat:::native_arrow_next(a$ptr, 17L, dates, tags)
          y <- anotherSAS7bdat:::native_arrow_next(b$ptr, 17L, dates, tags, copy_only = TRUE)
          expect_identical(is.null(x), is.null(y))
          if (is.null(x)) break
          xa <- arrow::RecordBatch$import_from_c(x$array, x$schema)
          ya <- arrow::RecordBatch$import_from_c(y$array, y$schema)
          expect_equal(x$numeric_transfer[["columns"]], transferable)
          expect_equal(x$numeric_transfer[["bytes"]],
                       8 * xa$num_rows * x$numeric_transfer[["columns"]])
          expect_true(x$numeric_transfer[["capacity_bytes"]] >= x$numeric_transfer[["bytes"]])
          expect_equal(unname(y$numeric_transfer), c(0, 0, 0))
          expect_identical(as.data.frame(xa), as.data.frame(ya))
          retained[[length(retained) + 1L]] <- list(batch = xa, expected = as.data.frame(ya))
        }
        sas7bdat_close(a)
        sas7bdat_close(b)
        gc()
        for (item in retained) expect_identical(as.data.frame(item$batch), item$expected)
      })
    }
  }
})

test_that("partial prefetched batches use the copying fallback", {
  skip_if_not_installed("arrow", "18.1.0")
  reader <- sas7bdat_open(example_path("uncompressed"), chunk_rows = 17L,
                          columns = "id", dates = FALSE)
  on.exit(sas7bdat_close(reader))
  first <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 17L, FALSE, "")
  expect_equal(first$numeric_transfer[["columns"]], 1)
  expect_gte(wait_for_decoded(reader, 34)$rows_decoded, 34)
  partial <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 3L, FALSE, "")
  expect_equal(partial$numeric_transfer[["columns"]], 0)
  batch <- arrow::RecordBatch$import_from_c(partial$array, partial$schema)
  expected <- collect_chunks(example_path("uncompressed"), columns = "id", dates = FALSE)$data
  expect_identical(as.numeric(as.data.frame(batch)$id), as.numeric(expected$id[18:20]))
  # The first export was deliberately never imported.
  rm(first)
  gc()
})

test_that("failed temporal preparation leaves pending numeric data intact", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  input <- data.frame(id = c(1, 2), day = c(3653, 3653.125))
  attr(input$day, "format.sas") <- "DATE9."
  suppressWarnings(haven::write_sas(input, path))
  reader <- sas7bdat_open(path, chunk_rows = 2L)
  on.exit(sas7bdat_close(reader), add = TRUE)
  tags <- c("", "")
  expect_error(anotherSAS7bdat:::native_arrow_next(reader$ptr, 2L, TRUE, tags),
               "dates = FALSE")
  expect_equal(sas7bdat_info(reader)$rows_delivered, 0)
  x <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 2L, FALSE, tags)
  expect_equal(x$numeric_transfer[["columns"]], 2)
  batch <- arrow::RecordBatch$import_from_c(x$array, x$schema)
  expect_identical(plain_values(as.data.frame(batch)), plain_values(input))
})

test_that("combined exports survive delayed import and reader finalization", {
  skip_if_not_installed("arrow", "18.1.0")
  for (compression in c("uncompressed", "rle", "rdc")) {
    local({
      a <- sas7bdat_open(example_path(compression), chunk_rows = 17L, dates = FALSE)
      b <- sas7bdat_open(example_path(compression), chunk_rows = 17L, dates = FALSE)
      on.exit({
        if (exists("a", inherits = FALSE)) sas7bdat_close(a)
        if (exists("b", inherits = FALSE)) sas7bdat_close(b)
      })
      info <- sas7bdat_info(a)
      tags <- ifelse(info$columns$type == "double",
                     paste0(info$columns$name, "__test_tag"), "")
      exports <- expected <- list()
      for (n in c(17L, 40L, 3L, 11L, 100L)) {
        x <- anotherSAS7bdat:::native_arrow_next(a$ptr, n, FALSE, tags)
        y <- anotherSAS7bdat:::native_arrow_next(b$ptr, n, FALSE, tags, copy_only = TRUE)
        exports[[length(exports) + 1L]] <- x
        expected[[length(expected) + 1L]] <- as.data.frame(
          arrow::RecordBatch$import_from_c(y$array, y$schema))
        if (n == 17L) {
          expect_gt(x$numeric_transfer[["columns"]], 0)
          expect_gte(wait_for_decoded(a, 51)$rows_decoded, 51)
          expect_gte(wait_for_decoded(b, 51)$rows_decoded, 51)
        }
        # The 40-row request spans the prefetched 17-row batches.
        if (n == 40L) expect_equal(x$numeric_transfer[["columns"]], 0)
      }
      expect_null(anotherSAS7bdat:::native_arrow_next(a$ptr, 100L, FALSE, tags))
      expect_equal(sas7bdat_info(a)$rows_delivered, 120)
      sas7bdat_close(a)
      sas7bdat_close(b)
      rm(a, b)
      gc()
      for (i in seq_along(exports)) {
        batch <- arrow::RecordBatch$import_from_c(exports[[i]]$array, exports[[i]]$schema)
        expect_identical(as.data.frame(batch), expected[[i]])
      }
    })
  }
})

test_that("byte-limited complete batches still transfer numeric buffers", {
  skip_if_not_installed("arrow", "18.1.0")
  reader <- sas7bdat_open(example_path("rle"), chunk_rows = 100L,
                          chunk_bytes = 80, columns = "id", dates = FALSE)
  on.exit(sas7bdat_close(reader))
  values <- numeric()
  repeat {
    x <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 100L, FALSE, "")
    if (is.null(x)) break
    expect_equal(x$numeric_transfer[["columns"]], 1)
    batch <- arrow::RecordBatch$import_from_c(x$array, x$schema)
    expect_lt(batch$num_rows, 100)
    values <- c(values, as.numeric(as.data.frame(batch)$id))
  }
  expected <- collect_chunks(example_path("rle"), columns = "id", dates = FALSE)$data
  expect_identical(values, as.numeric(expected$id))
})

test_that("transferred numeric capacity counts exactly once in each GC interval", {
  reader <- sas7bdat_open(example_path("rle"), chunk_rows = 17L,
                          columns = "id", dates = FALSE)
  on.exit(sas7bdat_close(reader))
  bytes <- anotherSAS7bdat:::native_arrow_allocated_bytes
  retained <- list()
  total <- 0
  repeat {
    x <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 17L, FALSE, "")
    if (is.null(x)) break
    expect_equal(x$numeric_transfer[["columns"]], 1)
    rows <- x$numeric_transfer[["bytes"]] / 8
    # The only other allocation is the validity bitmap, including a short tail.
    total <- total + x$numeric_transfer[["capacity_bytes"]] + ceiling(rows / 8)
    expect_equal(bytes(reader$ptr), total)
    retained[[length(retained) + 1L]] <- x
    if (length(retained) == 2L) {
      expect_equal(bytes(reader$ptr, reset = TRUE), total)
      total <- 0
    }
  }
  sas7bdat_close(reader)
  rm(x, retained)
  gc()
  gc()
  expect_equal(bytes(reader$ptr), total)
})
