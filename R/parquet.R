#' Convert SAS data directly to Parquet
#'
#' Stream a SAS file into one Parquet file without constructing R data frames
#' or R character vectors. Requires the optional arrow package (>= 18.1.0)
#' with Parquet support enabled.
#'
#' @inheritParams sas7bdat_read
#' @param output Path to a new local Parquet file. The parent directory must
#'   exist. Existing files are never overwritten.
#' @param compression Parquet compression codec, for example `"snappy"`,
#'   `"zstd"`, or `"uncompressed"`, supported by your arrow installation.
#' @param dates Whether to convert recognized SAS dates and datetimes to
#'   Parquet date and UTC timestamp types. SAS times retain double seconds and
#'   are restored as `hms` when imported into R with arrow.
#'   Set to `FALSE` to retain all original SAS numeric values.
#' @param missing_tags Whether to retain SAS special missing tags in additional
#'   character columns. The default, `FALSE`, keeps the original column set.
#'   Set to `TRUE` to add one `<name>__sas_missing`
#'   column for each numeric source column, with unique names when necessary.
#'   These contain `"a"` through `"z"` or `"_"` for special missing values,
#'   and null otherwise. Numeric missing values themselves become Parquet nulls.
#'   With `FALSE`, ordinary and special missing values both become nulls;
#'   their missing status is preserved but special codes are discarded.
#' @param progress A logical value. Set to `TRUE` to show a console progress
#'   bar, or `FALSE` to hide it. The default, `interactive()`, shows the bar
#'   in interactive R sessions and hides it when running via `Rscript`.
#'   Progress uses the SAS row count and updates after each batch is written.
#'   It reaches 100% only after the completed output file is published.
#' @param use_dictionary A logical value controlling the default Parquet
#'   dictionary encoding for all columns. The default, `TRUE`, preserves the
#'   existing behaviour. Set to `FALSE` to disable it by default.
#'   Enabling it allows dictionary encoding; Arrow may fall back to plain
#'   encoding if a dictionary grows too large.
#' @param dictionary_encoding Optional named list of dictionary encoding
#'   overrides, or `NULL` (default). Supported type names are `numeric`
#'   (including integer-valued SAS numbers), `character`, `date`, `datetime`,
#'   and `time`, each with a single logical value. The optional `columns`
#'   entry is a named logical vector of column settings. Names may be exact
#'   column names, quoted 1-based positions (e.g. `"4"`), inclusive positional
#'   ranges (e.g. `"1:3"`), or inclusive named ranges (e.g. `"ID:NAME"`).
#'   Positions and ranges follow the original SAS column order when
#'   `columns = NULL`, or the order specified by the `columns` selection
#'   otherwise. Generated missing-tag columns are not included in positions
#'   or ranges but can be addressed by their exact names. Exact names take
#'   precedence over selector syntax. Overlapping selectors must agree.
#'   Column overrides take precedence over type overrides, which take
#'   precedence over `use_dictionary`. With
#'   `dates = FALSE`, SAS dates, datetimes and times are treated as numeric.
#'   Generated missing-tag columns are treated as character. Dictionary
#'   encoding is lossless; settings may affect conversion time and file size.
#' @return An invisible list containing `path`, `rows`, `chunks`, `completed`,
#'   and `missing_tag_columns`, a named mapping from numeric source columns to
#'   their tag columns (empty when `missing_tags = FALSE`).
#' @details
#' Native decoded batches are exported through the Arrow C Data Interface.
#' R coordinates the writer and holds small schema and batch handles; dataset
#' values remain in native buffers. The persistent SAS reader, column selection,
#' UTF-8 decoding, adaptive buffer sizing, and bounded read-ahead are shared
#' with `sas7bdat_read()`. Arrow is needed only for this conversion function.
#'
#' Each decoded batch becomes a Parquet row group, with at most `chunk_rows`
#' rows. An explicit `chunk_bytes` can produce smaller groups; the default
#' `NULL` lets the row limit control batch sizes. Native output batches become
#' eligible for release after each write. Explicit garbage collection runs after
#' cumulative native export-buffer capacity reaches 256 MiB, then resets the
#' counter to zero. Automatic R collection does not reduce this counter. Any
#' remaining count triggers collection on exit. This is a collection trigger,
#' not a limit on total process memory.
#'
#' With `dates = TRUE`, recognized SAS dates become Parquet dates (days since
#' 1970-01-01), and datetimes become UTC timestamps rounded to the nearest
#' microsecond. Fractional dates and out-of-range temporal values cause an
#' error. SAS times remain double seconds, preserving negative times, values
#' beyond 24 hours, and fractional seconds. R metadata restores their `hms`
#' class and `HH:MM:SS` display when read with `arrow::read_parquet()` or
#' converted from an Arrow table to an R data frame. With `dates = FALSE`, all numeric
#' values retain their original SAS units and double precision, including
#' sub-microsecond datetime values.
#'
#' File metadata retains `sas.table_name`, `sas.label`, and `sas.encoding`.
#' Each field retains `sas.label`, `sas.format`, `sas.type`, `sas.units`, and
#' `sas.missing_tags`; tag fields identify their source in `sas.missing_for`.
#' R metadata also restores column `label` and `format.sas` attributes and the
#' file label on import. Other Parquet clients see times as double seconds.
#' Inspect the schema metadata with
#' `arrow::read_parquet(output, as_data_frame = FALSE)$schema`.
#'
#' Conversion writes a temporary file in the output directory and publishes
#' it only after reading and writing finish successfully. Errors and interrupts
#' close the reader and remove the incomplete temporary output. Empty SAS files
#' produce a valid empty Parquet file with the selected schema.
#' @export
#' @examples
#' if (requireNamespace("arrow", quietly = TRUE) &&
#'     utils::packageVersion("arrow") >= "18.1.0" && arrow::arrow_with_parquet()) {
#'   path <- system.file("examples", "example_rle.sas7bdat",
#'                       package = "anotherSAS7bdat")
#'   output <- tempfile(fileext = ".parquet")
#'   sas7bdat_to_parquet(path, output)
#'   data <- arrow::read_parquet(output)
#'   unlink(output)
#' }
sas7bdat_to_parquet <- function(path, output, chunk_rows = 100000L,
                               chunk_bytes = NULL, columns = NULL,
                               encoding = NULL, dates = TRUE,
                               compression = "snappy", missing_tags = FALSE,
                               progress = interactive(), use_dictionary = TRUE,
                               dictionary_encoding = NULL) {
  if (!requireNamespace("arrow", quietly = TRUE)) {
    stop("Install the optional arrow package (>= 18.1.0) to convert to Parquet.",
         call. = FALSE)
  }
  if (utils::packageVersion("arrow") < "18.1.0") {
    stop("Update the arrow package to version 18.1.0 or later to convert to Parquet.",
         call. = FALSE)
  }
  if (!arrow::arrow_with_parquet()) {
    stop(paste0("The arrow package must be installed with Parquet support. ",
                "See https://arrow.apache.org/docs/r/articles/install.html."),
         call. = FALSE)
  }
  scalar_string(output, "output")
  scalar_string(compression, "compression")
  if (!is.logical(missing_tags) || length(missing_tags) != 1L || is.na(missing_tags)) {
    stop("`missing_tags` must be TRUE or FALSE.", call. = FALSE)
  }
  if (!is.logical(progress) || length(progress) != 1L || is.na(progress)) {
    stop("`progress` must be TRUE or FALSE.", call. = FALSE)
  }
  validate_parquet_dictionary(use_dictionary, dictionary_encoding)
  directory <- normalizePath(dirname(output), winslash = "/", mustWork = TRUE)
  output <- file.path(directory, basename(output))
  if (file.exists(output)) stop("`output` already exists.", call. = FALSE)

  reader <- sas7bdat_open(path, chunk_rows, chunk_bytes, columns, encoding, dates)
  temporary <- tempfile(".sas-parquet-", tmpdir = directory)
  writer <- sink <- progress_bar <- NULL
  on.exit({
    sas7bdat_close(reader)
    if (!is.null(writer)) try(writer$Close(), silent = TRUE)
    if (!is.null(sink)) try(sink$close(), silent = TRUE)
    unlink(temporary)
    if (!is.null(progress_bar)) close(progress_bar)
    # Also drop any batch left by an interrupted or failed write. The cumulative
    # counter remains available after closing the reader.
    batch <- exported <- writer <- sink <- NULL
    parquet_collect(reader, threshold = 1)
  }, add = TRUE)

  info <- sas7bdat_info(reader)
  fields <- info$columns$name
  numeric <- info$columns$type == "double"
  tags <- rep("", length(fields))
  if (missing_tags && any(numeric)) {
    names <- make.unique(c(fields, paste0(fields[numeric], "__sas_missing")))
    tags[numeric] <- names[-seq_along(fields)]
  }
  schema <- arrow::Schema$import_from_c(native_arrow_schema(reader$ptr, dates, tags))
  schema <- parquet_r_metadata(schema, dates, info$columns)
  dictionary_settings <- parquet_dictionary_settings(
    schema$names, info$columns, dates, use_dictionary, dictionary_encoding
  )
  properties <- arrow::ParquetWriterProperties$create(
    schema$names, version = "2.6", compression = compression,
    use_dictionary = dictionary_settings
  )
  sink <- arrow::FileOutputStream$create(temporary)
  writer <- arrow::ParquetFileWriter$create(schema, sink, properties = properties)
  if (progress) progress_bar <- utils::txtProgressBar(min = 0, max = 1, style = 3)
  rows <- chunks <- 0
  repeat {
    exported <- native_arrow_next(reader$ptr, reader$chunk_rows, dates, tags)
    if (is.null(exported)) break
    batch <- arrow::RecordBatch$import_from_c(exported$array, exported$schema)
    writer$WriteBatch(batch, chunk_size = reader$chunk_rows)
    rows <- rows + batch$num_rows
    chunks <- chunks + 1
    if (!is.null(progress_bar)) {
      utils::setTxtProgressBar(progress_bar, min(rows / max(1, info$rows_total), 0.99))
    }
    rm(batch, exported)
    # Count every exported buffer allocation since the last explicit collection,
    # even if automatic R collection has already released its buffers.
    parquet_collect(reader)
  }
  if (rows == 0) {
    # Older Arrow readers cannot read a file with zero row groups. An empty
    # native table preserves the schema without constructing R data columns.
    writer$WriteTable(arrow::Table$create(schema = schema),
                      chunk_size = reader$chunk_rows)
  }
  writer$Close()
  writer <- NULL
  sink$close()
  sink <- NULL
  sas7bdat_close(reader)
  if (file.exists(output) || !file.rename(temporary, output)) {
    stop("Could not publish the completed Parquet file at `output`.", call. = FALSE)
  }
  if (!is.null(progress_bar)) utils::setTxtProgressBar(progress_bar, 1)
  mapping <- tags[nzchar(tags)]
  names(mapping) <- fields[nzchar(tags)]
  invisible(list(path = output, rows = rows, chunks = chunks, completed = TRUE,
                 missing_tag_columns = mapping))
}

