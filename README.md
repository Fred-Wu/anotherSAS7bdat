# anotherSAS7bdat

[![CRAN version](https://www.r-pkg.org/badges/version/anotherSAS7bdat)](https://cran.r-project.org/package=anotherSAS7bdat)
[![R-universe version](https://fred-wu.r-universe.dev/badges/anotherSAS7bdat)](https://fred-wu.r-universe.dev/anotherSAS7bdat)
[![CRAN downloads](https://cranlogs.r-pkg.org/badges/grand-total/anotherSAS7bdat)](https://cran.r-project.org/package=anotherSAS7bdat)
[![R-CMD-check](https://github.com/Fred-Wu/anotherSAS7bdat/actions/workflows/R-CMD-check.yaml/badge.svg)](https://github.com/Fred-Wu/anotherSAS7bdat/actions/workflows/R-CMD-check.yaml)

## Overview

anotherSAS7bdat reads SAS `.sas7bdat` files into R in configurable chunks using
the [ReadStat](https://github.com/WizardMac/ReadStat) C library by
[Evan Miller](https://www.evanmiller.org/). Each file is opened once, and reading
continues between chunks without restarting the parser. Each chunk is an R
data frame.

It also converts SAS files directly to one Parquet file with
`sas7bdat_to_parquet()`. Decoded values stay in native buffers and pass through
the Arrow C Data Interface to the optional **arrow** package, without
constructing intermediate R data frames or collecting the whole dataset.

## Installation

Install the released version from [CRAN](https://CRAN.R-project.org/package=anotherSAS7bdat):

```r
install.packages("anotherSAS7bdat")
```

Install a development build from
[R-universe](https://fred-wu.r-universe.dev/anotherSAS7bdat), built from this
repository:

```r
install.packages(
  "anotherSAS7bdat",
  repos = c("https://fred-wu.r-universe.dev", "https://cloud.r-project.org")
)
```

Or install the development version directly from GitHub:

```r
# install.packages("remotes")
remotes::install_github("Fred-Wu/anotherSAS7bdat")
```

Source installation requires Rtools on Windows, or C++ build tools on macOS
and Linux.

For SAS-to-Parquet conversion, also install **arrow** (version 18.1.0 or later,
with Parquet support enabled):

```r
install.packages("arrow")
```

## Usage

The package includes three example files generated with SAS 9.4:

- `example_uncompressed.sas7bdat`: uncompressed.
- `example_rle.sas7bdat`: RLE compression (`COMPRESS=CHAR`).
- `example_rdc.sas7bdat`: RDC compression (`COMPRESS=BINARY`).

Each contains the same 120 rows with numeric values, Unicode text, dates,
times, datetimes, column labels, and ordinary and special missing values.
Use any of these filenames in `system.file()` below. SAS is not needed to
read the bundled files.

### Reading into R

Both examples below read the entire file into `sas_data`, an R data frame.
The complete dataset and temporary chunks must fit in memory.

For faster binding of many chunks, use
[`data.table::rbindlist()`](https://rdatatable.gitlab.io/data.table/reference/rbindlist.html)
from the optional **data.table** package in place of `do.call(rbind, chunks)`.
It returns a `data.table`, which also inherits from `data.frame`.

Using `sas7bdat_read()`:

```r
library(anotherSAS7bdat)

path <- system.file("examples", "example_uncompressed.sas7bdat",
                    package = "anotherSAS7bdat")
chunks <- list()

sas7bdat_read(
  path,
  chunk_rows = 25,
  callback = function(data) {
    chunks[[length(chunks) + 1L]] <<- data
  }
)

sas_data <- do.call(rbind, chunks)
# Faster alternative with data.table installed:
# sas_data <- data.table::rbindlist(chunks, use.names = TRUE)
rm(chunks)
```

The callback stores each data frame in `chunks`; `rbind` combines them into
`sas_data`. The file closes automatically.

Using `sas7bdat_open()` and `sas7bdat_read_chunk()`:

```r
library(anotherSAS7bdat)

path <- system.file("examples", "example_rle.sas7bdat",
                    package = "anotherSAS7bdat")
reader <- sas7bdat_open(path, chunk_rows = 25)
chunks <- list()

repeat {
  data <- sas7bdat_read_chunk(reader)
  if (is.null(data)) break
  chunks[[length(chunks) + 1L]] <- data
}

sas7bdat_close(reader)

sas_data <- do.call(rbind, chunks)
# Faster alternative with data.table installed:
# sas_data <- data.table::rbindlist(chunks, use.names = TRUE)
rm(chunks)
```

The loop reads until `NULL` signals the end of the file, then closes the reader.
Use `sas7bdat_info(reader)` to inspect its current status and reading information.

See `?sas7bdat_read` for the reader functions and their settings.

#### Recommended SAS-to-R settings

For reading a whole file into R with version 0.1.0, start with
`chunk_rows = 100000L` and `chunk_bytes = "8 MiB"`. Use
`data.table::rbindlist(chunks, use.names = TRUE)` to combine the chunks.
This had the lowest median read-and-bind time among the tested 0.1.0
settings for both numeric-only and mixed numeric/text data in the
[benchmarks below](#benchmarks). Tune these settings using representative
files for your workload.

### Converting SAS to Parquet

`sas7bdat_to_parquet()` streams batches into one Parquet file. `chunk_rows`
limits rows per batch; an optional `chunk_bytes` sets an approximate decoded
byte target. The output directory must exist, and existing files are never
overwritten. The completed file is published only after conversion succeeds.

```r
library(anotherSAS7bdat)

path <- system.file("examples", "example_rle.sas7bdat",
                    package = "anotherSAS7bdat")
output <- tempfile(fileext = ".parquet")

result <- sas7bdat_to_parquet(
  path,
  output,
  chunk_rows = 100000L,
  chunk_bytes = "16 MiB",
  compression = "snappy",
  progress = FALSE
)

result$rows       # 120
result$completed  # TRUE

# Read back the small example file.
sas_data <- arrow::read_parquet(output)
head(sas_data)
unlink(output)
```

Reading back with `arrow::read_parquet()` collects the output into R. For large
output files, use `arrow::open_dataset(output)` to query the file without
collecting the entire dataset.

Recognized SAS dates and datetimes are converted by default; SAS times retain
double seconds and are restored as `hms` when read into R with arrow. Column
labels and SAS formats are retained in metadata. Set `dates = FALSE` to keep
the original SAS numeric units. Ordinary and special numeric missing values
become Parquet nulls; set `missing_tags = TRUE` to retain special codes in
additional `<name>__sas_missing` columns.

Set `progress = TRUE` to show a progress bar; it is enabled by default in
interactive R sessions. See `?sas7bdat_to_parquet` for all conversion settings
and metadata details.

#### Recommended Parquet settings

Start with `chunk_rows = 100000L`, `chunk_bytes = "16 MiB"`, and
`compression = "snappy"`, as in the example above. In the
[0.1.0 benchmark below](#benchmarks), `16 MiB` had the lowest median
conversion time among the tested settings: 7.02 seconds for numeric-only
data and 5.61 seconds for mixed numeric/text data. Benchmark representative
files to tune this for your workload.

`chunk_bytes` is an approximate decoded size target per batch. It can reduce
the rows in each Parquet row group below `chunk_rows`; it does not cap total
process memory. Keep `dates = TRUE` for recognised SAS date and datetime
conversion. Set `missing_tags = TRUE` only when you need the extra columns
that preserve SAS special missing codes.

## Benchmarks

**Benchmark date: 5 December 2026.**

Run on Windows 11, an Intel Core i7-1370P with
32 GB RAM, R 4.6.1, Arrow 25.0.1, and data.table 1.18.6.1. The official CRAN
release of anotherSAS7bdat 0.0.9, the 0.1.0 release candidate, and haven 2.6.0
(the latest CRAN release at the time) were installed from source using GCC
14.2.0.

Both synthetic SAS files were uncompressed, generated with
`haven::write_sas()`, and contained 1,000,000 rows and 92 columns:

- **Numeric:** 92 numeric columns, including missing values.
- **Numeric and text:** 80 numeric columns and 12 repeated UTF-8 text columns.

Tables show **median elapsed seconds (minimum-maximum)** over five runs per
case. Each run used a fresh R process and one untimed warm-up; case order
was randomised within each repetition. Timings include the complete public
API call and its normal garbage collection. Process startup, warm-up, input
generation, checks, and output deletion are excluded.

### SAS to Parquet: 0.0.9 versus 0.1.0

Both versions used `sas7bdat_to_parquet()` with `chunk_rows = 100000L`,
`compression = "snappy"`, `dates = TRUE`, `missing_tags = FALSE`, and
`progress = FALSE`. Each call converted all rows and columns into one
Parquet file.

| Data | `chunk_bytes` | v0.0.9 (s) | v0.1.0 (s) |
| --- | --- | ---: | ---: |
| Numeric | `NULL` | 9.06 (8.74-14.93) | 8.52 (8.22-8.78) |
| Numeric | `"8 MiB"` | 12.83 (12.61-23.77) | 10.29 (9.86-14.75) |
| Numeric | `"16 MiB"` | 9.11 (8.19-14.16) | 7.02 (6.72-7.22) |
| Numeric | `"64 MiB"` | 10.31 (9.46-15.93) | 9.40 (9.08-22.28) |
| Numeric and text | `NULL` | 8.37 (7.70-9.32) | 7.98 (7.28-8.25) |
| Numeric and text | `"8 MiB"` | 15.13 (13.68-18.98) | 6.40 (6.04-7.78) |
| Numeric and text | `"16 MiB"` | 9.49 (9.02-16.03) | 5.61 (5.14-7.28) |
| Numeric and text | `"64 MiB"` | 9.53 (8.82-22.71) | 8.34 (7.54-11.66) |

### SAS to R: 0.0.9 versus 0.1.0

Inputs were regenerated using the same recipe and haven 2.6.0.
Both versions used `sas7bdat_read()` with
`chunk_rows = 100000L` and `dates = TRUE`. Each timed call read every row
and column, collected all chunks, and combined them with
`data.table::rbindlist(use.names = TRUE)` into one data.table.

| Data | `chunk_bytes` | v0.0.9 (s) | v0.1.0 (s) |
| --- | --- | ---: | ---: |
| Numeric | `NULL` | 2.12 (1.82-2.40) | 1.85 (1.68-1.92) |
| Numeric | `"8 MiB"` | 1.69 (1.58-2.03) | 1.55 (1.44-1.77) |
| Numeric | `"16 MiB"` | 1.80 (1.65-2.60) | 1.70 (1.63-2.48) |
| Numeric | `"64 MiB"` | 2.11 (1.81-2.25) | 1.92 (1.83-2.81) |
| Numeric and text | `NULL` | 3.18 (2.62-3.73) | 2.80 (2.64-3.37) |
| Numeric and text | `"8 MiB"` | 2.40 (2.22-2.67) | 2.42 (2.24-2.53) |
| Numeric and text | `"16 MiB"` | 2.33 (2.23-3.13) | 2.52 (2.25-2.62) |
| Numeric and text | `"64 MiB"` | 2.66 (2.49-3.00) | 2.96 (2.42-3.16) |

Version 0.1.0 had lower medians for all numeric-only settings and for mixed
data with `chunk_bytes = NULL`. Mixed-data medians were higher with the
three byte targets; the ranges overlap across versions.

### SAS to R: 0.1.0 versus haven

Both readers loaded every row and column into R. For anotherSAS7bdat 0.1.0,
timing includes `sas7bdat_read()` with `chunk_rows = 100000L` and
`dates = TRUE`, collecting all chunks, and combining them with
`data.table::rbindlist(use.names = TRUE)`. For haven, timing includes one
`haven::read_sas(progress = FALSE)` call; haven has no equivalent chunk-size
setting. The resulting objects are a data.table and a tibble, respectively.

| Reader | `chunk_bytes` | Numeric (s) | Numeric and text (s) |
| --- | --- | ---: | ---: |
| anotherSAS7bdat 0.1.0 | `NULL` | 2.20 (1.78-3.08) | 3.31 (2.44-3.68) |
| anotherSAS7bdat 0.1.0 | `"8 MiB"` | 1.52 (1.45-1.67) | 2.21 (2.15-4.19) |
| anotherSAS7bdat 0.1.0 | `"16 MiB"` | 1.70 (1.56-3.42) | 2.25 (2.11-2.60) |
| anotherSAS7bdat 0.1.0 | `"64 MiB"` | 1.89 (1.78-2.55) | 2.42 (2.34-2.82) |
| haven 2.6.0 | Whole file | 5.37 (5.25-7.06) | 7.61 (7.03-8.88) |

These results cover two synthetic datasets without SAS date or datetime
formats. Compressed SAS input and other Parquet codecs were not compared.
All five measurements are retained, including slower runs; performance
depends on the data, hardware, and system load. See
[`tools/benchmark-release.R`](tools/benchmark-release.R) for the benchmark
script and settings.

## Development Note

This package was developed with assistance from GPT models using OpenAI's
Codex. The overall feature design and logic decisions are mine; GPT models
were used to generate and iterate on the implementation.
