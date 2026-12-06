test_that("R metadata does not require Arrow field metadata accessors", {
  # Arrow < 25 has schema metadata but no Field$metadata accessor.
  schema <- list(
    names = c("time", "text", "time__sas_missing"),
    metadata = list(sas.label = "A labelled file"),
    WithMetadata = identity
  )
  columns <- data.frame(name = c("time", "text"),
                        type = c("double", "character"),
                        format = c("TIME12.3", "TIME12.3"),
                        label = c("Visit time", "Text label"))
  metadata <- anotherSAS7bdat:::parquet_r_metadata(schema, TRUE, columns)
  expect_identical(metadata$r$columns$time$attributes,
                   list(label = "Visit time", format.sas = "TIME12.3",
                        class = c("hms", "difftime"), units = "secs"))
  expect_null(metadata$r$columns$text$attributes$class)
  expect_null(metadata$r$columns$time__sas_missing)
  expect_identical(metadata$r$attributes$label, "A labelled file")
  metadata <- anotherSAS7bdat:::parquet_r_metadata(schema, FALSE, columns)
  expect_null(metadata$r$columns$time$attributes$class)
})

test_that("native Parquet conversion matches all three SAS compression types", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  for (compression in c("uncompressed", "rle", "rdc")) {
    path <- example_path(compression)
    output <- tempfile(fileext = ".parquet")
    on.exit(unlink(output), add = TRUE)
    collected <- collect_chunks(path)
    expected <- collected$data
    result <- sas7bdat_to_parquet(path, output, chunk_rows = 17L)
    table <- arrow::read_parquet(output, as_data_frame = FALSE)
    actual <- as.data.frame(table)
    expect_equal(result$rows, 120)
    expect_equal(result$chunks, 8)
    expect_true(result$completed)
    expect_identical(names(actual), names(expected))
    expect_length(result$missing_tag_columns, 0)
    expect_equal(plain_values(actual[names(expected)]), plain_values(expected), tolerance = 1e-6)
    expect_identical(class(actual$visit_date), "Date")
    expect_s3_class(actual$recorded_at, "POSIXct")
    expect_identical(attr(actual$recorded_at, "tzone"), "UTC")
    expect_s3_class(actual$visit_time, "hms")
    expect_identical(format(actual$visit_time[1:2]), c("09:00:30", "09:01:00"))
    for (name in names(expected)) {
      field <- table$schema$GetFieldByName(name)
      metadata <- collected$info$columns[match(name, collected$info$columns$name), ]
      # Older Arrow versions retain field metadata but cannot inspect it in R.
      if ("metadata" %in% names(field)) {
        expect_identical(field$metadata[["sas.label"]], metadata$label)
        expect_identical(field$metadata[["sas.format"]], metadata$format)
      }
      expect_identical(attr(actual[[name]], "label"),
                       if (nzchar(metadata$label)) metadata$label else NULL)
      expect_identical(attr(actual[[name]], "format.sas"),
                       if (nzchar(metadata$format)) metadata$format else NULL)
    }
    parquet <- arrow::ParquetFileReader$create(output)
    expect_equal(parquet$num_row_groups, 8)
  }
})

test_that("direct conversion never constructs R dataset columns", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(output))
  local_mocked_bindings(
    sas7bdat_read_chunk = function(...) stop("R data frame conversion was called"),
    native_next = function(...) stop("R column construction was called"),
    .package = "anotherSAS7bdat"
  )
  result <- sas7bdat_to_parquet(example_path("rle"), output,
                               chunk_rows = 19L, chunk_bytes = 1,
                               columns = c("text", "id"), missing_tags = FALSE)
  expect_equal(result$rows, 120)
  expect_equal(result$chunks, 120)
  expect_identical(names(arrow::read_parquet(output)), c("text", "id"))
  expect_length(result$missing_tag_columns, 0)
})

