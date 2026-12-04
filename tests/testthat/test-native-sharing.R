test_that("complete Arrow batches share native buffers and match copied exports", {
  skip_if_not_installed("arrow", "18.1.0")
  for (compression in c("uncompressed", "rle", "rdc")) {
    for (dates in c(TRUE, FALSE)) {
      local({
        a <- sas7bdat_open(example_path(compression), chunk_rows = 17L, dates = dates)
        b <- sas7bdat_open(example_path(compression), chunk_rows = 17L, dates = dates)
        on.exit({sas7bdat_close(a); sas7bdat_close(b)})
        info <- sas7bdat_info(a)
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
          expect_gt(x$transfer[["numeric_bytes"]], 0)
          expect_equal(x$transfer[["offset_bytes"]],
                       4 * (xa$num_rows + 1) * sum(info$columns$type == "character"))
          if (!dates) expect_equal(x$transfer[["shared_columns"]], nrow(info$columns))
          expect_equal(unname(y$transfer[1:4]), rep(0, 4))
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

test_that("packed character and numeric buffers survive reader finalization", {
  skip_if_not_installed("haven", "2.5.5")
  skip_if_not_installed("arrow", "18.1.0")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  n <- 211L
  input <- data.frame(id = as.double(seq_len(n)),
    empty = rep("", n),
    text = rep(c("", "a", "\u4e2d\u6587", strrep("z", 1024), "caf\u00e9"),
               length.out = n),
    later = c(rep("", 93), rep("\u00e9", n - 93L)))
  suppressWarnings(haven::write_sas(input, path))
  selected <- c("empty", "later", "text", "id")
  expected <- as.data.frame(haven::read_sas(path))[selected]
  reader <- sas7bdat_open(path, chunk_rows = 31L, columns = selected, dates = FALSE)
  on.exit(if (exists("reader", inherits = FALSE)) sas7bdat_close(reader), add = TRUE)
  tags <- rep("", length(selected))
  start <- 1L
  exports <- list()
  requests <- c(31L, 1L, 3L, 70L, 2L, 104L)
  for (request in requests) {
    exported <- anotherSAS7bdat:::native_arrow_next(reader$ptr, request, FALSE, tags)
    end <- start + request - 1L
    if (start == 1L) {
      expect_equal(exported$transfer[["shared_columns"]], 4)
      expect_equal(exported$transfer[["numeric_bytes"]], 8 * request)
      expect_equal(exported$transfer[["offset_bytes"]], 4 * (request + 1) * 3)
      expect_equal(exported$transfer[["text_bytes"]],
                   sum(nchar(enc2utf8(expected$text[start:end]), type = "bytes")))
      expect_equal(wait_for_decoded(reader, 93)$rows_decoded, 93)
    }
    if (start %in% c(32L, 33L, 36L))
      expect_equal(unname(exported$transfer[1:4]), rep(0, 4))
    exports[[length(exports) + 1L]] <- exported
    start <- end + 1L
  }
  expect_equal(start, n + 1L)
  expect_null(anotherSAS7bdat:::native_arrow_next(reader$ptr, 1L, FALSE, tags))
  # Deliberately do not explicitly close: the reader finalizer shuts down
  # the pool while unimported exports still own their native batches.
  rm(reader)
  gc()
  batches <- lapply(exports, function(x) arrow::RecordBatch$import_from_c(x$array, x$schema))
  expect_identical(vapply(batches, function(x) as.integer(x$num_rows), integer(1)), requests)
  expect_identical(plain_values(do.call(rbind, lapply(batches, as.data.frame))),
                   plain_values(expected))
  expect_false(anyNA(as.data.frame(batches[[1]])$empty))
})

test_that("released native batches are reused with a bounded idle cache", {
  skip_if_not_installed("haven", "2.5.5")
  skip_if_not_installed("arrow", "18.1.0")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  n <- 480L
  input <- data.frame(id = as.double(seq_len(n)),
    text = rep(c("", "caf\u00e9", "\u4e2d\u6587", strrep("z", 256)), length.out = n))
  suppressWarnings(haven::write_sas(input, path))
  reader <- sas7bdat_open(path, chunk_rows = 24L, dates = FALSE)
  on.exit(sas7bdat_close(reader), add = TRUE)
  rows <- 0L
  latest <- NULL
  repeat {
    exported <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 24L, FALSE, c("", ""))
    if (is.null(exported)) break
    latest <- exported$transfer
    expect_equal(latest[["shared_columns"]], 2)
    expect_lte(latest[["cached_batches"]], 2)
    expect_lte(latest[["cached_bytes"]], 512 * 1024^2)
    batch <- arrow::RecordBatch$import_from_c(exported$array, exported$schema)
    end <- rows + batch$num_rows
    expect_identical(plain_values(as.data.frame(batch)),
                     plain_values(input[seq.int(rows + 1L, end), , drop = FALSE]))
    rows <- end
    rm(batch, exported)
    gc()
  }
  expect_equal(rows, n)
  expect_gt(latest[["reused"]], 0)
  expect_gt(latest[["returned"]], 0)
  expect_lt(latest[["allocated"]], n / 24)
})

test_that("byte-limited complete mixed batches borrow both buffer types", {
  skip_if_not_installed("haven", "2.5.5")
  skip_if_not_installed("arrow", "18.1.0")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  input <- data.frame(id = as.double(1:120),
    text = rep(c("", "\u4e2d\u6587", strrep("x", 700)), 40))
  suppressWarnings(haven::write_sas(input, path))
  reader <- sas7bdat_open(path, chunk_rows = 100L, chunk_bytes = 1024, dates = FALSE)
  on.exit(sas7bdat_close(reader), add = TRUE)
  expected <- collect_chunks(path, chunk_rows = 100L, chunk_bytes = 1024, dates = FALSE)
  chunks <- list()
  repeat {
    x <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 100L, FALSE, c("", ""))
    if (is.null(x)) break
    expect_equal(x$transfer[["shared_columns"]], 2)
    batch <- arrow::RecordBatch$import_from_c(x$array, x$schema)
    chunks[[length(chunks) + 1L]] <- as.data.frame(batch)
    rm(batch, x)
  }
  expect_identical(vapply(chunks, nrow, integer(1)), vapply(expected$chunks, nrow, integer(1)))
  expect_identical(plain_values(do.call(rbind, chunks)), plain_values(input))
})

test_that("failed temporal export does not consume or mutate borrowed data", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  input <- data.frame(id = c(1, 2), text = c("", "caf\u00e9"), day = c(3653, 3653.125))
  attr(input$day, "format.sas") <- "DATE9."
  suppressWarnings(haven::write_sas(input, path))
  reader <- sas7bdat_open(path, chunk_rows = 2L)
  on.exit(sas7bdat_close(reader), add = TRUE)
  tags <- c("", "", "")
  expect_error(anotherSAS7bdat:::native_arrow_next(reader$ptr, 2L, TRUE, tags),
               "dates = FALSE")
  expect_equal(sas7bdat_info(reader)$rows_delivered, 0)
  x <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 2L, FALSE, tags)
  expect_equal(x$transfer[["shared_columns"]], 3)
  batch <- arrow::RecordBatch$import_from_c(x$array, x$schema)
  expect_identical(plain_values(as.data.frame(batch)), plain_values(input))
})

test_that("packed arenas preserve historical logical byte estimates", {
  skip_if_not_installed("haven", "2.5.5")
  paths <- vapply(seq_len(2), function(i) tempfile(fileext = ".sas7bdat"), "")
  on.exit(unlink(paths))
  input <- data.frame(text = rep(c("", "\u00e9", "\u4e2d\u6587", "abc"), 150))
  suppressWarnings(haven::write_sas(input, paths[1L]))
  suppressWarnings(haven::write_sas(data.frame(text = rep("", 600)), paths[2L]))
  blank <- collect_chunks(paths[2L], chunk_rows = 100L)
  actual <- collect_chunks(paths[1L], chunk_rows = 100L)
  expect_equal(blank$info$estimation_rows, 256)
  expect_equal(actual$info$estimation_rows, 256)
  expect_equal(actual$info$estimated_row_bytes - blank$info$estimated_row_bytes,
               mean(nchar(enc2utf8(input$text), type = "bytes")))
  expect_identical(plain_values(actual$data), plain_values(input))
  expect_identical(plain_values(blank$data), list(text = rep("", 600)))
})
