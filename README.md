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

To read the entire file directly into an ordinary R data frame without
constructing and combining intermediate R chunks, use:

```r
path <- system.file("examples", "example_uncompressed.sas7bdat",
                    package = "anotherSAS7bdat")
sas_data <- sas7bdat_read_all(path, chunk_rows = 100000L)
```

The native decoder still reads in bounded batches, but the complete R data
frame must fit in memory. The callback and manual reader interfaces use the
same optimized decoder and R column construction, without allocating the
full data frame. Use them to read part of a file, stop early, or process
datasets larger than available RAM. The examples below retain temporary
chunks only to illustrate how to combine them.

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

### Dictionary encoding

Dictionary encoding stores repeated values as integer codes that refer to a
dictionary of the original values. This can reduce Parquet file size for
columns such as `sex` or `age_group`. For mostly unique values, building the
dictionary can increase conversion time and file size.

`use_dictionary = TRUE` (default) enables dictionary encoding for all columns;
`FALSE` disables it. Use `dictionary_encoding` to change that setting for
specific types or columns.

<table>
<tr>
<th>Disable selected types</th>
<th>Enable selected columns</th>
</tr>
<tr>
<td valign="top">

```r
sas7bdat_to_parquet(
  ...,
  use_dictionary = TRUE,
  dictionary_encoding = list(
    numeric = FALSE,
    datetime = FALSE,
    time = FALSE
  )
)
```

</td>
<td valign="top">

```r
sas7bdat_to_parquet(
  ...,
  use_dictionary = FALSE,
  dictionary_encoding = list(
    cols = c(
      sex = TRUE,
      age_group = TRUE,
      region_code = TRUE
    )
  )
)
```

</td>
</tr>
</table>

Type settings are `numeric`, `character`, `date`, `datetime`, and `time`.
`cols` accepts names, positions (`"4"`) and inclusive ranges (`"1:3"` or
`"id:age_group"`). See `?sas7bdat_to_parquet` for details.

## Benchmarks

- **SAS to Parquet:** `chunk_rows = 100000L`, `chunk_bytes = NULL`,
  `dates = TRUE`, `compression = "snappy"`, `missing_tags = FALSE`,
  `progress = FALSE`; dictionary encoding enabled for all columns (default).
- **SAS to R:** `chunk_rows = 100000L`, `chunk_bytes = NULL`, `dates = TRUE`;
  `sas7bdat_read()` chunks retained and combined with `data.table::rbindlist()`,
  including conversion to a data frame. `sas7bdat_read_all()` returns the
  complete data frame directly.
- **haven:** `haven::read_sas(path, progress = FALSE)`.

**Benchmark date: 8 December 2026.**[^benchmark-system]

Two synthetic, uncompressed `.sas7bdat` files generated with
`haven::write_sas()` each contain 1,000,000 rows.

**Dense (92 columns):**

- Two unique hashed text IDs.
- Six dates and six datetimes.
- 54 numeric values, including age, measurements, counts and amounts.
- 12 numeric groupings, including `age_group` (1-5), `region_code` (1-20),
  and `risk_group` (0.5, 1, 1.5).
- 12 text categories, including `sex` (Male/Female), `visit_type`, and `site`.

Numeric and temporal columns each contain 1% missing values.
Text columns are populated.

**Mixed dense/sparse (292 columns):** the same 92 columns, unchanged, plus
200 diagnosis-code columns in four groups of 50. The first two columns in
each group are 98% populated; the other 48 are 5% populated. Empty cells
contain `""`, not `NA`. Across the 200 added columns, 91.28% of cells are empty.

Tables show **median elapsed seconds (min - max)** over three runs per case.
Each run uses a fresh R process and one untimed warm-up.
SAS-to-R timings include constructing the complete result; `sas7bdat_read()`
timings include combining the chunks. Normal garbage collection is included.
Startup, warm-up, pre-run garbage collection, data generation, validation
and output deletion are excluded. Haven was measured separately after the
package comparisons using regenerated data with identical column values and types.
All 36 measured outputs passed column-value hash and type validation.

### SAS to Parquet

Direct conversion with `sas7bdat_to_parquet()`:

| Version | Dense: 92 columns (s) | Mixed: 292 columns (s) |
| --- | ---: | ---: |
| 0.0.9 | 3.60 (3.55-4.11) | 8.61 (8.23-8.75) |
| 0.1.1 | 3.25 (3.23-3.38) | 7.38 (7.22-8.57) |

### SAS to R

| Version / reader | Dense: 92 columns (s) | Mixed: 292 columns (s) |
| --- | ---: | ---: |
| 0.0.9 `sas7bdat_read()` + combine | 3.31 (3.31-3.78) | 10.22 (10.16-10.89) |
| 0.1.1 `sas7bdat_read()` + combine | 3.30 (3.26-3.92) | 7.08 (6.47-7.12) |
| 0.1.1 `sas7bdat_read_all()` | 2.06 (2.03-2.13) | 5.23 (5.20-5.39) |
| haven 2.6.0 `read_sas()` | 13.50 (13.18-19.82) | 72.27 (67.73-102.34) |

## Development Note

This package was developed with assistance from GPT models using OpenAI's
Codex. The overall feature design and logic decisions are mine; GPT models
were used to generate and iterate on the implementation.

[^benchmark-system]: Benchmark system:

    - Windows 11; Intel Core i7-1370P; 32 GB RAM.
    - R 4.6.1; GCC 14.2.0.
    - anotherSAS7bdat 0.0.9 (official CRAN source) and the 0.1.1
      implementation at commit `f07d264`, both installed from source.
    - haven 2.6.0, Arrow 25.0.1, and data.table 1.18.6.1.