test_that("special missing tags and temporal edge cases are preserved explicitly", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  skip_if_not_installed("haven", "2.5.5")
  sas_tags <- vapply(c(LETTERS, "_"), function(tag) {
    bytes <- writeBin(NA_real_, raw(), size = 8L, endian = "little")
    bytes[5L] <- charToRaw(tag)
    readBin(bytes, "double", n = 1L, size = 8L, endian = "little")
  }, numeric(1))
  values <- c(0, -1.5, 90061.25, 0.125, NA_real_, sas_tags)
  input <- data.frame(time = values, number = values,
                      number__sas_missing = rep("existing", length(values)),
                      text = rep(c("caf\u00e9", "\u4e2d\u6587", "", "longer text"), 8L))
  attr(input$time, "format.sas") <- "TIME12.3"
  attr(input$time, "label") <- "Extended hours"
  path <- tempfile(fileext = ".sas7bdat")
  output <- paste0(tempfile(), "-\u6d4b\u8bd5.parquet")
  default_output <- tempfile(fileext = ".parquet")
  numeric_output <- tempfile(fileext = ".parquet")
  on.exit(unlink(c(path, output, default_output, numeric_output)))
  suppressWarnings(haven::write_sas(input, path))
  result <- sas7bdat_to_parquet(
    path, output, chunk_rows = 3L, missing_tags = TRUE,
    dictionary_encoding = list(columns = c(number__sas_missing.1 = FALSE))
  )
  data <- arrow::read_parquet(output)
  raw <- collect_chunks(path, dates = FALSE)$data
  expect_equal(data$time, raw$time, ignore_attr = TRUE)
  expect_s3_class(data$time, "hms")
  expect_identical(trimws(format(data$time[1:4])),
                   c("00:00:00.000", "-00:00:01.500", "25:01:01.250", "00:00:00.125"))
  expect_identical(is.na(data$number), is.na(raw$number))
  expect_identical(data$text, raw$text)
  expect_identical(data$number__sas_missing, rep("existing", length(values)))
  expect_identical(unname(result$missing_tag_columns["number"]), "number__sas_missing.1")
  # The generated collision suffix is independently addressable; the existing
  # source column and the other generated tag column keep their default encoding.
  flags <- c(time = TRUE, number = TRUE, number__sas_missing = TRUE, text = TRUE,
             time__sas_missing = TRUE, number__sas_missing.1 = FALSE)
  expect_identical(parquet_dictionary_flags(output), rep(list(flags), result$chunks))
  for (name in c("time", "number")) {
    expect_identical(data[[result$missing_tag_columns[[name]]]], haven::na_tag(raw[[name]]))
  }
  result <- sas7bdat_to_parquet(path, default_output)
  data <- arrow::read_parquet(default_output)
  expect_identical(names(data), names(input))
  expect_length(result$missing_tag_columns, 0)
  expect_s3_class(data$time, "hms")
  expect_identical(is.na(data$number), is.na(raw$number))
  expect_identical(data$number__sas_missing, rep("existing", length(values)))

  sas7bdat_to_parquet(path, numeric_output, dates = FALSE)
  data <- arrow::read_parquet(numeric_output)
  expect_null(attr(data$time, "class"))
  expect_equal(data$time, raw$time, ignore_attr = TRUE)
})

test_that("date precision checks leave no incomplete published output", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  skip_if_not_installed("haven", "2.5.5")
  input <- data.frame(day = c(3653, 3653.125), instant = c(0.125, 0.000000125))
  attr(input$day, "format.sas") <- "DATE9."
  attr(input$instant, "format.sas") <- "DATETIME26.6"
  path <- tempfile(fileext = ".sas7bdat")
  directory <- tempfile()
  dir.create(directory)
  output <- file.path(directory, "data.parquet")
  on.exit(unlink(c(path, directory), recursive = TRUE))
  suppressWarnings(haven::write_sas(input, path))
  expect_error(sas7bdat_to_parquet(path, output, chunk_rows = 1L), "dates = FALSE")
  expect_false(file.exists(output))
  expect_length(list.files(directory, all.files = TRUE, no.. = TRUE), 0)
  sas7bdat_to_parquet(path, output, dates = FALSE, missing_tags = FALSE)
  expect_identical(plain_values(arrow::read_parquet(output)), plain_values(input))
  before <- readBin(output, "raw", n = file.info(output)$size)
  expect_error(sas7bdat_to_parquet(path, output), "already exists")
  expect_identical(readBin(output, "raw", n = file.info(output)$size), before)
})

