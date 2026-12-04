# From the repository root, using separately installed baseline/head libraries:
# Rscript tools/benchmark-native-sharing.R generate .work/native-sharing 500000
# Rscript tools/benchmark-native-sharing.R compare .work/native-sharing/base-lib \
#   .work/native-sharing/head-lib .work/native-sharing 5
# Each trial uses fresh R processes in rotating baseline/head/head-copy order.
# Each workload has an untimed warm-up; input generation and process startup are
# excluded. Read timings include R data-frame construction and reader cleanup.
# Parquet timings include the existing writer and per-chunk garbage collection.
# Head-copy disables borrowing while retaining the same storage and pool.
# Fixtures cover numeric, mixed temporal/text, mostly unique, and repetitive strings.
# Timings are warm-cache; no speedup is assumed. Monitor native process RSS
# separately if needed (R heap statistics omit native allocations).
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) >= 2L)
action <- args[1L]
if (action == "generate") {
  directory <- args[2L]
  dir.create(directory, recursive = TRUE, showWarnings = FALSE)
  rows <- if (length(args) >= 3L) as.integer(args[3L]) else 500000L
  stopifnot(!is.na(rows), rows > 0L, requireNamespace("haven", quietly = TRUE))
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
    if (kind == "mixed") {
      for (j in 5:7) {
        data[[j]] <- 21915 + index %% 2000L + j
        data[[j]][index %% 17L == 0L] <- NA_real_
        attr(data[[j]], "format.sas") <- "DATE9."
      }
      for (j in 8:10) {
        data[[j]] <- 1893456000 + index / 10 + j
        data[[j]][index %% 17L == 0L] <- NA_real_
        attr(data[[j]], "format.sas") <- "DATETIME26.6"
      }
      for (j in 11:12) attr(data[[j]], "format.sas") <- "TIME12.3"
    }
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
  libraries <- setNames(lapply(args[2:3], normalizePath, mustWork = TRUE), c("base", "head"))
  libraries$copy <- libraries$head
  directory <- normalizePath(args[4L], mustWork = TRUE)
  trials <- as.integer(args[5L])
  stopifnot(!is.na(trials), trials > 0L, libraries$base != libraries$head)
  script <- normalizePath(sub("^--file=", "", grep("^--file=", commandArgs(), value = TRUE)[1L]),
                          mustWork = TRUE)
  samples <- list()
  for (trial in seq_len(trials)) {
    order <- names(libraries)[(seq_along(libraries) + trial - 2L) %% length(libraries) + 1L]
    for (label in order) {
      csv <- file.path(directory, paste0(label, "-", trial, ".csv"))
      status <- system2(file.path(R.home("bin"), "Rscript"), shQuote(c(
        "--vanilla", script, "measure", libraries[[label]], directory, label,
        as.character(trial), csv)))
      stopifnot(status == 0L)
      samples[[length(samples) + 1L]] <- read.csv(csv, stringsAsFactors = FALSE)
    }
  }
  samples <- do.call(rbind, samples)
  write.csv(samples, file.path(directory, "samples.csv"), row.names = FALSE)
  summary <- aggregate(seconds ~ fixture + mode + chunk_bytes + label, samples, median)
  summary <- reshape(summary, direction = "wide", idvar = c("fixture", "mode", "chunk_bytes"),
                     timevar = "label")
  summary$elapsed_reduction_pct <- ifelse(summary$seconds.base > 0,
    100 * (1 - summary$seconds.head / summary$seconds.base), NA_real_)
  summary$sharing_reduction_pct <- ifelse(summary$seconds.copy > 0,
    100 * (1 - summary$seconds.head / summary$seconds.copy), NA_real_)
  write.csv(summary, file.path(directory, "summary.csv"), row.names = FALSE)
  print(summary, row.names = FALSE)
  quit(status = 0L)
}
stopifnot(action == "measure", length(args) == 6L)
library(anotherSAS7bdat, lib.loc = normalizePath(args[2L], mustWork = TRUE))
stopifnot(requireNamespace("arrow", quietly = TRUE), arrow::arrow_with_parquet())
directory <- normalizePath(args[3L], mustWork = TRUE)
label <- match.arg(args[4L], c("base", "head", "copy"))
trial <- as.integer(args[5L])
native <- getFromNamespace("native_arrow_next", "anotherSAS7bdat")
has_control <- "copy_only" %in% names(formals(native))
stopifnot(label == "base" || has_control)
cases <- expand.grid(fixture = c("numeric", "mixed", "character-unique", "character-repeated"),
                     scenario = c("read-rows", "read-bytes", "parquet-rows",
                                  "parquet-bytes", "export-rows"),
                     stringsAsFactors = FALSE)
