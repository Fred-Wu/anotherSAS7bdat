# Independent base/candidate comparison; run in separate R processes.
# The base process writes the fixtures and reference results exactly once.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 3L, args[1L] %in% c("base", "head"))
base <- identical(args[1L], "base")
library(anotherSAS7bdat, lib.loc = args[2L])
dir <- normalizePath(args[3L], mustWork = TRUE)
paths <- setNames(file.path(dir, paste0(c("uncompressed", "rle", "rdc",
  "mixed", "legacy", "invalid"), ".sas7bdat")),
  c("uncompressed", "rle", "rdc", "mixed", "legacy", "invalid"))

if (base) {
  for (codec in c("uncompressed", "rle", "rdc"))
    stopifnot(file.copy(file.path("inst", "examples",
      paste0("example_", codec, ".sas7bdat")), paths[[codec]]))
  tags <- vapply(c(LETTERS, "_"), function(tag) {
    bytes <- writeBin(NA_real_, raw(), size = 8L, endian = "little")
    bytes[5L] <- charToRaw(tag)
    readBin(bytes, "double", n = 1L, size = 8L, endian = "little")
  }, double(1))
  n <- 1301L
  values <- rep(c(0, -0.125, 3653, 90061.25, NA_real_, tags), length.out = n)
  unicode <- c("\u4e2d\u6587", "\u65e5\u672c", "\ud55c\uae00", "\U0001f600",
               "e\u0301", "\u00a0", "  code", ".", "0")
  input <- data.frame(id = as.double(seq_len(n)), number = values,
    day = values, time = values, instant = values, blank = rep("", n),
    dense = rep(c(unicode, ""), length.out = n), sparse = rep("", n),
    stringsAsFactors = FALSE)
  # Parquet DATE requires whole days. Preserve missing payloads verbatim.
  valid <- !is.na(input$day)
  input$day[valid] <- floor(input$day[valid])
  input$dense[401:600] <- ""
  input$sparse[c(1L, 255L, 256L, 257L, 599L, 600L, 601L, 1300L, 1301L)] <- unicode
  attr(input$day, "format.sas") <- "DATE9."
  attr(input$time, "format.sas") <- "TIME12.3"
  attr(input$instant, "format.sas") <- "DATETIME26.6"
  attr(input$dense, "label") <- "Unicode \u4e2d\u6587"
  attr(input$time, "label") <- "Time label"
  suppressWarnings(haven::write_sas(input, paths[["mixed"]]))

  marker <- charToRaw("MULTIBYTE_MARKER")
  input <- data.frame(text = rep(c("", rawToChar(marker)), 260L),
                      blank = rep("", 520L))
  suppressWarnings(haven::write_sas(input, paths[["legacy"]]))
  bytes <- readBin(paths[["legacy"]], "raw", n = file.size(paths[["legacy"]]))
  positions <- grepRaw(marker, bytes, fixed = TRUE, all = TRUE)
  stopifnot(length(positions) == 260L)
  payload <- function(value, path) {
    changed <- bytes
    replacement <- c(value, rep(as.raw(32), length(marker) - length(value)))
    for (pos in positions) changed[pos + seq_along(marker) - 1L] <- replacement
    writeBin(changed, path)
  }
  payload(as.raw(c(0xd6, 0xd0, 0xce, 0xc4)), paths[["legacy"]])
  # Four bytes avoid Windows Riconv classifying short invalid input as EINVAL.
  payload(as.raw(c(0x81, 0x30, 0x41, 0x30)), paths[["invalid"]])
}

# identical() alone does not distinguish all NaN payloads or string encodings.
snapshot <- function(frame) {
  if (is.null(frame)) return(NULL)
  list(frame = frame, bytes = lapply(frame, function(col)
    if (typeof(col) == "double") writeBin(as.vector(unclass(col)), raw(),
                                           size = 8L, endian = "little") else NULL),
    encodings = lapply(frame, function(col)
      if (is.character(col)) Encoding(col) else NULL))
}

