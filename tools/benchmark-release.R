# Release comparison, with all generated files kept under one work directory.
# Install official CRAN 0.0.9 into WORK/libraries/cran009, the current 0.1.0
# source into WORK/libraries/release010, and haven into WORK/libraries/deps.
# Use the same R/compiler/dependencies for all source installations.
# Rscript tools/benchmark-release.R generate WORK 1000000
# Rscript tools/benchmark-release.R compare WORK 5
# Rscript tools/benchmark-release.R validate WORK
# Optional last argument selects a fixture directory, e.g. generate WORK 2000 smoke,
# validate WORK smoke, and compare WORK 1 smoke for a small launcher check.
# Parquet: 0.0.9 defaults, 0.1.0 all dictionaries, 0.1.0 selected columns disabled.
# Also compare 0.1.0 with all numeric columns disabled, and all dictionaries disabled.
# SAS-to-R: 0.1.0 with data.table::rbindlist(), and haven reading the whole file.
# All anotherSAS7bdat cases use chunk_rows = 100000L and chunk_bytes = NULL.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) >= 2L)
action <- args[1L]
root <- normalizePath(args[2L], winslash = "/", mustWork = TRUE)
.libPaths(c(file.path(root, "libraries", "deps"), .libPaths()))
options(haven.show_progress = FALSE)
stopifnot(requireNamespace("digest", quietly = TRUE))
numeric_groups <- list(
  region_code = 1:20, risk_group = c(0.5, 1, 1.5), triage_category = 1:5,
  diagnosis_group = 1:20, procedure_group = 1:15, provider_group = 1:50,
  funding_group = 1:8, severity_group = c(0.25, 0.5, 1, 2),
  deprivation_quintile = 1:5, remoteness_group = 1:5, outcome_code = 0:4
)
text_categories <- list(
  sex = c("Male", "Female"), visit_type = c("Emergency", "Planned", "Follow-up"),
  site = c("North", "South", "East", "West"),
  admission_type = c("Emergency", "Elective", "Other"),
  discharge_destination = c("Home", "Transfer", "Residential care", "Other"),
  insurance_type = c("Public", "Private", "Self-funded"),
  smoking_status = c("Never", "Former", "Current", "Unknown"),
  employment_status = c("Employed", "Unemployed", "Retired", "Other"),
  marital_status = c("Single", "Married", "Separated", "Widowed"),
  country_group = c("Australia", "New Zealand", "Other"),
  language_group = c("English", "Mandarin", "Arabic", "Other"),
  service_line = c("Medicine", "Surgery", "Mental health", "Other")
)
categorical_columns <- c("age_group", names(numeric_groups), names(text_categories))
plain_columns <- c("id", "encounter_id", "admitted_at", "discharged_at",
                   "arrival_at", "triage_at", "seen_at", "recorded_at")

value_hash <- function(x) {
  x <- if (is.character(x)) enc2utf8(as.character(x)) else as.numeric(x)
  digest::digest(x, algo = "sha256")
}
value_type <- function(x) {
  if (inherits(x, "Date")) "date" else if (inherits(x, "POSIXct")) "datetime"
  else if (is.character(x)) "character" else "numeric"
}
cases <- data.frame(
  fixture = "common", chunk_bytes = "NULL",
  variant = c("cran009", "release010", "release010", "release010", "haven",
              "release010", "release010"),
  mode = c("parquet", "parquet", "parquet", "read", "read", "parquet", "parquet"),
  dictionary = c("all", "all", "selected_off", NA, NA, "numeric_off", "none"),
  stringsAsFactors = FALSE
)
cases$chunk_bytes[cases$variant == "haven"] <- NA_character_
cases$id <- seq_len(nrow(cases))