# Validate settings that do not depend on the output schema before opening SAS.
validate_parquet_dictionary <- function(use_dictionary, dictionary_encoding) {
  is_flag <- function(x) {
    is.vector(x, mode = "logical") && length(x) == 1L && !is.na(x)
  }
  valid_names <- function(x) {
    !length(x) || (!is.null(names(x)) && !anyNA(names(x)) &&
      all(nzchar(names(x))) && !anyDuplicated(names(x)))
  }
  if (!is_flag(use_dictionary)) {
    stop("`use_dictionary` must be TRUE or FALSE.", call. = FALSE)
  }
  if (is.null(dictionary_encoding)) return(invisible(NULL))
  if (!is.vector(dictionary_encoding, mode = "list") ||
      !valid_names(dictionary_encoding)) {
    stop("`dictionary_encoding` must be NULL or a uniquely named list.", call. = FALSE)
  }
  types <- c("numeric", "character", "date", "datetime", "time")
  unknown <- setdiff(names(dictionary_encoding), c(types, "columns"))
  if (length(unknown)) {
    stop(sprintf("Unknown `dictionary_encoding` settings: %s.",
                 paste(unknown, collapse = ", ")), call. = FALSE)
  }
  for (type in intersect(names(dictionary_encoding), types)) {
    if (!is_flag(dictionary_encoding[[type]])) {
      stop(sprintf("`dictionary_encoding$%s` must be TRUE or FALSE.", type),
           call. = FALSE)
    }
  }
  if ("columns" %in% names(dictionary_encoding)) {
    columns <- dictionary_encoding[["columns"]]
    if (!is.vector(columns, mode = "logical") || anyNA(columns) ||
        !valid_names(columns)) {
      stop(paste0("`dictionary_encoding$columns` must be a uniquely named ",
                  "logical vector without missing values."), call. = FALSE)
    }
  }
  invisible(NULL)
}