test_that("schema-only files and native exports survive cleanup", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  skip_if_not_installed("haven", "2.5.5")
  directory <- tempfile()
  dir.create(directory)
  path <- file.path(directory, "empty.sas7bdat")
  on.exit(unlink(directory, recursive = TRUE))
  empty <- data.frame(id = numeric(), text = character(), day = numeric(),
                      time = numeric(), instant = numeric())
  attr(empty$day, "format.sas") <- "DATE9."
  attr(empty$time, "format.sas") <- "TIME12.3"
  attr(empty$time, "label") <- "Visit time"
  attr(empty$instant, "format.sas") <- "DATETIME26.6"
  suppressWarnings(haven::write_sas(empty, path))
  cases <- list(
    list(),
    list(dictionary_encoding = list(numeric = FALSE, character = FALSE)),
    list(use_dictionary = FALSE,
         dictionary_encoding = list(columns = c("id:instant" = TRUE))),
    list(dictionary_encoding = list(columns = c(id = FALSE, text = TRUE)))
  )
  for (settings in cases) {
    output <- tempfile(tmpdir = directory, fileext = ".parquet")
    result <- do.call(sas7bdat_to_parquet, c(list(path = path, output = output), settings))
    expect_true(result$completed)
    expect_equal(result$rows, 0)
    expect_equal(result$chunks, 0)
    expect_equal(arrow::ParquetFileReader$create(output)$num_row_groups, 1)
    restored <- arrow::read_parquet(output)
    expect_identical(names(restored), names(empty))
    expect_equal(nrow(restored), 0L)
    expect_s3_class(restored$day, "Date")
    expect_s3_class(restored$time, "hms")
    expect_identical(attr(restored$time, "label"), "Visit time")
    expect_s3_class(restored$instant, "POSIXct")
  }

  reader <- sas7bdat_open(example_path("uncompressed"))
  on.exit(sas7bdat_close(reader), add = TRUE)
  tags <- rep("", nrow(sas7bdat_info(reader)$columns))
  exported <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 13L, TRUE, tags)
  batch <- arrow::RecordBatch$import_from_c(exported$array, exported$schema)
  first <- as.data.frame(batch)
  # The imported buffers own their data, independent of recycling/reader close.
  invisible(anotherSAS7bdat:::native_arrow_next(reader$ptr, 17L, TRUE, tags))
  sas7bdat_close(reader)
  gc()
  expect_identical(as.data.frame(batch), first)
})

test_that("writer and decoder errors clean up temporary Parquet files", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  directory <- tempfile()
  dir.create(directory)
  on.exit(unlink(directory, recursive = TRUE))
  output <- file.path(directory, "out.parquet")
  expect_error(sas7bdat_to_parquet(example_path("rdc"), output,
                                  compression = "not_a_codec"))
  expect_length(list.files(directory, all.files = TRUE, no.. = TRUE), 0)
  native_next_batch <- anotherSAS7bdat:::native_arrow_next
  calls <- 0L
  local_mocked_bindings(native_arrow_next = function(...) {
    calls <<- calls + 1L
    if (calls == 2L) stop("decoder failed")
    native_next_batch(...)
  }, .package = "anotherSAS7bdat")
  progress_text <- capture.output(
    expect_error(sas7bdat_to_parquet(example_path("rdc"), output,
                                    chunk_rows = 17L, progress = TRUE), "decoder failed")
  )
  expect_true(any(grepl("0%", progress_text, fixed = TRUE)))
  expect_false(any(grepl("100%", progress_text, fixed = TRUE)))
  expect_equal(calls, 2L)
  expect_length(list.files(directory, all.files = TRUE, no.. = TRUE), 0)
})

test_that("Parquet progress reports written batches and successful completion", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  output <- tempfile(fileext = ".parquet")
  quiet_output <- tempfile(fileext = ".parquet")
  on.exit(unlink(c(output, quiet_output)))
  progress_text <- capture.output(
    result <- sas7bdat_to_parquet(example_path("rle"), output,
                                  chunk_rows = 60L, progress = TRUE)
  )
  expect_true(any(grepl("50%", progress_text, fixed = TRUE)))
  expect_true(any(grepl("100%", progress_text, fixed = TRUE)))
  expect_true(result$completed)
  expect_equal(nrow(arrow::read_parquet(output)), result$rows)

  quiet_text <- capture.output(
    sas7bdat_to_parquet(example_path("rle"), quiet_output, progress = FALSE)
  )
  expect_length(quiet_text, 0)
  expect_identical(arrow::read_parquet(output), arrow::read_parquet(quiet_output))
})