if (action == "generate") {
  rows <- if (length(args) >= 3L) as.integer(args[3L]) else 1000000L
  dataset <- if (length(args) >= 4L) args[4L] else "fixtures"
  directory <- file.path(root, dataset)
  dir.create(directory, recursive = TRUE, showWarnings = FALSE)
  stopifnot(rows > 0L, requireNamespace("haven", quietly = TRUE))
  path <- file.path(directory, "common.sas7bdat")
  stopifnot(!file.exists(path))
  set.seed(20261206)
  birth_date <- as.Date("1940-01-01") + sample.int(27000L, rows, replace = TRUE) - 1L
  visit_date <- as.Date("2019-01-01") + sample.int(2192L, rows, replace = TRUE) - 1L
  admitted_at <- as.POSIXct(visit_date, tz = "UTC") +
    sample.int(86400L, rows, replace = TRUE) - 1L
  age <- floor(as.numeric(visit_date - birth_date) / 365.25)
  data <- data.frame(
    id = vapply(as.character(seq_len(rows)), digest::digest, character(1),
                algo = "md5", serialize = FALSE, USE.NAMES = FALSE),
    encounter_id = vapply(paste0("encounter-", seq_len(rows)), digest::digest,
                          character(1), algo = "md5", serialize = FALSE,
                          USE.NAMES = FALSE),
    birth_date = birth_date, visit_date = visit_date,
    referral_date = visit_date - sample.int(180L, rows, replace = TRUE),
    appointment_date = visit_date + sample(0:30, rows, replace = TRUE),
    diagnosis_date = visit_date - sample(0:3650, rows, replace = TRUE),
    followup_date = visit_date + sample.int(180L, rows, replace = TRUE),
    admitted_at = admitted_at,
    discharged_at = admitted_at + 10800 + sample.int(604800L, rows, replace = TRUE),
    arrival_at = admitted_at - sample(0:3600, rows, replace = TRUE),
    triage_at = admitted_at + sample.int(1800L, rows, replace = TRUE),
    seen_at = admitted_at + 1800 + sample.int(7200L, rows, replace = TRUE),
    recorded_at = admitted_at + sample.int(600L, rows, replace = TRUE),
    age = age,
    height_cm = round(rnorm(rows, 170, 10), 1),
    weight_kg = round(rlnorm(rows, log(75), 0.2), 1),
    systolic_bp = round(rnorm(rows, 125, 15)),
    diastolic_bp = round(rnorm(rows, 80, 10)),
    glucose = round(rlnorm(rows, log(5), 0.3), 2),
    cholesterol = round(rlnorm(rows, log(5), 0.2), 2),
    creatinine = round(rlnorm(rows, log(80), 0.3), 2),
    cost = round(rlnorm(rows, log(1000), 1), 2)
  )
  # Additional measurements: mean, standard deviation and decimal places.
  measurements <- rbind(
    temperature_c = c(36.8, 0.7, 1), heart_rate = c(75, 15, 0),
    respiratory_rate = c(16, 3, 0), oxygen_saturation = c(96, 1, 0),
    haemoglobin = c(135, 15, 0), white_cell_count = c(7, 2, 1),
    platelet_count = c(250, 50, 0), sodium = c(140, 3, 0),
    potassium = c(4, 0.4, 1), chloride = c(102, 3, 0),
    bicarbonate = c(24, 3, 0), urea = c(5, 1.5, 1),
    egfr = c(85, 20, 0), albumin = c(42, 4, 0),
    bilirubin = c(12, 5, 1), alt = c(30, 12, 0),
    ast = c(28, 10, 0), alp = c(80, 20, 0),
    calcium = c(2.3, 0.1, 2), magnesium = c(0.85, 0.1, 2),
    phosphate = c(1.1, 0.2, 2), lactate = c(1.5, 0.5, 2),
    crp = c(10, 8, 1), hba1c = c(5.5, 0.8, 1),
    triglycerides = c(1.5, 0.5, 2), hdl_cholesterol = c(1.3, 0.3, 2),
    ldl_cholesterol = c(2.8, 0.8, 2), ferritin = c(100, 40, 0),
    tsh = c(2, 0.8, 2), vitamin_d = c(65, 20, 0),
    bmi = c(26, 4, 1), waist_cm = c(90, 15, 1),
    pain_score = c(4, 1, 0), mobility_score = c(70, 5, 0),
    wait_minutes = c(60, 30, 1), treatment_minutes = c(90, 40, 1),
    travel_km = c(25, 15, 2), medication_dose = c(100, 30, 1),
    fluid_volume_ml = c(1500, 500, 0), length_of_stay_hours = c(48, 24, 1),
    procedure_count = c(2, 1, 0), medication_count = c(4, 2, 0),
    previous_visits = c(3, 2, 0), claim_amount = c(2000, 1000, 2),
    out_of_pocket = c(100, 50, 2)
  )
  for (name in rownames(measurements)) {
    spec <- measurements[name, ]
    data[[name]] <- round(pmax(0, rnorm(rows, spec[1L], spec[2L])), spec[3L])
  }
  data$age_group <- findInterval(age, c(0, 18, 35, 50, 65))
  for (name in names(numeric_groups)) {
    data[[name]] <- sample(numeric_groups[[name]], rows, replace = TRUE)
  }
  for (name in names(text_categories)) {
    data[[name]] <- sample(text_categories[[name]], rows, replace = TRUE)
  }
  types <- vapply(data, value_type, character(1))
  plain_columns <- c(plain_columns,
                     setdiff(names(data)[types == "numeric"], categorical_columns))
  stopifnot(ncol(data) == 92L, !anyDuplicated(names(data)),
            sum(types == "date") == 6L, sum(types == "datetime") == 6L,
            sum(types == "numeric") == 66L, sum(types == "character") == 14L,
            length(categorical_columns) == 24L,
            all(categorical_columns %in% names(data)),
            length(plain_columns) == 62L, all(plain_columns %in% names(data)))
  # Ordinary missing values in numeric and temporal fields; preserve their classes.
  for (name in names(data)[!vapply(data, is.character, logical(1))]) {
    data[[name]][sample.int(rows, floor(rows / 100))] <- NA
  }
  haven::write_sas(data, path)
  saveRDS(list(rows = rows, names = names(data),
               values = vapply(data, value_hash, character(1)),
               types = vapply(data, value_type, character(1))),
          file.path(directory, "common-expected.rds"))
  write.csv(data.frame(column = names(data),
                       type = vapply(data, value_type, character(1)),
                       source_storage = vapply(data, typeof, character(1)),
                       distinct = vapply(data, function(x) {
                         length(unique(x[!is.na(x)]))
                       }, integer(1)),
                       missing = vapply(data, function(x) sum(is.na(x)), integer(1)),
                       categorical = names(data) %in% categorical_columns,
                       selected_dictionary = !names(data) %in% plain_columns),
            file.path(directory, "columns.csv"), row.names = FALSE)
  saveRDS(list(rows = rows, seed = 20261206L, md5 = unname(tools::md5sum(path)),
               haven = as.character(packageVersion("haven"))),
          file.path(directory, "config.rds"))
  cat("Generated common", rows, "rows", ncol(data), "columns;",
      file.size(path), "bytes\n")
  quit(status = 0L)
}

