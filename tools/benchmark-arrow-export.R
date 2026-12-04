# Run with installed development package:
# Rscript tools/benchmark-arrow-export.R file.sas7bdat [chunk_rows]
args <- commandArgs(TRUE)
stopifnot(length(args) >= 1L)
library(anotherSAS7bdat)
stopifnot(requireNamespace("arrow", quietly = TRUE))
n <- if (length(args) >= 2L) as.integer(args[2L]) else 100000L
run <- function(copy_only, write = FALSE) {
  reader <- sas7bdat_open(args[1L], chunk_rows = n, dates = FALSE)
  on.exit(sas7bdat_close(reader))
  tags <- rep("", nrow(sas7bdat_info(reader)$columns))
  rows <- bytes <- capacity <- 0
  if (write) {
    path <- tempfile(fileext = ".parquet")
    on.exit(unlink(path), add = TRUE)
    schema <- arrow::Schema$import_from_c(anotherSAS7bdat:::native_arrow_schema(reader$ptr, FALSE, tags))
    sink <- arrow::FileOutputStream$create(path)
    writer <- arrow::ParquetFileWriter$create(schema, sink)
    on.exit({try(writer$Close(), silent = TRUE); try(sink$close(), silent = TRUE)}, add = TRUE)
  }
  elapsed <- system.time({
    repeat {
      x <- anotherSAS7bdat:::native_arrow_next(reader$ptr, n, FALSE, tags, copy_only)
      if (is.null(x)) break
      batch <- arrow::RecordBatch$import_from_c(x$array, x$schema)
      rows <- rows + batch$num_rows
      bytes <- bytes + x$numeric_transfer[["bytes"]]
      capacity <- capacity + x$numeric_transfer[["capacity_bytes"]]
      if (write) writer$WriteBatch(batch, chunk_size = n)
      rm(x, batch)
      invisible(gc())
    }
    if (write) { writer$Close(); sink$close() }
  })[["elapsed"]]
  data.frame(copy_only, write, rows, elapsed, bytes, capacity)
}
for (write in c(FALSE, TRUE)) {
  print(run(TRUE, write))
  print(run(FALSE, write))
}
