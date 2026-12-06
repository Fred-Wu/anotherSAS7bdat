test_that("dictionary settings are validated independently of Arrow", {
  validate <- anotherSAS7bdat:::validate_parquet_dictionary
  expect_null(validate(TRUE, NULL))
  expect_null(validate(FALSE, list()))
  expect_null(validate(FALSE, list(numeric = TRUE, cols = c(code = TRUE))))
  expect_error(validate(FALSE, list(columns = c(code = TRUE))),
               "Unknown `dictionary_encoding` settings: columns.", fixed = TRUE)
  for (value in list(NA, NULL, 1, "TRUE", logical(), c(TRUE, FALSE),
                     matrix(TRUE, 1, 1))) {
    expect_error(validate(value, NULL), "use_dictionary", fixed = TRUE)
  }
  for (value in list(TRUE, c(numeric = TRUE), list(TRUE),
                     list(numeric = TRUE, numeric = FALSE),
                     setNames(list(TRUE), NA_character_),
                     data.frame(numeric = TRUE))) {
    expect_error(validate(TRUE, value), "uniquely named list", fixed = TRUE)
  }
  expect_error(validate(TRUE, list(integer = TRUE)), "Unknown", fixed = TRUE)
  for (value in list(NA, NULL, 1, c(TRUE, FALSE), logical())) {
    expect_error(validate(TRUE, list(numeric = value)),
                 "dictionary_encoding$numeric", fixed = TRUE)
  }
  for (value in list(TRUE, c(code = NA), c(code = TRUE, code = FALSE),
                     setNames(TRUE, ""), setNames(TRUE, NA_character_),
                     c(code = 1), list(code = TRUE), NULL)) {
    expect_error(validate(TRUE, list(cols = value)),
                 "dictionary_encoding$cols", fixed = TRUE)
  }
})

test_that("dictionary precedence follows output order, types and generated tags", {
  resolve <- anotherSAS7bdat:::parquet_dictionary_settings
  source <- data.frame(
    name = c("SEX", "text", "day", "instant", "clock", "SEX__sas_missing"),
    type = c("double", "character", "double", "double", "double", "character"),
    format = c("", "DATE9.", "DATE9.", "DATETIME26.6", "TIME12.3", ""),
    stringsAsFactors = FALSE
  )
  fields <- c("clock", "instant", "SEX", "day", "text",
              "SEX__sas_missing", "SEX__sas_missing.1")
  config <- list(
    numeric = FALSE, character = TRUE, date = TRUE,
    datetime = FALSE, time = TRUE,
    cols = c(SEX = TRUE, text = FALSE, SEX__sas_missing.1 = FALSE)
  )
  expect_identical(resolve(fields, source, TRUE, FALSE, config),
                   c(TRUE, FALSE, TRUE, TRUE, FALSE, TRUE, FALSE))
  expect_identical(resolve(fields, source, FALSE, FALSE, config),
                   c(FALSE, FALSE, TRUE, FALSE, FALSE, TRUE, FALSE))
  expect_identical(resolve(fields, source, TRUE, TRUE, list(numeric = FALSE)),
                   c(TRUE, TRUE, FALSE, TRUE, TRUE, TRUE, TRUE))
  expect_identical(resolve(fields, source, TRUE, TRUE, NULL), TRUE)
  expect_identical(resolve(fields, source, TRUE, FALSE, list()), FALSE)
  expect_identical(resolve("SEX", source, TRUE, FALSE,
                           list(cols = c(SEX = TRUE))), TRUE)
  expect_identical(resolve(character(), source[FALSE, ], TRUE, FALSE,
                           list(numeric = TRUE)), FALSE)
  expect_error(resolve(fields, source, TRUE, TRUE,
                       list(cols = c(sex = TRUE))), "Unknown", fixed = TRUE)
})