if (action %in% c("compare", "validate")) {
  trials <- if (action == "compare" && length(args) >= 3L) as.integer(args[3L]) else 1L
  dataset <- if (action == "compare") {
    if (length(args) >= 4L) args[4L] else "fixtures"
  } else if (length(args) >= 3L) args[3L] else "fixtures"
  stopifnot(trials > 0L)
  selected <- seq_len(nrow(cases))
  results <- file.path(root, paste0("results-", dataset))
  dir.create(results, showWarnings = FALSE)
  dir.create(file.path(root, "outputs"), showWarnings = FALSE)
  script <- normalizePath(sub("^--file=", "", grep("^--file=", commandArgs(), value = TRUE)[1L]))
  rscript <- file.path(R.home("bin"), "Rscript.exe")
  if (.Platform$OS.type != "windows") rscript <- file.path(R.home("bin"), "Rscript")
  samples <- list()
  # Randomise case order with a fixed seed for reproducibility.
  set.seed(20261206)
  for (trial in seq_len(trials)) {
    order <- if (action == "compare") sample(selected) else selected
    for (position in seq_along(order)) {
      index <- order[position]
      output <- file.path(results, sprintf("%s-%02d-%02d.csv", action, trial, index))
      stopifnot(!file.exists(output))
      log <- sub("\\.csv$", ".log", output)
      status <- system2(rscript, shQuote(c("--vanilla", script, "worker", root,
                        action, dataset, as.character(index), as.character(trial), output)),
                        stdout = log, stderr = log)
      if (status != 0L) stop("Worker failed: ", log)
      sample <- read.csv(output, stringsAsFactors = FALSE)
      sample$position <- position
      samples[[length(samples) + 1L]] <- sample
      write.csv(do.call(rbind, samples), file.path(results, paste0(action, "-samples.csv")),
                row.names = FALSE)
      cat(action, "trial", trial, "case", position, "/", length(selected),
          sample$variant, sample$mode, sample$dictionary,
          if (action == "compare") paste(sample$seconds, "s") else "values verified", "\n")
      flush.console()
    }
  }
  samples <- do.call(rbind, samples)
  stopifnot(nrow(samples) == trials * length(selected))
  if (action == "compare") {
    groups <- split(samples, samples$case_id)
    summary <- do.call(rbind, lapply(groups, function(x) {
      stopifnot(nrow(x) == trials, length(unique(x$trial)) == trials)
      data.frame(x[1L, c("case_id", "variant", "version", "mode", "fixture",
                         "chunk_bytes", "dictionary")],
                 repetitions = trials, median = median(x$seconds),
                 minimum = min(x$seconds), maximum = max(x$seconds),
                 output_bytes = median(x$output_bytes))
    }))
    write.csv(summary, file.path(results, "summary.csv"), row.names = FALSE)
    print(summary, row.names = FALSE)
  }
  quit(status = 0L)
}