if (label == "copy") cases <- cases[!startsWith(cases$scenario, "read"), ]
if (trial %% 2L == 0L) cases <- cases[nrow(cases):1L, ]
samples <- list()
for (i in seq_len(nrow(cases))) {
  path <- file.path(directory, paste0(cases$fixture[i], ".sas7bdat"))
  scenario <- cases$scenario[i]
  mode <- sub("-(rows|bytes)$", "", scenario)
  target <- if (endsWith(scenario, "-bytes")) "8 MiB" else NULL
  reader <- sas7bdat_open(path)
  info <- sas7bdat_info(reader)
  rows <- info$rows_total
  column_count <- nrow(info$columns)
  sas7bdat_close(reader)
  rm(reader)
  output <- tempfile(tmpdir = directory, fileext = ".parquet")
  run <- function() {
    shared <- c(numeric_bytes = 0, text_bytes = 0, offset_bytes = 0)
    pool <- c(allocated = NA_real_, reused = NA_real_, returned = NA_real_,
              dropped = NA_real_, cached_batches = NA_real_, cached_bytes = NA_real_)
    gc_seconds <- 0
    gc_calls <- 0L
    collect <- function(...) {
      start <- proc.time()[["elapsed"]]
      result <- base::gc(...)
      gc_seconds <<- gc_seconds + proc.time()[["elapsed"]] - start
      gc_calls <<- gc_calls + 1L
      invisible(result)
    }
    next_batch <- function(ptr, n, dates, tags) {
      x <- if (has_control) native(ptr, n, dates, tags, copy_only = label == "copy") else
        native(ptr, n, dates, tags)
      if (!is.null(x) && has_control) {
        stats <- x$transfer
        shared <<- shared + stats[names(shared)]
        pool[c("allocated", "reused", "returned", "dropped")] <<-
          stats[c("allocated", "reused", "returned", "dropped")]
        for (name in c("cached_batches", "cached_bytes"))
          pool[[name]] <<- if (is.na(pool[[name]])) stats[[name]] else
            max(pool[[name]], stats[[name]])
      }
      x
    }
    result <- if (mode == "read") {
      sas7bdat_read(path, chunk_rows = 100000L, chunk_bytes = target, dates = TRUE,
                   callback = function(chunk) invisible(NULL))
    } else if (mode == "parquet") {
      # The same wrapper is used for every revision; the writer and its
      # per-batch GC policy are otherwise the public production path.
      parquet <- sas7bdat_to_parquet
      environment(parquet) <- list2env(list(native_arrow_next = next_batch, gc = collect),
                                       parent = asNamespace("anotherSAS7bdat"))
      parquet(path, output, chunk_rows = 100000L, chunk_bytes = target,
              dates = TRUE, missing_tags = FALSE, compression = "snappy", progress = FALSE)
    } else {
      reader <- sas7bdat_open(path, chunk_rows = 100000L, chunk_bytes = target, dates = TRUE)
      on.exit(sas7bdat_close(reader), add = TRUE)
      tags <- rep("", column_count)
      processed <- chunks <- 0
      repeat {
        x <- next_batch(reader$ptr, 100000L, TRUE, tags)
        if (is.null(x)) break
        batch <- arrow::RecordBatch$import_from_c(x$array, x$schema)
        processed <- processed + batch$num_rows
        chunks <- chunks + 1
        rm(batch, x)
        collect(verbose = FALSE)
      }
      list(completed = TRUE, rows = processed, chunks = chunks)
    }
    stopifnot(result$completed, result$rows == rows)
    if (!has_control || mode == "read") shared[] <- NA_real_
    if (label == "copy") stopifnot(all(shared == 0))
    list(chunks = result$chunks, shared = shared, pool = pool,
         gc_seconds = gc_seconds, gc_calls = gc_calls)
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
    input_bytes = file.size(path), output_bytes = output_bytes, seconds = seconds,
    gc_seconds = result$gc_seconds, gc_calls = result$gc_calls,
    as.list(result$shared), as.list(result$pool), row.names = NULL)
  cat(label, trial, scenario, cases$fixture[i], seconds, "seconds\n")
}
write.csv(do.call(rbind, samples), args[6L], row.names = FALSE)
