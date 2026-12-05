# Compare the public package APIs against the official CRAN 0.0.9 release.
# Install both revisions from source with the same R, dependencies and flags.
# From the repository root (create .work/gc-perf/cran-lib and head-lib first):
# Rscript -e 'install.packages("anotherSAS7bdat", repos="https://cran.r-project.org", type="source", lib=".work/gc-perf/cran-lib")'
# This command assumes 0.0.9 is the current CRAN release. If archived, download
# the official CRAN 0.0.9 source tarball and install it into cran-lib instead.
# R CMD INSTALL --preclean --library=.work/gc-perf/head-lib .
# Rscript tools/benchmark-cumulative-gc.R generate .work/gc-perf 1000000
# Rscript tools/benchmark-cumulative-gc.R compare .work/gc-perf/cran-lib .work/gc-perf/head-lib .work/gc-perf 5
# Each paired trial uses separate R processes in alternating CRAN/head order.
# Input generation, process startup, warm-up and output deletion are excluded.
# Timings cover the entire public read or conversion call, including cleanup.
# Every case uses chunk_rows = 100000L and dates = FALSE. Byte-limited cases
# additionally set chunk_bytes = "8 MiB"; row-only cases use NULL. Parquet uses
# Snappy, missing_tags = FALSE and progress = FALSE, with all 92 columns selected.
# To isolate numeric transfer with the same ReadStat and cumulative GC policy:
# Rscript tools/benchmark-cumulative-gc.R compare-transfer .work/gc-perf/head-lib .work/gc-perf 3
# This compares only the four Parquet cases, with copying forced on/off in the
# same build. It does not compare against CRAN or change the collection policy.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) >= 2L)
action <- args[1L]
if (action == "generate") {
  directory <- args[2L]
  dir.create(directory, recursive = TRUE, showWarnings = FALSE)
  rows <- if (length(args) >= 3L) as.integer(args[3L]) else 1000000L
  stopifnot(rows > 0L, requireNamespace("haven", quietly = TRUE))
  for (kind in c("numeric", "mixed")) {
    count <- if (kind == "numeric") 92L else 80L
    data <- as.data.frame(setNames(lapply(seq_len(count), function(j) {
      x <- (as.double(seq_len(rows)) %% 100003) / j
      if (rows >= 97L) x[seq.int(97L, rows, by = 97L)] <- NA_real_
      x
    }), paste0("number", seq_len(count))))
    if (kind == "mixed") {
      for (j in 1:12) data[[paste0("text", j)]] <- rep(
        c("", "caf\u00e9", "\u4e2d\u6587", strrep("x", 80), paste0("value-", j)),
        length.out = rows)
    }
    path <- file.path(directory, paste0(kind, ".sas7bdat"))
    suppressWarnings(haven::write_sas(data, path))
    cat(kind, rows, "rows", ncol(data), "columns", file.size(path), "bytes\n")
    rm(data)
    invisible(gc())
  }
  quit(status = 0L)
}
if (action %in% c("compare", "compare-transfer")) {
  transfer <- action == "compare-transfer"
  stopifnot(length(args) == if (transfer) 4L else 5L)
  if (transfer) {
    libraries <- setNames(rep(list(normalizePath(args[2L], mustWork = TRUE)), 2L),
                          c("copy", "transfer"))
  } else {
    libraries <- setNames(lapply(args[2:3], normalizePath, mustWork = TRUE), c("cran", "head"))
    stopifnot(libraries$cran != libraries$head)
    baseline <- utils::packageDescription("anotherSAS7bdat", lib.loc = libraries$cran)
    stopifnot(identical(baseline$Version, "0.0.9"))
  }
  # Source tarball installs do not always have a Repository field. Use the
  # official CRAN tarball, not a GitHub checkout with the same version number.
  directory <- normalizePath(args[if (transfer) 3L else 4L])
  trials <- as.integer(args[if (transfer) 4L else 5L])
  stopifnot(trials > 0L)
  script <- sub("^--file=", "", grep("^--file=", commandArgs(), value = TRUE)[1L])
  samples <- list()
  for (trial in seq_len(trials)) {
    order <- if (trial %% 2L) names(libraries) else rev(names(libraries))
    for (label in order) {
      csv <- file.path(directory, paste0(label, "-", trial, ".csv"))
      status <- system2(file.path(R.home("bin"), "Rscript"), shQuote(c(
        "--vanilla", script, "measure", libraries[[label]], directory, label,
        as.character(trial), csv)))
      stopifnot(status == 0L)
      samples[[length(samples) + 1L]] <- read.csv(csv)
    }
    pair <- do.call(rbind, tail(samples, 2L))
    pair <- reshape(pair[c("fixture", "mode", "chunk_bytes", "label", "seconds")],
                    direction = "wide", idvar = c("fixture", "mode", "chunk_bytes"),
                    timevar = "label")
    cat("Completed pair", trial, "\n")
    print(pair, row.names = FALSE)
    write.csv(pair, file.path(directory, paste0("pair-", trial, ".csv")), row.names = FALSE)
  }
  samples <- do.call(rbind, samples)
  write.csv(samples, file.path(directory, "samples.csv"), row.names = FALSE)
  summary <- aggregate(seconds ~ fixture + mode + chunk_bytes + label, samples, median)
  summary <- reshape(summary, direction = "wide", idvar = c("fixture", "mode", "chunk_bytes"),
                     timevar = "label")
  summary$elapsed_reduction_pct <- if (transfer)
    100 * (1 - summary$seconds.transfer / summary$seconds.copy) else
    100 * (1 - summary$seconds.head / summary$seconds.cran)
  write.csv(summary, file.path(directory, "summary.csv"), row.names = FALSE)
  print(summary, row.names = FALSE)
  quit(status = 0L)
}
stopifnot(action == "measure", length(args) == 6L)
library(anotherSAS7bdat, lib.loc = normalizePath(args[2L]))
stopifnot(requireNamespace("arrow", quietly = TRUE), arrow::arrow_with_parquet())
directory <- args[3L]
label <- args[4L]
trial <- as.integer(args[5L])
parquet <- sas7bdat_to_parquet
if (label %in% c("copy", "transfer")) {
  native_next <- anotherSAS7bdat:::native_arrow_next
  stopifnot("copy_only" %in% names(formals(native_next)))
  environment(parquet) <- list2env(list(native_arrow_next = function(ptr, n, dates, tags) {
    native_next(ptr, n, dates, tags, copy_only = label == "copy")
  }), parent = environment(sas7bdat_to_parquet))
}
cases <- expand.grid(fixture = c("numeric", "mixed"),
                     scenario = c("read-rows", "read-bytes", "parquet-rows", "parquet-bytes"),
                     stringsAsFactors = FALSE)