# Resolve once in output-schema order. Arrow treats a one-element vector as
# a global setting and disables unspecified columns for multi-element vectors.
# Supply a complete positional vector for overrides, not a partial named vector.
parquet_dictionary_settings <- function(field_names, source_columns, dates,
                                        use_dictionary, dictionary_encoding) {
  if (!length(dictionary_encoding)) return(unname(use_dictionary))
  overrides <- parquet_dictionary_columns(
    field_names, source_columns$name, dictionary_encoding[["columns"]]
  )
  if (!length(field_names)) return(unname(use_dictionary))

  types <- rep("character", nrow(source_columns))
  numeric <- which(source_columns$type == "double")
  types[numeric] <- "numeric"
  if (dates) {
    types[numeric] <- vapply(source_columns$format[numeric], sas_date_kind, character(1))
  }
  types <- types[match(field_names, source_columns$name)]
  # The generated missing-tag fields are strings and have no source column.
  types[is.na(types)] <- "character"

  settings <- rep(unname(use_dictionary), length(field_names))
  for (type in setdiff(names(dictionary_encoding), "columns")) {
    settings[types == type] <- unname(dictionary_encoding[[type]])
  }
  selected <- !is.na(overrides)
  settings[selected] <- overrides[selected]
  settings
}

# Resolve positions and ranges against selected SAS input columns, excluding
# generated fields. Map the selected input names onto the actual writer schema.
parquet_dictionary_columns <- function(field_names, input_names, columns) {
  overrides <- rep(NA, length(field_names))
  for (i in seq_along(columns)) {
    selector <- names(columns)[i]
    positions <- match(selector, field_names)
    if (is.na(positions)) {
      if (grepl("^[0-9]+(:[0-9]+)?$", selector)) {
        ends <- as.numeric(strsplit(selector, ":", fixed = TRUE)[[1L]])
        if (any(!is.finite(ends) | ends < 1 | ends > length(input_names))) {
          stop(sprintf("Out-of-range `dictionary_encoding$columns` selector: %s.",
                       selector), call. = FALSE)
        }
        selected <- seq.int(ends[1L], ends[length(ends)])
      } else {
        ends <- strsplit(selector, ":", fixed = TRUE)[[1L]]
        selected <- NA_integer_
        if (length(ends) == 2L && all(nzchar(ends)) &&
            !endsWith(selector, ":")) {
          selected <- match(ends, input_names)
          if (!anyNA(selected)) selected <- seq.int(selected[1L], selected[2L])
        }
        if (anyNA(selected)) {
          stop(sprintf("Unknown `dictionary_encoding$columns` selector: %s.",
                       selector), call. = FALSE)
        }
      }
      positions <- match(input_names[selected], field_names)
    }
    value <- columns[[i]]
    if (any(!is.na(overrides[positions]) & overrides[positions] != value)) {
      stop(sprintf("Conflicting `dictionary_encoding$columns` selector: %s.",
                   selector), call. = FALSE)
    }
    overrides[positions] <- value
  }
  overrides
}