test_that("dictionary selectors use the SAS input order", {
  select <- anotherSAS7bdat:::parquet_dictionary_columns
  fields <- c("ID", "SEX", "AGE", "NAME", "DATE", "TEXT", "X", "Y", "Z")
  expect_identical(select(fields, fields, c("1:3" = TRUE, "4" = TRUE, "7:9" = FALSE)),
                   c(TRUE, TRUE, TRUE, TRUE, NA, NA, FALSE, FALSE, FALSE))
  expect_identical(select(fields, fields, c("ID:NAME" = FALSE, "AGE" = FALSE,
                                            "7:9" = TRUE)),
                   c(FALSE, FALSE, FALSE, FALSE, NA, NA, TRUE, TRUE, TRUE))
  expect_identical(select(fields, fields, c("9:7" = FALSE, "NAME:SEX" = TRUE)),
                   c(NA, TRUE, TRUE, TRUE, NA, NA, FALSE, FALSE, FALSE))
  # Selected input columns follow the user's selection order. Appended tag
  # fields do not change the positional or named-range selector universe.
  input <- c("NAME", "AGE", "ID")
  output <- c(input, "AGE__sas_missing", "ID__sas_missing")
  expect_identical(select(output, input, c("1:2" = TRUE, "3" = FALSE,
                                           ID__sas_missing = TRUE)),
                   c(TRUE, TRUE, FALSE, NA, TRUE))
  expect_identical(select(output, input, c("ID:NAME" = FALSE)),
                   c(FALSE, FALSE, FALSE, NA, NA))
  expect_error(select(output, input, c("4" = TRUE)), "Out-of-range", fixed = TRUE)
  expect_error(select(output, input, c("1:4" = TRUE)), "Out-of-range", fixed = TRUE)
  expect_error(select(output, input, c("NAME:ID__sas_missing" = TRUE)),
               "Unknown", fixed = TRUE)
  expect_error(select(output, input, c("SEX" = TRUE)), "Unknown", fixed = TRUE)
  # Literal names win over selector syntax.
  literal <- c("ID", "4", "ID:NAME", "NAME")
  expect_identical(select(literal, literal, c("4" = TRUE, "ID:NAME" = FALSE)),
                   c(NA, TRUE, FALSE, NA))
  expect_identical(select("ID", "ID", c("1:1" = TRUE)), TRUE)
  expect_identical(select(character(), character(), NULL), logical())
  for (selector in c("0", "10", "1:10", "0:2", "999999999999999999999999:1")) {
    expect_error(select(fields, fields, setNames(TRUE, selector)), "Out-of-range",
                 fixed = TRUE)
  }
  for (selector in c("id", "ID:MISSING", "1:AGE", "ID:NAME:", ":ID", "ID:",
                     "-1", "1.5", "1::3")) {
    expect_error(select(fields, fields, setNames(TRUE, selector)), "Unknown",
                 fixed = TRUE)
  }
  expect_error(select(fields, fields, c("1:3" = TRUE, "AGE" = FALSE)),
               "Conflicting", fixed = TRUE)
  expect_error(select(fields, fields, c("ID:NAME" = TRUE, "2:5" = FALSE)),
               "Conflicting", fixed = TRUE)
})