if (label %in% c("copy", "transfer")) cases <- cases[startsWith(cases$scenario, "parquet"), ]
if (trial %% 2L == 0L) cases <- cases[nrow(cases):1L, ]
samples <- list()
for (i in seq_len(nrow(cases))) {
  path <- file.path(directory, paste0(cases$fixture[i], ".sas7bdat"))
  mode <- if (startsWith(cases$scenario[i], "parquet")) "parquet" else "read"
  target <- if (endsWith(cases$scenario[i], "-bytes")) "8 MiB" else NULL
  reader <- sas7bdat_open(path)
  rows <- sas7bdat_info(reader)$rows_total
  sas7bdat_close(reader)
  output <- tempfile(tmpdir = directory, fileext = ".parquet")
  run <- function() {
    result <- if (mode == "read") {
      sas7bdat_read(path, chunk_rows = 100000L, chunk_bytes = target, dates = FALSE,
                   callback = function(chunk) invisible(NULL))
    } else {
      parquet(path, output, chunk_rows = 100000L, chunk_bytes = target,
                         dates = FALSE, missing_tags = FALSE, compression = "snappy",
                         progress = FALSE)
    }
    stopifnot(result$completed, result$rows == rows)
    if (mode == "parquet") stopifnot(file.exists(output))
    invisible(result)
  }
  invisible(run())
  unlink(output)
  invisible(gc())
  seconds <- system.time(result <- run())[["elapsed"]]
  unlink(output)
  samples[[i]] <- data.frame(label = label, trial = trial, fixture = cases$fixture[i],
                             mode = mode, chunk_bytes = if (is.null(target)) "NULL" else target,
                             chunk_rows = 100000L, rows = rows, columns = 92L,
                             chunks = result$chunks,
                             dates = FALSE,
                             compression = if (mode == "parquet") "snappy" else NA_character_,
                             missing_tags = if (mode == "parquet") FALSE else NA,
                             seconds = seconds)
  cat(label, trial, cases$scenario[i], cases$fixture[i], seconds, "seconds\n")
}
write.csv(do.call(rbind, samples), args[6L], row.names = FALSE)