stopifnot(action == "worker", length(args) == 7L)
purpose <- args[3L]
dataset <- args[4L]
case <- cases[as.integer(args[5L]), ]
trial <- as.integer(args[6L])
output_csv <- args[7L]
directory <- file.path(root, dataset)
path <- file.path(directory, paste0(case$fixture, ".sas7bdat"))
expected <- readRDS(file.path(directory, paste0(case$fixture, "-expected.rds")))
output <- tempfile(pattern = "benchmark-", tmpdir = file.path(root, "outputs"), fileext = ".parquet")
if (case$variant == "haven") {
  stopifnot(requireNamespace("haven", quietly = TRUE))
  version <- as.character(packageVersion("haven"))
  run <- function() haven::read_sas(path, progress = FALSE)
} else {
  library(anotherSAS7bdat, lib.loc = file.path(root, "libraries", case$variant))
  version <- as.character(packageVersion("anotherSAS7bdat"))
  stopifnot(version == if (case$variant == "cran009") "0.0.9" else "0.1.0")
  if (case$mode == "read") {
    stopifnot(requireNamespace("data.table", quietly = TRUE))
    run <- function() {
      chunks <- list()
      sas7bdat_read(path, chunk_rows = 100000L, chunk_bytes = NULL, dates = TRUE,
                   callback = function(chunk) {
                     chunks[[length(chunks) + 1L]] <<- chunk
                   })
      data.table::rbindlist(chunks, use.names = TRUE)
    }
  } else {
    stopifnot(requireNamespace("arrow", quietly = TRUE), arrow::arrow_with_parquet())
    settings <- list(path = path, output = output, chunk_rows = 100000L,
                     chunk_bytes = NULL, dates = TRUE, compression = "snappy",
                     missing_tags = FALSE, progress = FALSE)
    # CRAN 0.0.9 enables dictionaries by default and has no dictionary arguments.
    if (case$variant == "release010") {
      settings$use_dictionary <- case$dictionary != "none"
      if (case$dictionary == "selected_off") {
        settings$dictionary_encoding <- list(
          cols = c(id = FALSE, encounter_id = FALSE,
                   "admitted_at:recorded_at" = FALSE, "age:out_of_pocket" = FALSE)
        )
      } else if (case$dictionary == "numeric_off") {
        settings$dictionary_encoding <- list(
          numeric = FALSE, datetime = FALSE,
          cols = c(id = FALSE, encounter_id = FALSE)
        )
      }
    }
    run <- function() do.call(sas7bdat_to_parquet, settings)
  }
}
if (purpose == "compare") {
  warmup <- run()
  rm(warmup)
  if (file.exists(output)) unlink(output)
  invisible(gc())
  # Normal automatic GC and any collection inside the public API are included.
  # No extra collection, profiling, validation or output deletion is timed.
  seconds <- system.time(value <- run(), gcFirst = FALSE)[["elapsed"]]
} else {
  value <- run()
  seconds <- NA_real_
}
output_bytes <- NA_real_
if (case$mode == "parquet") {
  stopifnot(value$completed, value$rows == expected$rows,
            value$chunks == ceiling(expected$rows / 100000), file.exists(output))
  output_bytes <- file.size(output)
  if (purpose == "validate") value <- arrow::read_parquet(output)
} else stopifnot(nrow(value) == expected$rows, identical(names(value), expected$names))
if (purpose == "validate") {
  stopifnot(nrow(value) == expected$rows, identical(names(value), expected$names),
            identical(vapply(value, value_hash, character(1)), expected$values),
            identical(vapply(value, value_type, character(1)), expected$types))
}
write.csv(data.frame(case_id = case$id, variant = case$variant, version = version,
                     mode = case$mode, fixture = case$fixture, chunk_bytes = case$chunk_bytes,
                     dictionary = case$dictionary, output_bytes = output_bytes,
                     rows = expected$rows, columns = length(expected$names),
                     trial = trial, seconds = seconds), output_csv, row.names = FALSE)
if (file.exists(output)) unlink(output)