test_that("a writer failure does not publish a partial file", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  directory <- tempfile()
  dir.create(directory)
  on.exit(unlink(directory, recursive = TRUE))
  output <- file.path(directory, "out.parquet")
  native_next_batch <- anotherSAS7bdat:::native_arrow_next
  # Deliberately supply a valid batch with raw-double dates to a typed-date
  # writer: Arrow must reject the schema mismatch during the actual write.
  local_mocked_bindings(native_arrow_next = function(ptr, n, dates, tags) {
    native_next_batch(ptr, n, FALSE, tags)
  }, .package = "anotherSAS7bdat")
  expect_error(sas7bdat_to_parquet(example_path("rle"), output), "[Ss]chema")
  expect_length(list.files(directory, all.files = TRUE, no.. = TRUE), 0)
})

test_that("unsupported Arrow versions fail before checking capabilities or opening files", {
  skip_if_not_installed("arrow", "18.1.0")
  original_version <- utils::packageVersion
  local_mocked_bindings(packageVersion = function(pkg, ...) {
    if (identical(pkg, "arrow")) return(package_version("17.0.0.1"))
    original_version(pkg, ...)
  }, .package = "utils")
  local_mocked_bindings(
    arrow_with_parquet = function() stop("Arrow capabilities should not be checked"),
    .package = "arrow"
  )
  local_mocked_bindings(
    native_open = function(...) stop("The SAS reader should not be opened"),
    .package = "anotherSAS7bdat"
  )
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(output), add = TRUE)
  expect_error(sas7bdat_to_parquet(example_path("rle"), output),
               "Update the arrow package to version 18.1.0 or later", fixed = TRUE)
  expect_false(file.exists(output))
})

test_that("Arrow without Parquet support fails before opening files", {
  skip_if_not_installed("arrow", "18.1.0")
  local_mocked_bindings(arrow_with_parquet = function() FALSE, .package = "arrow")
  local_mocked_bindings(
    native_open = function(...) stop("The SAS reader should not be opened"),
    .package = "anotherSAS7bdat"
  )
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(output), add = TRUE)
  expect_error(sas7bdat_to_parquet(example_path("rle"), output),
               "arrow package must be installed with Parquet support", fixed = TRUE)
  expect_false(file.exists(output))
})

test_that("cumulative export accounting ignores buffer release and is reader-local", {
  reader <- sas7bdat_open(example_path("rle"))
  other <- sas7bdat_open(example_path("rle"))
  on.exit(sas7bdat_close(reader), add = TRUE)
  on.exit(sas7bdat_close(other), add = TRUE)
  bytes <- anotherSAS7bdat:::native_arrow_allocated_bytes
  tags <- rep("", nrow(sas7bdat_info(reader)$columns))
  expect_equal(bytes(reader$ptr), 0)
  first <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 13L, TRUE, tags)
  first_bytes <- bytes(reader$ptr)
  expect_gt(first_bytes, 0)
  second <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 17L, TRUE, tags)
  total_bytes <- bytes(reader$ptr)
  expect_gt(total_bytes, first_bytes)
  expect_equal(bytes(other$ptr), 0)
  # Neither live nor released exports reduce the cumulative allocation count.
  gc()
  expect_equal(bytes(reader$ptr), total_bytes)
  rm(second)
  gc()
  gc()
  expect_equal(bytes(reader$ptr), total_bytes)
  expect_equal(bytes(reader$ptr, reset = TRUE), total_bytes)
  expect_equal(bytes(reader$ptr), 0)
  third <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 11L, TRUE, tags)
  third_bytes <- bytes(reader$ptr)
  expect_gt(third_bytes, 0)
  # Releasing a buffer from the previous interval must not alter the new one.
  rm(first)
  gc()
  gc()
  expect_equal(bytes(reader$ptr), third_bytes)
  sas7bdat_close(reader)
  expect_equal(bytes(reader$ptr), third_bytes)
  rm(third)
  gc()
  gc()
  expect_equal(bytes(reader$ptr), third_bytes)
  expect_equal(bytes(other$ptr), 0)
  bytes(reader$ptr, reset = TRUE)
  expect_equal(bytes(reader$ptr), 0)
})