test_that("dictionary settings control actual Parquet output without changing values", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  skip_if_not_installed("haven", "2.5.5")
  input <- data.frame(
    code = rep(c(1, 2), 2048L),
    text = rep(c(strrep("a", 40), strrep("b", 40)), 2048L)
  )
  path <- tempfile(fileext = ".sas7bdat")
  directory <- tempfile()
  dir.create(directory)
  on.exit(unlink(c(path, directory), recursive = TRUE))
  suppressWarnings(haven::write_sas(input, path))

  # Inspect stored encodings directly; file sizes also depend on writer details.
  cases <- list(
    default = list(),
    plain = list(use_dictionary = FALSE),
    text_only = list(use_dictionary = FALSE,
                     dictionary_encoding = list(character = TRUE)),
    code_only = list(use_dictionary = TRUE,
                     dictionary_encoding = list(numeric = FALSE, character = FALSE,
                                                cols = c("1:1" = TRUE)))
  )
  cases$text_range <- list(use_dictionary = FALSE,
                          dictionary_encoding = list(cols = c("text:text" = TRUE)))
  cases$code_range <- list(use_dictionary = FALSE,
                          dictionary_encoding = list(cols = c("code:code" = TRUE)))
  cases$both_range <- list(use_dictionary = FALSE,
                          dictionary_encoding = list(cols = c("code:text" = TRUE)))
  enabled_columns <- list(
    default = c("code", "text"), plain = character(),
    text_only = "text", code_only = "code",
    text_range = "text", code_range = "code", both_range = c("code", "text")
  )
  for (columns in list(c("code", "text"), c("text", "code"))) {
    # Positional selectors must follow the selection order, just like named
    # ranges. Metadata checks catch settings applied to the wrong column.
    cases$code_only$dictionary_encoding$cols <-
      setNames(TRUE, paste0(match("code", columns), ":", match("code", columns)))
    for (name in names(cases)) {
      output <- tempfile(tmpdir = directory, fileext = ".parquet")
      result <- do.call(sas7bdat_to_parquet, c(
        list(path = path, output = output, columns = columns, chunk_rows = 4096L,
             compression = "uncompressed", progress = FALSE),
        cases[[name]]
      ))
      expect_true(result$completed)
      expect_equal(result$rows, 4096)
      expect_equal(result$chunks, 1)
      actual <- arrow::read_parquet(output)
      expect_identical(plain_values(actual), plain_values(input[columns]))
      if (name == "default") reference <- actual
      else expect_identical(actual, reference)
      flags <- setNames(columns %in% enabled_columns[[name]], columns)
      expect_identical(parquet_dictionary_flags(output), list(flags), info = name)
    }
  }

  for (column in names(input)) {
    for (enabled in c(FALSE, TRUE)) {
      output <- tempfile(tmpdir = directory, fileext = ".parquet")
      result <- sas7bdat_to_parquet(
        path, output, columns = column, chunk_rows = 4096L,
        compression = "uncompressed", progress = FALSE,
        use_dictionary = !enabled,
        dictionary_encoding = list(cols = setNames(enabled, column))
      )
      expect_true(result$completed)
      expect_equal(result$rows, 4096)
      expect_equal(result$chunks, 1)
      expect_identical(plain_values(arrow::read_parquet(output)),
                       plain_values(input[column]))
      expect_identical(parquet_dictionary_flags(output), list(setNames(enabled, column)))
    }
  }
})

test_that("dictionary ranges use original SAS order with columns = NULL", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(output))
  result <- sas7bdat_to_parquet(
    example_path("rle"), output, columns = NULL, missing_tags = TRUE,
    chunk_rows = 17L, progress = FALSE, use_dictionary = FALSE,
    dictionary_encoding = list(cols = c("2:4" = TRUE, "6:7" = TRUE))
  )
  flags <- c(
    id = FALSE, group = TRUE, text = TRUE, amount = TRUE, visit_date = FALSE,
    visit_time = TRUE, recorded_at = TRUE, notes = FALSE,
    id__sas_missing = FALSE, amount__sas_missing = FALSE,
    visit_date__sas_missing = FALSE, visit_time__sas_missing = FALSE,
    recorded_at__sas_missing = FALSE
  )
  expect_true(result$completed)
  expect_equal(result$rows, 120)
  expect_equal(result$chunks, 8)
  expect_identical(names(arrow::read_parquet(output)), names(flags))
  expect_identical(parquet_dictionary_flags(output), rep(list(flags), result$chunks))
})

