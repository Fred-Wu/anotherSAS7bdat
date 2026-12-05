test_that("AMD fallback preserves values and metadata in every SAS architecture", {
  for (u64 in c(FALSE, TRUE)) for (endian in c("little", "big")) {
    paths <- vapply(c("initial", "all", "forward", "ordered"), function(layout) {
      amd_architecture_fixture(u64, endian, layout)
    }, character(1))
    on.exit(unlink(paths), add = TRUE)
    for (dates in c(FALSE, TRUE)) {
      expected <- collect_chunks(paths[["initial"]], dates = dates)
      expect_identical(names(expected$data), c("day", "text"))
      expect_identical(as.numeric(expected$data$day),
                       if (dates) as.numeric(as.Date("1960-01-01")) + 0:2 else as.double(0:2))
      expect_identical(as.character(expected$data$text), paste0("row", 1:3))
      expect_identical(expected$info$label, "Architecture fixture")
      expect_identical(attr(expected$data$day, "label"), "Observation day")
      expect_identical(attr(expected$data$text, "label"), "Row text")
      for (layout in c("all", "forward", "ordered")) {
        result <- collect_chunks(paths[[layout]], chunk_rows = 1L, dates = dates)
        context <- paste(if (u64) 64 else 32, endian, layout, dates)
        expect_identical(result$data, expected$data, info = context)
        expect_identical(result$info$columns, expected$info$columns, info = context)
        expect_identical(result$info$label, expected$info$label, info = context)
        expect_identical(result$info$compression, expected$info$compression, info = context)
        expect_equal(result$info$rows_decoded, 3L)
      }
    }
    # Remove the required AMD text, proving that these variants need fallback.
    bytes <- readBin(paths[["all"]], "raw", n = file.size(paths[["all"]]))
    header_size <- if (u64) 8192L else 1024L
    page_header <- if (u64) 40L else 24L
    word <- if (u64) 8L else 4L
    bytes[header_size + 2L * 4096L + page_header + 2L * word + 1L] <- as.raw(1)
    writeBin(bytes, paths[["all"]])
    expect_error(sas7bdat_open(paths[["all"]]), "Invalid file")
    unlink(paths)
  }
})

test_that("short final DATA pages use the file's type offset and byte order", {
  for (u64 in c(FALSE, TRUE)) for (endian in c("little", "big")) {
    path <- amd_architecture_fixture(u64, endian)
    on.exit(unlink(path), add = TRUE)
    bytes <- readBin(path, "raw", n = file.size(path))
    last_page <- length(bytes) - 4096L
    type_end <- if (u64) 34L else 18L

    writeBin(head(bytes, last_page + type_end - 1L), path)
    expect_error(sas7bdat_open(path), "Unable to read")
    writeBin(head(bytes, last_page + type_end), path)
    reader <- sas7bdat_open(path)
    expect_equal(sas7bdat_info(reader)$rows_decoded, 0)
    sas7bdat_close(reader)
    unlink(path)
  }
})

test_that("AMD fallback preserves Parquet schema and values in every SAS architecture", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet())
  for (u64 in c(FALSE, TRUE)) for (endian in c("little", "big")) {
    paths <- vapply(c("initial", "all", "ordered"), function(layout) {
      amd_architecture_fixture(u64, endian, layout)
    }, character(1))
    outputs <- paste0(paths, ".parquet")
    on.exit(unlink(c(paths, outputs)), add = TRUE)
    for (i in seq_along(paths)) {
      result <- sas7bdat_to_parquet(paths[[i]], outputs[[i]], chunk_rows = 1L,
                                    dates = TRUE, progress = FALSE)
      expect_true(result$completed)
      expect_equal(result$rows, 3L)
    }
    tables <- lapply(outputs, arrow::read_parquet, as_data_frame = FALSE)
    for (i in 2:3) {
      expect_true(tables[[1L]]$Equals(tables[[i]]))
      expect_identical(tables[[1L]]$schema$ToString(), tables[[i]]$schema$ToString())
      expect_identical(tables[[1L]]$schema$metadata, tables[[i]]$schema$metadata)
    }
    unlink(c(paths, outputs))
  }
})
