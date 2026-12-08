# Original dense mixed dataset: 1,000,000 rows and 92 columns by default.
# Run first: Rscript generate_dense92.R /path/to/data
# Optional smaller row count: Rscript generate_dense92.R /path/to/data 1000
# Requires haven and digest. Creates dense92/common.sas7bdat and validation metadata.
args <- commandArgs(TRUE)
stopifnot(length(args)>=1L)
dir.create(args[1L],recursive=TRUE,showWarnings=FALSE)
root <- normalizePath(args[1L],mustWork=TRUE)
.libPaths(c(file.path(root,'libraries','deps'),.libPaths()))
rows <- if(length(args)>=2L) as.integer(args[2L]) else 1000000L
stopifnot(length(rows)==1L,!is.na(rows),rows>0L,
 requireNamespace('haven',quietly=TRUE),requireNamespace('digest',quietly=TRUE))
options(haven.show_progress=FALSE)
directory <- file.path(root,'dense92')
dir.create(directory,recursive=TRUE,showWarnings=FALSE)
path <- file.path(directory,'common.sas7bdat')
if(file.exists(path)) stop('File already exists: ',path)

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
