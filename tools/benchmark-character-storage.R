# From the repository root, using separately installed baseline/head libraries:
# Rscript tools/benchmark-character-storage.R generate .work/character-perf 500000
# Rscript tools/benchmark-character-storage.R compare .work/character-perf/base-lib \
#   .work/character-perf/head-lib .work/character-perf 5
# Each paired trial uses fresh R processes in alternating baseline/head order.
# Each workload has an untimed warm-up; input generation and process startup are
# excluded. Read timings include R data-frame construction and reader cleanup.
# Parquet timings include the existing writer and per-chunk garbage collection.
# Fixtures cover numeric control, mixed, mostly unique, and repetitive strings.
# Timings are warm-cache; no speedup is assumed. Monitor native process RSS
# separately if needed (R heap statistics omit native allocations).
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) >= 2L)
action <- args[1L]
if (action == "generate") {
  directory <- args[2L]
  dir.create(directory, recursive = TRUE, showWarnings = FALSE)
  rows <- if (length(args) >= 3L) as.integer(args[3L]) else 500000L
  stopifnot(rows > 0L, requireNamespace("haven", quietly = TRUE))
  for (kind in c("numeric", "mixed", "character-unique", "character-repeated")) {
    count <- switch(kind, numeric = 64L, mixed = 12L, 0L)
    columns <- setNames(lapply(seq_len(count), function(j) {
      x <- (as.double(seq_len(rows)) %% 100003) / j
      if (rows >= 97L) x[seq.int(97L, rows, by = 97L)] <- NA_real_
      x
    }), paste0(rep("number", count), seq_len(count)))
    index <- seq_len(rows)
    text_count <- switch(kind, numeric = 0L, mixed = 4L, 16L)
    for (j in seq_len(text_count)) {
      x <- if (kind == "character-repeated") {
        rep(c("", "caf\u00e9", "\u4e2d\u6587", strrep("x", 80), paste0("value-", j)),
            length.out = rows)
      } else {
        sprintf("%08d-%02d-%s", index, j,
                rep(c("a", "caf\u00e9", "\u4e2d\u6587", strrep("x", 80)), length.out = rows))
      }
      x[index %% 17L == 0L] <- ""
      columns[[paste0("text", j)]] <- x
    }
    data <- as.data.frame(columns, stringsAsFactors = FALSE)
    path <- file.path(directory, paste0(kind, ".sas7bdat"))
    stopifnot(!file.exists(path))
    suppressWarnings(haven::write_sas(data, path))
    cat(kind, rows, "rows", ncol(data), "columns", file.size(path), "bytes\n")
    rm(data)
    invisible(gc())
  }
  quit(status = 0L)
}
if (action == "compare") {
  stopifnot(length(args) == 5L)
  libraries <- setNames(lapply(args[2:3], normalizePath), c("base", "head"))
  directory <- normalizePath(args[4L])
  trials <- as.integer(args[5L])
  stopifnot(!is.na(trials), trials > 0L, libraries[[1L]] != libraries[[2L]])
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
  }
  samples <- do.call(rbind, samples)
  write.csv(samples, file.path(directory, "samples.csv"), row.names = FALSE)
  summary <- aggregate(seconds ~ fixture + mode + chunk_bytes + label, samples, median)
  summary <- reshape(summary, direction = "wide", idvar = c("fixture", "mode", "chunk_bytes"),
                     timevar = "label")
  summary$elapsed_reduction_pct <- 100 * (1 - summary$seconds.head / summary$seconds.base)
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
cases <- expand.grid(fixture = c("numeric", "mixed", "character-unique", "character-repeated"),
                     scenario = c("read-rows", "read-bytes", "parquet-rows", "parquet-bytes"),
                     stringsAsFactors = FALSE)
if (trial %% 2L == 0L) cases <- cases[nrow(cases):1L, ]
samples <- list()
for (i in seq_len(nrow(cases))) {
  path <- file.path(directory, paste0(cases$fixture[i], ".sas7bdat"))
  mode <- if (startsWith(cases$scenario[i], "parquet")) "parquet" else "read"
  target <- if (endsWith(cases$scenario[i], "-bytes")) "8 MiB" else NULL
  reader <- sas7bdat_open(path)
  info <- sas7bdat_info(reader)
  rows <- info$rows_total
  column_count <- nrow(info$columns)
  sas7bdat_close(reader)
  output <- tempfile(tmpdir = directory, fileext = ".parquet")
  run <- function() {
    result <- if (mode == "read") {
      sas7bdat_read(path, chunk_rows = 100000L, chunk_bytes = target, dates = FALSE,
                   callback = function(chunk) invisible(NULL))
    } else {
      sas7bdat_to_parquet(path, output, chunk_rows = 100000L, chunk_bytes = target,
                         dates = FALSE, missing_tags = FALSE, compression = "snappy",
                         progress = FALSE)
    }
    stopifnot(result$completed, result$rows == rows)
    invisible(result)
  }
  invisible(run())
  unlink(output)
  invisible(gc())
  seconds <- system.time(result <- run())[["elapsed"]]
  output_bytes <- if (mode == "parquet") file.size(output) else NA_real_
  unlink(output)
  samples[[i]] <- data.frame(label = label, trial = trial, fixture = cases$fixture[i],
                             mode = mode, chunk_bytes = if (is.null(target)) "NULL" else target,
                             rows = rows, columns = column_count, chunks = result$chunks,
                             input_bytes = file.size(path), output_bytes = output_bytes,
                             seconds = seconds)
  cat(label, trial, cases$scenario[i], cases$fixture[i], seconds, "seconds\n")
}
write.csv(do.call(rbind, samples), args[6L], row.names = FALSE)
