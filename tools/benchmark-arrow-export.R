# Generate deterministic fixtures:
# Rscript tools/benchmark-arrow-export.R generate input.sas7bdat numeric [rows]
# Rscript tools/benchmark-arrow-export.R generate input.sas7bdat mixed [rows]
# Benchmark one installed revision in a fresh process:
# Rscript tools/benchmark-arrow-export.R input.sas7bdat 100000 library-path read 5 results.csv
# Modes: read, parquet, parquet-copy, export, export-copy (default: all).
# Use identical settings for base/head; alternate process order, not concurrent runs.
# One untimed warm-up precedes measured runs. Timings include reader open/close
# and writer close/publication, but exclude output deletion. Parquet uses the
# public function's default Snappy codec, dates=TRUE, and per-batch full GC.
# Copy mode overrides only native_arrow_next in a local benchmark environment.
# Measure process peak memory externally: R heap excludes native allocations.
args <- commandArgs(TRUE)
stopifnot(length(args) >= 1L)
if (args[1L] == "generate") {
  stopifnot(length(args) >= 3L, requireNamespace("haven", quietly = TRUE))
  kind <- match.arg(args[3L], c("numeric", "mixed"))
  n <- if (length(args) >= 4L) as.integer(args[4L]) else 500000L
  stopifnot(!is.na(n), n > 0L, !file.exists(args[2L]))
  index <- seq_len(n)
  missing <- index %% 50L == 0L
  count <- if (kind == "numeric") 64L else 12L
  input <- as.data.frame(setNames(lapply(seq_len(count), function(j) {
    value <- as.double(index) / j
    value[missing] <- NA_real_
    value[index %% 997L == 0L] <- haven::tagged_na("A")
    value
  }), paste0("number", seq_len(count))))
  if (kind == "mixed") {
    for (j in 5:7) {
      input[[j]] <- 21915 + (index %% 2000L) + j
      input[[j]][missing] <- NA_real_
      attr(input[[j]], "format.sas") <- "DATE9."
    }
    for (j in 8:10) {
      input[[j]] <- 1893456000 + index / 10 + j
      input[[j]][missing] <- NA_real_
      attr(input[[j]], "format.sas") <- "DATETIME26.6"
    }
    for (j in 11:12) attr(input[[j]], "format.sas") <- "TIME12.3"
    for (j in 1:4) input[[paste0("text", j)]] <-
      sprintf("%08d-%d-%s", index, j, strrep("caf\u00e9-", 12))
  }
  suppressWarnings(haven::write_sas(input, args[2L]))
  cat("Generated", n, "rows,", ncol(input), "columns:", args[2L], "\n")
  quit(status = 0L)
}
path <- normalizePath(args[1L], mustWork = TRUE)
n <- if (length(args) >= 2L) as.integer(args[2L]) else 100000L
if (length(args) >= 3L) {
  library(anotherSAS7bdat, lib.loc = normalizePath(args[3L]))
} else {
  library(anotherSAS7bdat)
}
modes <- c("read", "parquet", "parquet-copy", "export", "export-copy")
if (length(args) >= 4L) modes <- match.arg(args[4L], modes)
iterations <- if (length(args) >= 5L) as.integer(args[5L]) else 5L
stopifnot(!is.na(n), n > 0L, !is.na(iterations), iterations > 0L)
if (any(modes != "read")) stopifnot(requireNamespace("arrow", quietly = TRUE))
namespace <- asNamespace("anotherSAS7bdat")
native_next <- get("native_arrow_next", namespace)
has_transfer <- "copy_only" %in% names(formals(native_next))
if (any(grepl("copy$", modes)) && !has_transfer) stop("Copy mode requires the PR build.")
info_reader <- sas7bdat_open(path)
expected_rows <- sas7bdat_info(info_reader)$rows_total
sas7bdat_close(info_reader)

run <- function(mode) {
  output <- tempfile("arrow-benchmark-", tmpdir = dirname(path), fileext = ".parquet")
  on.exit(unlink(output))
  transferred <- capacity <- gc_seconds <- 0
  copy_only <- grepl("copy$", mode)
  next_batch <- function(ptr, n, dates, tags) {
    x <- if (has_transfer) native_next(ptr, n, dates, tags, copy_only) else
      native_next(ptr, n, dates, tags)
    if (!is.null(x) && has_transfer) {
      transferred <<- transferred + x$numeric_transfer[["bytes"]]
      capacity <<- capacity + x$numeric_transfer[["capacity_bytes"]]
    }
    x
  }
  collect <- function(...) {
    start <- proc.time()[["elapsed"]]
    result <- base::gc(...)
    gc_seconds <<- gc_seconds + proc.time()[["elapsed"]] - start
    invisible(result)
  }
  parquet <- sas7bdat_to_parquet
  environment(parquet) <- list2env(list(native_arrow_next = next_batch, gc = collect),
                                  parent = namespace)
  invisible(gc())
  elapsed <- system.time({
    if (mode == "read") {
      result <- sas7bdat_read(path, chunk_rows = n, dates = TRUE,
                              callback = function(chunk) invisible(NULL))
    } else if (startsWith(mode, "parquet")) {
      result <- parquet(path, output, chunk_rows = n, progress = FALSE)
    } else {
      reader <- sas7bdat_open(path, chunk_rows = n, dates = TRUE)
      on.exit(sas7bdat_close(reader), add = TRUE)
      tags <- rep("", nrow(sas7bdat_info(reader)$columns))
      rows <- chunks <- 0
      repeat {
        x <- next_batch(reader$ptr, n, TRUE, tags)
        if (is.null(x)) break
        batch <- arrow::RecordBatch$import_from_c(x$array, x$schema)
        rows <- rows + batch$num_rows
        chunks <- chunks + 1
        rm(x, batch)
        collect()
      }
      sas7bdat_close(reader)
      result <- list(rows = rows, chunks = chunks, completed = TRUE)
    }
  })[["elapsed"]]
  stopifnot(result$completed, result$rows == expected_rows)
  data.frame(mode, rows = result$rows, chunks = result$chunks, elapsed,
             gc_seconds, transferred_bytes = transferred, capacity_bytes = capacity,
             output_bytes = if (file.exists(output)) file.size(output) else NA_real_)
}
results <- list()
for (mode in modes) {
  invisible(run(mode))
  for (iteration in seq_len(iterations)) {
    result <- cbind(iteration, run(mode))
    print(result, row.names = FALSE)
    results[[length(results) + 1L]] <- result
  }
}
results <- do.call(rbind, results)
if (length(args) >= 6L) write.csv(results, args[6L], row.names = FALSE)
cat("R:", R.version.string, "\n")
for (p in c("anotherSAS7bdat", "Rcpp", "arrow")) {
  if (requireNamespace(p, quietly = TRUE)) cat(p, as.character(packageVersion(p)), "\n")
}
