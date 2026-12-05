# Release comparison, with all generated files kept under one work directory.
# Install official CRAN 0.0.9 into WORK/libraries/cran009, the release candidate
# into WORK/libraries/release010, and latest CRAN haven into WORK/libraries/deps.
# Use the same R/compiler/dependencies for all source installations.
# Rscript tools/benchmark-release.R generate WORK 1000000
# Rscript tools/benchmark-release.R compare WORK 5
# Only compare SAS-to-R between releases:
# Rscript tools/benchmark-release.R compare WORK 5 fixtures read-versions
# Optional value checks after timing: Rscript tools/benchmark-release.R validate WORK
# Optional last argument selects a fixture directory, e.g. generate WORK 2000 smoke,
# validate WORK smoke, and compare WORK 1 smoke for a small launcher check.
# Both Parquet and SAS-to-R compare 0.0.9 with 0.1.0. SAS-to-R also includes haven.
# Both package versions include data.table::rbindlist(); haven reads the file once.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) >= 2L)
action <- args[1L]
root <- normalizePath(args[2L], winslash = "/", mustWork = TRUE)
.libPaths(c(file.path(root, "libraries", "deps"), .libPaths()))
options(haven.show_progress = FALSE)
stopifnot(requireNamespace("digest", quietly = TRUE))
limits <- c("NULL", "8 MiB", "16 MiB", "64 MiB")

value_hash <- function(x) {
  x <- if (is.character(x)) enc2utf8(as.character(x)) else as.numeric(x)
  digest::digest(x, algo = "sha256")
}
cases <- rbind(
  expand.grid(fixture = c("numeric", "mixed"), chunk_bytes = limits,
              variant = c("cran009", "release010"), mode = "parquet"),
  expand.grid(fixture = c("numeric", "mixed"), chunk_bytes = limits,
              variant = c("cran009", "release010"), mode = "read"),
  expand.grid(fixture = c("numeric", "mixed"), chunk_bytes = "whole-file",
              variant = "haven", mode = "read")
)
cases[] <- lapply(cases, as.character)
cases$id <- seq_len(nrow(cases))

if (action == "generate") {
  rows <- if (length(args) >= 3L) as.integer(args[3L]) else 1000000L
  dataset <- if (length(args) >= 4L) args[4L] else "fixtures"
  directory <- file.path(root, dataset)
  dir.create(directory, recursive = TRUE, showWarnings = FALSE)
  stopifnot(rows > 0L, requireNamespace("haven", quietly = TRUE))
  for (kind in c("numeric", "mixed")) {
    path <- file.path(directory, paste0(kind, ".sas7bdat"))
    stopifnot(!file.exists(path))
    count <- if (kind == "numeric") 92L else 80L
    data <- as.data.frame(setNames(lapply(seq_len(count), function(j) {
      x <- (as.double(seq_len(rows)) %% 100003) / j
      if (rows >= 97L) x[seq.int(97L, rows, by = 97L)] <- NA_real_
      x
    }), paste0("number", seq_len(count))))
    if (kind == "mixed") for (j in 1:12) {
      data[[paste0("text", j)]] <- rep(
        c("", "caf\u00e9", "\u4e2d\u6587", strrep("x", 80), paste0("value-", j)),
        length.out = rows)
    }
    haven::write_sas(data, path)
    saveRDS(list(rows = rows, names = names(data),
                 values = vapply(data, value_hash, character(1))),
            file.path(directory, paste0(kind, "-expected.rds")))
    cat("Generated", kind, rows, "rows", ncol(data), "columns;",
        file.size(path), "bytes\n")
    rm(data)
    invisible(gc())
  }
  saveRDS(list(rows = rows, haven = as.character(packageVersion("haven"))),
          file.path(directory, "config.rds"))
  quit(status = 0L)
}

if (action %in% c("compare", "validate")) {
  trials <- if (action == "compare" && length(args) >= 3L) as.integer(args[3L]) else 1L
  dataset <- if (action == "compare") {
    if (length(args) >= 4L) args[4L] else "fixtures"
  } else if (length(args) >= 3L) args[3L] else "fixtures"
  stopifnot(trials > 0L)
  scope <- if (action == "compare" && length(args) >= 5L) args[5L] else "all"
  stopifnot(scope %in% c("all", "read-versions"))
  selected <- if (scope == "read-versions") {
    which(cases$mode == "read" & cases$variant != "haven")
  } else seq_len(nrow(cases))
  results <- file.path(root, paste0("results-", dataset))
  dir.create(results, showWarnings = FALSE)
  dir.create(file.path(root, "outputs"), showWarnings = FALSE)
  script <- normalizePath(sub("^--file=", "", grep("^--file=", commandArgs(), value = TRUE)[1L]))
  rscript <- file.path(R.home("bin"), "Rscript.exe")
  if (.Platform$OS.type != "windows") rscript <- file.path(R.home("bin"), "Rscript")
  samples <- list()
  # Rotate both readers and their settings, and both Parquet versions,
  # through different positions, with a fixed seed for reproducible ordering.
  set.seed(20261205)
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
          sample$variant, sample$mode, sample$fixture, sample$chunk_bytes,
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
      data.frame(x[1L, c("case_id", "variant", "version", "mode", "fixture", "chunk_bytes")],
                 repetitions = trials, median = median(x$seconds),
                 minimum = min(x$seconds), maximum = max(x$seconds))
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
target <- if (case$chunk_bytes == "NULL") NULL else case$chunk_bytes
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
      sas7bdat_read(path, chunk_rows = 100000L, chunk_bytes = target, dates = TRUE,
                   callback = function(chunk) {
                     chunks[[length(chunks) + 1L]] <<- chunk
                   })
      data.table::rbindlist(chunks, use.names = TRUE)
    }
  } else {
    stopifnot(requireNamespace("arrow", quietly = TRUE), arrow::arrow_with_parquet())
    run <- function() sas7bdat_to_parquet(path, output, chunk_rows = 100000L,
                       chunk_bytes = target, dates = TRUE, compression = "snappy",
                       missing_tags = FALSE, progress = FALSE)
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
if (case$mode == "parquet") {
  stopifnot(value$completed, value$rows == expected$rows, file.exists(output))
  if (purpose == "validate") value <- arrow::read_parquet(output)
} else stopifnot(nrow(value) == expected$rows, identical(names(value), expected$names))
if (purpose == "validate") {
  stopifnot(nrow(value) == expected$rows, identical(names(value), expected$names),
            identical(vapply(value, value_hash, character(1)), expected$values))
}
write.csv(data.frame(case_id = case$id, variant = case$variant, version = version,
                     mode = case$mode, fixture = case$fixture, chunk_bytes = case$chunk_bytes,
                     rows = expected$rows, columns = length(expected$names),
                     trial = trial, seconds = seconds), output_csv, row.names = FALSE)
if (file.exists(output)) unlink(output)
