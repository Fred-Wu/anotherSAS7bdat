# Read encoding metadata from the small, unencrypted files made by our tests.
# Arrow's R reader does not expose it. This handles the Thrift Compact types
# used in their footers, not arbitrary Parquet files or large i64 values.
# Field IDs and encodings: apache/parquet-format, src/main/thrift/parquet.thrift.
# Wire format: apache/thrift, doc/specs/thrift-compact-protocol.md.
parquet_column_encodings <- function(path) {
  con <- file(path, "rb")
  on.exit(close(con))
  size <- file.size(path)
  seek(con, size - 8, origin = "start")
  footer_size <- readBin(con, "integer", n = 1L, size = 4L, endian = "little")
  stopifnot(identical(readBin(con, "raw", 4L), charToRaw("PAR1")),
            footer_size > 0, footer_size <= size - 12)
  seek(con, size - 8 - footer_size, origin = "start")
  footer <- readBin(con, "raw", footer_size)
  position <- 0L
  take <- function(n) {
    stopifnot(position + n <= length(footer))
    value <- footer[position + seq_len(n)]
    position <<- position + n
    value
  }
  byte <- function() as.integer(take(1L))
  varint <- function() {
    value <- 0
    for (shift in seq(0, 49, by = 7)) {
      b <- byte()
      value <- value + (b %% 128) * 2^shift
      if (b < 128) return(value)
    }
    stop("Integer exceeds the test footer reader's supported range")
  }
  integer_value <- function() {
    value <- varint()
    if (value %% 2) -(value + 1) / 2 else value / 2
  }
  read_value <- function(type) {
    if (type == 1L) return(TRUE)
    if (type == 2L) return(FALSE)
    if (type == 3L) return(byte())
    if (type %in% 4:6) return(integer_value())
    if (type == 7L) return(take(8L))
    if (type == 8L) return(take(varint())) # binary, including string values
    if (type == 9L) {
      header <- byte()
      n <- header %/% 16L
      if (n == 15L) n <- varint()
      return(lapply(seq_len(n), function(i) read_value(header %% 16L)))
    }
    if (type == 12L) {
      fields <- list()
      id <- 0L
      repeat {
        header <- byte()
        if (header == 0L) return(fields)
        delta <- header %/% 16L
        id <- if (delta) id + delta else integer_value()
        fields[as.character(id)] <- list(read_value(header %% 16L))
      }
    }
    stop("Unsupported test footer type: ", type)
  }
  metadata <- read_value(12L)
  stopifnot(position == footer_size)
  # FileMetaData.row_groups (4) -> RowGroup.columns (1) ->
  # ColumnChunk.meta_data (3) -> ColumnMetaData.encodings (2), path (3).
  lapply(metadata[["4"]], function(group) {
    columns <- lapply(group[["1"]], function(column) column[["3"]])
    names <- vapply(columns, function(column) {
      stopifnot(length(column[["3"]]) == 1L) # Our output schema is flat.
      rawToChar(column[["3"]][[1L]])
    }, character(1))
    setNames(lapply(columns, function(column) unlist(column[["2"]])), names)
  })
}

parquet_dictionary_flags <- function(path) {
  lapply(parquet_column_encodings(path), function(group) {
    # PLAIN (0) also encodes dictionary pages. Only PLAIN_DICTIONARY (2) and
    # RLE_DICTIONARY (8) establish dictionary encoding of the data pages.
    vapply(group, function(encodings) any(encodings %in% c(2, 8)), logical(1))
  })
}