test_that("dictionary overrides encode reordered temporal and tag columns correctly", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  directory <- tempfile()
  dir.create(directory)
  on.exit(unlink(directory, recursive = TRUE))
  path <- example_path("rle")
  # Include amount so generated tag fields contain real special missing tags.
  columns <- c("recorded_at", "text", "amount", "visit_time", "visit_date")
  for (dates in c(TRUE, FALSE)) {
    baseline <- tempfile(tmpdir = directory, fileext = ".parquet")
    args <- list(path = path, columns = columns, dates = dates,
                 missing_tags = TRUE, chunk_rows = 17L, progress = FALSE)
    expected <- do.call(sas7bdat_to_parquet, c(args, list(output = baseline)))
    reference <- arrow::read_parquet(baseline)
    expected_dictionary <- c(
      recorded_at = !dates, text = TRUE, amount = FALSE,
      visit_time = !dates, visit_date = !dates,
      recorded_at__sas_missing = FALSE, amount__sas_missing = TRUE,
      visit_time__sas_missing = FALSE, visit_date__sas_missing = FALSE
    )
    expect_identical(names(reference), names(expected_dictionary))
    default_dictionary <- setNames(rep(TRUE, length(expected_dictionary)),
                                   names(expected_dictionary))
    expect_identical(parquet_dictionary_flags(baseline),
                     rep(list(default_dictionary), expected$chunks))

    # Complementary settings exercise both encodings for every field. Raw
    # temporal values must follow numeric, and a column override must beat the
    # character setting for tags. Inspect every row group, not just the first.
    for (invert in c(FALSE, TRUE)) {
      settings <- list(
        numeric = TRUE, date = FALSE, datetime = FALSE, time = FALSE,
        character = FALSE,
        cols = c("3" = FALSE, "text:text" = TRUE, amount__sas_missing = TRUE)
      )
      if (invert) settings <- lapply(settings, function(x) !x)
      output <- tempfile(tmpdir = directory, fileext = ".parquet")
      result <- do.call(sas7bdat_to_parquet, c(args, list(
        output = output, use_dictionary = !invert, dictionary_encoding = settings
      )))
      expect_true(result$completed)
      expect_identical(result$missing_tag_columns, expected$missing_tag_columns)
      expect_equal(result$chunks, expected$chunks)
      expect_identical(arrow::read_parquet(output), reference)
      flags <- if (invert) !expected_dictionary else expected_dictionary
      expect_identical(parquet_dictionary_flags(output), rep(list(flags), result$chunks),
                       info = paste("dates =", dates, ", invert =", invert))
    }
  }
})

test_that("invalid dictionary overrides do not publish incomplete files", {
  skip_if_not_installed("arrow", "18.1.0")
  skip_if_not(arrow::arrow_with_parquet(), "Arrow was built without Parquet support")
  directory <- tempfile()
  dir.create(directory)
  on.exit(unlink(directory, recursive = TRUE))
  output <- file.path(directory, "out.parquet")
  expect_error(sas7bdat_to_parquet(example_path("rle"), output, columns = "id",
                   dictionary_encoding = list(cols = c(text = TRUE))),
               "Unknown `dictionary_encoding$cols` selector: text.", fixed = TRUE)
  expect_error(sas7bdat_to_parquet(example_path("rle"), output, columns = "id",
                   missing_tags = TRUE,
                   dictionary_encoding = list(cols = c("1:2" = TRUE))),
               "Out-of-range", fixed = TRUE)
  expect_error(sas7bdat_to_parquet(example_path("rle"), output,
                   columns = c("id", "text"),
                   dictionary_encoding = list(cols = c("1:2" = TRUE, id = FALSE))),
               "Conflicting", fixed = TRUE)
  expect_length(list.files(directory, all.files = TRUE, no.. = TRUE), 0)
  local_mocked_bindings(
    native_open = function(...) stop("reader opened for invalid dictionary settings"),
    .package = "anotherSAS7bdat"
  )
  expect_error(sas7bdat_to_parquet(example_path("rle"), output,
                                  use_dictionary = NA),
               "use_dictionary", fixed = TRUE)
  expect_error(sas7bdat_to_parquet(example_path("rle"), output,
                                  dictionary_encoding = list(numeric = 1)),
               "dictionary_encoding$numeric", fixed = TRUE)
  expect_error(sas7bdat_to_parquet(example_path("rle"), output,
                                  dictionary_encoding = list(columns = c(id = TRUE))),
               "Unknown `dictionary_encoding` settings: columns.", fixed = TRUE)
  expect_length(list.files(directory, all.files = TRUE, no.. = TRUE), 0)
})