test_that("cumulative collection leaves reachable imported Arrow buffers valid", {
  skip_if_not_installed("arrow", "18.1.0")
  reader <- sas7bdat_open(example_path("uncompressed"))
  on.exit(sas7bdat_close(reader), add = TRUE)
  tags <- rep("", nrow(sas7bdat_info(reader)$columns))
  bytes <- anotherSAS7bdat:::native_arrow_allocated_bytes
  exported <- anotherSAS7bdat:::native_arrow_next(reader$ptr, 13L, TRUE, tags)
  batch <- arrow::RecordBatch$import_from_c(exported$array, exported$schema)
  expected <- as.data.frame(batch)
  rm(exported)
  gc()
  gc()
  expect_gt(bytes(reader$ptr), 0)
  anotherSAS7bdat:::parquet_collect(reader, threshold = 1)
  expect_equal(bytes(reader$ptr), 0)
  sas7bdat_close(reader)
  expect_identical(as.data.frame(batch), expected)
  # Arrow-backed R columns in expected can retain the same native buffers.
  rm(batch, expected)
  gc()
  gc()
  expect_equal(bytes(reader$ptr), 0)
})

test_that("Parquet collection resets the cumulative counter at the byte threshold", {
  allocated <- 256 * 1024^2 - 1
  resets <- 0L
  local_mocked_bindings(
    native_arrow_allocated_bytes = function(ptr, reset = FALSE) {
      previous <- allocated
      if (reset) {
        allocated <<- 0
        resets <<- resets + 1L
      }
      previous
    },
    .package = "anotherSAS7bdat"
  )
  collect <- anotherSAS7bdat:::parquet_collect
  reader <- list(ptr = NULL)
  expect_null(collect(reader))
  expect_equal(resets, 0L)
  allocated <- allocated + 1
  collect(reader)
  expect_equal(allocated, 0)
  expect_equal(resets, 1L)
  expect_null(collect(reader))
  expect_null(collect(reader, threshold = 1))
  expect_equal(resets, 1L)
  # Oversized batches trigger one collection and start the next interval at zero.
  allocated <- 3 * 256 * 1024^2
  collect(reader)
  expect_equal(allocated, 0)
  expect_equal(resets, 2L)
  allocated <- 1
  collect(reader, threshold = 1)
  expect_equal(allocated, 0)
  expect_equal(resets, 3L)
})

test_that("Parquet conversions collect cumulative allocations on success and failure", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  original_next <- anotherSAS7bdat:::native_arrow_next
  original_collect <- anotherSAS7bdat:::parquet_collect
  bytes <- anotherSAS7bdat:::native_arrow_allocated_bytes
  run_case <- function(kind) {
    ptr <- NULL
    calls <- collections <- 0L
    local_mocked_bindings(
      native_arrow_next = function(pointer, n, dates, tags) {
        ptr <<- pointer
        calls <<- calls + 1L
        if (kind == "decoder" && calls == 3L) stop("injected decoder failure")
        if (kind == "interrupt" && calls == 3L) {
          stop(structure(list(message = "injected interrupt"),
                         class = c("interrupt", "condition")))
        }
        original_next(pointer, n, if (kind == "writer") FALSE else dates, tags)
      },
      parquet_collect = function(reader, threshold = 256 * 1024^2) {
        # Exercise repeated real native counter resets using a small fixture.
        threshold <- if (threshold == 1) 1 else 3000
        before <- bytes(reader$ptr)
        original_collect(reader, threshold)
        if (before >= threshold) {
          collections <<- collections + 1L
          expect_equal(bytes(reader$ptr), 0)
        }
      },
      .package = "anotherSAS7bdat"
    )
    directory <- tempfile()
    dir.create(directory)
    on.exit(unlink(directory, recursive = TRUE), add = TRUE)
    output <- file.path(directory, "out.parquet")
    result <- tryCatch(
      sas7bdat_to_parquet(example_path("rle"), output, chunk_rows = 17L),
      error = function(e) conditionMessage(e),
      interrupt = function(e) conditionMessage(e)
    )
    expect_equal(bytes(ptr), 0)
    expect_gte(collections, 1L)
    if (kind == "success") {
      expect_true(result$completed)
      expect_equal(result$rows, 120)
      expect_gte(collections, 2L)
    } else {
      expect_match(result, switch(kind, decoder = "injected decoder failure",
                                 interrupt = "injected interrupt", writer = "[Ss]chema"))
      expect_length(list.files(directory, all.files = TRUE, no.. = TRUE), 0)
    }
  }
  for (kind in c("success", "decoder", "writer", "interrupt")) run_case(kind)
})
