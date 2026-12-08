# anotherSAS7bdat 0.1.1 (Unreleased)

## Added

* Added `sas7bdat_read_all()` to construct final R vectors directly from bounded native batches without allocating or binding intermediate R chunks.
* Added `use_dictionary` and `dictionary_encoding` to `sas7bdat_to_parquet()` to configure Parquet dictionary encoding for all columns, by type, or by column using `cols`. Column selectors accept names, positions and inclusive ranges.

## Changed

* Updated bundled ReadStat. See the [ReadStat changelog](https://github.com/WizardMac/ReadStat/blob/dev/NEWS) for upstream changes.

* Locally modified ReadStat's metadata scan so `sas7bdat_open()` stops at the first page containing observations. Later pages, including AMD pages, are searched only when a required text block is missing. This reduces the delay before reading or Parquet conversion begins.

  Corruption in later pages may now be reported during reading. Opening a file does not validate unread or unused metadata.

* Locally modified ReadStat to skip character encoding conversion for empty SAS observation cells after trimming padding. Generic metadata conversion is unchanged, and empty strings are preserved in SAS-to-R and SAS-to-Parquet reads.

* Locally modified ReadStat to skip redundant empty-string callbacks while retaining the final selected source column's callback for row completion, including when decoded column names collide. Numeric missing values and chunk-size accounting retain their existing behaviour.

* Reuse ReadStat scratch-buffer capacity across observations, growing it only when necessary and retaining ownership if allocation fails.

* Pass converted string lengths from ReadStat to the adapter instead of recomputing them there, preserving the original first-NUL semantics.

* Store decoded character values without per-cell terminators and reconstruct offsets for omitted empty cells in bulk.

* For all R read interfaces, store only populated character positions and offsets in sparse batches, falling back to dense offsets when more than half the sampled rows are populated.

* Leave preinitialised empty R strings untouched and skip empty slices and blocks during character-vector construction. Check interrupts outside the individual string-construction loop.

* Copy contiguous Arrow text payloads once per slice rather than per cell.

* `sas7bdat_to_parquet()` now triggers garbage collection after at least 256 MiB of native Arrow export-buffer capacity has been allocated across batches. The threshold is checked after each batch is written, replacing collection after every batch and reducing overhead for small batches.

## Fixed

* Improved error handling and cleanup when SAS text metadata is too large or memory allocation fails.

* Fixed a package test failure with newer haven versions, which attach `haven_meta` metadata to columns returned by `haven::read_sas()`. The missing-value byte comparison now strips attributes from both vectors before calling `writeBin()`, avoiding "can only write vector objects" (@hadley, #4, #15).

# anotherSAS7bdat 0.0.9

* Fixed date and datetime conversion on macOS so missing values and SAS special missing codes are preserved exactly.
* Fixed file-reading errors that appeared as "C++ exception (unknown reason)" on some systems. These errors now show the underlying problem.
* Fixed missing column labels, SAS formats, and time display when reading converted Parquet files into R with Arrow versions earlier than 25.
* Fixed conversion of empty SAS files so the resulting Parquet files can be read by Arrow 18.1.0 as well as newer versions.
* Parquet conversion now requires Arrow 18.1.0 or later with Parquet support. If either requirement is missing, conversion stops with a clear message before opening files. Reading SAS files into R does not require Arrow.
* The minimum required versions are now Rcpp 1.0.14 and hms 0.5.0. Running the package tests requires testthat 3.3.0; tests that use haven require haven 2.5.5. R 4.1.0 remains the minimum supported R version.