# Collect after 256 MiB of cumulative export capacity, then start a new interval.
# Automatic R collection and Arrow buffer release do not reset the counter.
parquet_collect <- function(reader, threshold = 256 * 1024^2) {
  if (native_arrow_allocated_bytes(reader$ptr) >= threshold) {
    invisible(gc(verbose = FALSE))
    invisible(native_arrow_allocated_bytes(reader$ptr, reset = TRUE))
  }
}

# Attach column attributes once to the writer schema. Only schema metadata is
# constructed in R; all dataset values continue through the native batch path.
parquet_r_metadata <- function(schema, dates, source_columns) {
  # Field$metadata was added in Arrow 25. Build R attributes from the reader's
  # metadata so earlier supported Arrow versions retain labels and hms times.
  columns <- lapply(schema$names, function(name) {
    index <- match(name, source_columns$name)
    if (is.na(index)) return(NULL) # Extra SAS missing-tag columns.
    column <- source_columns[index, , drop = FALSE]
    attributes <- list()
    if (nzchar(column$label)) {
      attributes$label <- column$label
    }
    if (nzchar(column$format)) {
      attributes$format.sas <- column$format
    }
    if (dates && column$type == "double" && sas_date_kind(column$format) == "time") {
      attributes$class <- c("hms", "difftime")
      attributes$units <- "secs"
    }
    if (length(attributes)) list(attributes = attributes) else NULL
  })
  names(columns) <- schema$names
  metadata <- schema$metadata
  metadata$r <- list(columns = columns)
  if (nzchar(metadata[["sas.label"]])) {
    metadata$r$attributes <- list(label = metadata[["sas.label"]])
  }
  schema$WithMetadata(metadata)
}
