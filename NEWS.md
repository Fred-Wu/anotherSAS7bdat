# Unreleased

## Added

* Added `sas7bdat_read_all()` to construct final R vectors directly from
  bounded native batches without allocating or binding intermediate R chunks.

## Changed

* Locally modified ReadStat to skip character encoding conversion for empty
  SAS observation cells after trimming padding, leaving generic metadata
  conversion unchanged and preserving empty-string values in both
  SAS-to-R and SAS-to-Parquet reads. Use the existing zero-trimmed-length
  decision to skip redundant value callbacks except for the last selected
  mapped source column, even if decoded column names collide; reconstruct
  empty offsets in bulk without storing per-cell
  terminators, and copy contiguous Arrow text payloads once per slice.
  R character-vector construction leaves preinitialized empty strings
  untouched and bypasses entirely empty slices. Numeric missing values
  and chunk-size accounting retain their existing behavior.
* Reuse ReadStat scratch capacity across observations and pass converted
  string lengths to the adapter instead of recomputing them there.
* For all R read interfaces, store only populated character positions and offsets in sparse
  batches, falling back to dense offsets when more than half the sampled
  rows are populated. Skip empty blocks in dense buffers and check interrupts
  outside the individual string-construction loop.

# anotherSAS7bdat 0.1.0

## Added

* Added `use_dictionary` and `dictionary_encoding` to `sas7bdat_to_parquet()`
  to configure Parquet dictionary encoding for all columns, by type, or by
  column using `cols`. Column selectors accept names, positions and inclusive
  ranges.

## Changed

* Updated bundled ReadStat. See the
  [ReadStat changelog](https://github.com/WizardMac/ReadStat/blob/dev/NEWS)
  for upstream changes.

* Locally modified ReadStat's `readstat_sas7bdat_read.c`
  to search later pages, including AMD pages, only when a required text
  block is missing.
  `sas7bdat_open()` now stops its initial metadata scan at the first page
  containing observations. Previously, it continued through pages containing
  both metadata and observations and searched backwards from the end of the
  file for additional text metadata, even when the required column names,
  labels, and formats were already available. This reduces the delay before
  `sas7bdat_read()` delivers its first chunk or `sas7bdat_to_parquet()` starts
  converting data (#14).

  Corruption in later pages may now be reported during reading. Opening a
  file does not validate unread or unused metadata.

* `sas7bdat_to_parquet()` now triggers garbage collection after at least
  256 MiB of native Arrow export-buffer capacity has been allocated across
  batches. The threshold is checked after each batch is written, replacing
  collection after every batch and reducing overhead for small batches (#13).

## Fixed

* Fixed a package test failure with newer haven versions, which attach
  `haven_meta` metadata to columns returned by `haven::read_sas()`. The
  missing-value byte comparison now strips attributes from both vectors
  before calling `writeBin()`, avoiding "can only write vector objects"
  (@hadley, #4, #15).

* Improved error handling and cleanup when SAS text metadata is too large
  or memory allocation fails.

# anotherSAS7bdat 0.0.9

* Fixed date and datetime conversion on macOS so missing values and SAS
  special missing codes are preserved exactly.
* Fixed file-reading errors that appeared as "C++ exception (unknown reason)"
  on some systems. These errors now show the underlying problem.
* Fixed missing column labels, SAS formats, and time display when reading
  converted Parquet files into R with Arrow versions earlier than 25.
* Fixed conversion of empty SAS files so the resulting Parquet files can be
  read by Arrow 18.1.0 as well as newer versions.
* Parquet conversion now requires Arrow 18.1.0 or later with Parquet support.
  If either requirement is missing, conversion stops with a clear message
  before opening files. Reading SAS files into R does not require Arrow.
* The minimum required versions are now Rcpp 1.0.14 and hms 0.5.0. Running
  the package tests requires testthat 3.3.0; tests that use haven require
  haven 2.5.5. R 4.1.0 remains the minimum supported R version.
