test_that("packed character arenas preserve empty and variable UTF-8 strings", {
  skip_if_not_installed("haven", "2.5.5")
  path <- tempfile(fileext = ".sas7bdat")
  on.exit(unlink(path))
  n <- 601L
  input <- data.frame(id = as.double(seq_len(n)),
    empty = rep("", n),
    text = rep(c("", "caf\u00e9", "\u4e2d\u6587", "a b",
                 strrep("\u00e9", 500), "", "last"), length.out = n),
    later = c(rep("", 300), rep("nonempty", n - 300L)))
  suppressWarnings(haven::write_sas(input, path))
  expected <- as.data.frame(haven::read_sas(path))
  selected <- c("later", "empty", "text", "id")
  for (target in list(NULL, 1024)) {
    reader <- sas7bdat_open(path, chunk_rows = 31L, chunk_bytes = target,
                           columns = selected, dates = FALSE)
    tryCatch({
      start <- 1L
      for (i in seq_len(n)) {
        request <- c(31L, 1L, 3L, 67L, 2L)[(i - 1L) %% 5L + 1L]
        chunk <- sas7bdat_read_chunk(reader, request)
        if (is.null(chunk)) break
        end <- start + nrow(chunk) - 1L
        expect_identical(names(chunk), selected)
        expect_identical(plain_values(chunk),
                         plain_values(expected[start:end, selected, drop = FALSE]))
        if (i == 1L && is.null(target))
          expect_equal(wait_for_decoded(reader, 93)$rows_decoded, 93)
        start <- end + 1L
      }
      expect_equal(start, n + 1L)
      expect_null(sas7bdat_read_chunk(reader))
      expect_equal(sas7bdat_info(reader)$rows_delivered, n)
    }, finally = sas7bdat_close(reader))
  }
})

test_that("packed Arrow text handles sliced and combined native batches", {
  skip_if_not_installed("haven", "2.5.5")
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  path <- tempfile(fileext = ".sas7bdat")
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(c(path, output)))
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
  on.exit(sas7bdat_close(reader), add = TRUE)
  tags <- rep("", length(selected))
  start <- 1L
  retained <- list()
  for (request in c(31L, 1L, 3L, 70L, 2L, 104L)) {
    exported <- anotherSAS7bdat:::native_arrow_next(reader$ptr, request, FALSE, tags)
    batch <- arrow::RecordBatch$import_from_c(exported$array, exported$schema)
    end <- start + request - 1L
    expect_equal(batch$num_rows, request)
    expect_identical(plain_values(as.data.frame(batch)),
                     plain_values(expected[start:end, , drop = FALSE]))
    retained[[length(retained) + 1L]] <- batch
    start <- end + 1L
    if (start == 32L)
      expect_equal(wait_for_decoded(reader, 93)$rows_decoded, 93)
  }
  expect_equal(start, n + 1L)
  expect_null(anotherSAS7bdat:::native_arrow_next(reader$ptr, 1L, FALSE, tags))
  sas7bdat_close(reader)
  gc()
  expect_identical(plain_values(do.call(rbind, lapply(retained, as.data.frame))),
                   plain_values(expected))

  result <- sas7bdat_to_parquet(path, output, chunk_rows = 31L,
    columns = selected, dates = FALSE, progress = FALSE)
  expect_true(result$completed)
  expect_equal(result$rows, n)
  expect_equal(result$chunks, 7)
  restored <- arrow::read_parquet(output)
  expect_identical(plain_values(restored), plain_values(expected))
  expect_false(anyNA(restored$empty))
})

test_that("packed arenas retain the historical logical byte estimate", {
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
  # Every 100-row batch and the first 256 rows have the same mean byte
  # length, so the estimate must differ from the all-empty case by 2.75.
  expect_equal(actual$info$estimated_row_bytes - blank$info$estimated_row_bytes,
               mean(nchar(enc2utf8(input$text), type = "bytes")))
  expect_identical(plain_values(actual$data), plain_values(input))
  expect_identical(plain_values(blank$data), list(text = rep("", 600)))
})