capture <- function(path, dates, columns = NULL, encoding = NULL) {
  options <- list(path = path, dates = dates, columns = columns, encoding = encoding)
  # The base has no read_all(): one complete chunk retains original metadata.
  reference <- if (base) {
    reader <- do.call(sas7bdat_open, c(options, list(chunk_rows = 10000L)))
    on.exit(sas7bdat_close(reader), add = TRUE)
    frame <- sas7bdat_read_chunk(reader)
    stopifnot(is.null(sas7bdat_read_chunk(reader)))
    sas7bdat_close(reader)
    frame
  } else do.call(sas7bdat_read_all, c(options, list(chunk_rows = 257L,
                                                  chunk_bytes = "32 KiB")))
  reader <- do.call(sas7bdat_open, c(options, list(chunk_rows = 257L,
                                                  chunk_bytes = "32 KiB")))
  on.exit(sas7bdat_close(reader), add = TRUE)
  chunks <- list()
  requests <- c(257L, 1L, 19L, 300L, 7L)
  i <- 0L
  repeat {
    i <- i + 1L
    frame <- sas7bdat_read_chunk(reader, requests[(i - 1L) %% length(requests) + 1L])
    if (is.null(frame)) break
    chunks[[i]] <- snapshot(frame)
  }
  info <- sas7bdat_info(reader)
  sas7bdat_close(reader)
  callback_chunks <- list()
  summary <- do.call(sas7bdat_read, c(options, list(chunk_rows = 17L,
    chunk_bytes = "32 KiB", callback = function(frame) {
      callback_chunks[[length(callback_chunks) + 1L]] <<- snapshot(frame)
      length(callback_chunks) < 2L
    })))

  output <- tempfile(fileext = ".parquet")
  on.exit(unlink(output), add = TRUE)
  conversion <- do.call(sas7bdat_to_parquet, c(options, list(output = output,
    chunk_rows = 257L, chunk_bytes = "32 KiB", missing_tags = TRUE, progress = FALSE)))
  table <- arrow::read_parquet(output, as_data_frame = FALSE)
  list(full = snapshot(reference), chunks = chunks, callback = callback_chunks,
    summary = summary, schema = info$columns,
    counts = info[c("rows_total", "rows_decoded", "rows_delivered", "status")],
    parquet = snapshot(as.data.frame(table)),
    parquet_schema = table$schema$ToString(),
    parquet_metadata = table$schema$metadata,
    parquet_counts = conversion[c("rows", "chunks", "completed", "missing_tag_columns")])
}

results <- list()
for (codec in c("uncompressed", "rle", "rdc")) {
  for (dates in c(TRUE, FALSE)) {
    results[[paste(codec, dates)]] <- capture(paths[[codec]], dates,
      c("notes", "text", "id", "group", "amount", "visit_time", "visit_date", "recorded_at"))
  }
  results[[paste(codec, "text")]] <- capture(paths[[codec]], FALSE, "text")
}
for (dates in c(TRUE, FALSE))
  results[[paste("mixed", dates)]] <- capture(paths[["mixed"]], dates,
    c("blank", "sparse", "dense", "id", "number", "instant", "day", "time"))
results[["legacy"]] <- capture(paths[["legacy"]], FALSE, encoding = "GB18030")
error <- tryCatch({
  if (base) sas7bdat_read(paths[["invalid"]], chunk_rows = 1L,
    encoding = "GB18030", callback = function(frame) TRUE)
  else sas7bdat_read_all(paths[["invalid"]], chunk_rows = 1L, encoding = "GB18030")
  NULL
}, error = conditionMessage)
stopifnot(is.character(error), length(error) == 1L, grepl("convert|encoding", error))
results[["invalid"]] <- error

reference <- file.path(dir, "base.rds")
if (base) {
  saveRDS(results, reference)
} else {
  expected <- readRDS(reference)
  stopifnot(identical(names(results), names(expected)))
  for (name in names(results)) {
    if (!identical(results[[name]], expected[[name]])) {
      print(all.equal(expected[[name]], results[[name]]))
      stop("SAS data-integrity comparison failed: ", name, call. = FALSE)
    }
  }
  cat("Base and candidate SAS values, bit patterns, metadata, chunk boundaries,",
      "early stops, conversion errors and Parquet results are identical.\n")
}
