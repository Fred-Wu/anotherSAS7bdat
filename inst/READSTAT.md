ReadStat SAS reader sources in src/readstat/ are bundled from:

https://github.com/WizardMac/ReadStat
Commit: 0fc1b47a6728ad9f195f535bf9192e0da20e6895
Retrieved: 2026-12-05

The MIT license is reproduced in LICENSE.ReadStat. Only the SAS7BDAT reader
and required common sources are compiled. The common SAS source references
writer utilities, so readstat_writer.c is also included; no write API is exposed.
RDC decompression now resides in upstream sas/readstat_sas_rdc.c, which is
compiled alongside the RLE codec. The codec's compression functions are not
exposed through the package. The upstream readstat_strings.h header is also
included as required by the common SAS source.

Local modifications: sas/readstat_sas7bdat_read.c rejects physical observation
counts above INT_MAX immediately after decoding the count, before upstream
32-bit counters truncate it. ReadStat's public value callback uses an int index.
This first version supports files larger than 4 GiB, but does not claim support
for more than 2,147,483,647 physical observations.

The reader searches later pages, including AMD pages, when a required text
block is missing. It preserves ReadStat's text-block order and retains
existing blocks for cleanup if allocation fails.

Opening requires at least one declared page and a readable type for the final
page. A final metadata page must be complete. A final DATA or COMP page may
be short if its body is unused. Reading observations requires a complete page.

Local modification: readstat_convert.c bypasses iconv for empty SAS
observation cells after the existing padding trim and destination-size check,
returning the same empty string. The generic readstat_convert() and
readstat_convert_notrim() entry points, including metadata conversion,
retain their original conversion behavior for empty and non-empty input.

Local modification: readstat.h, readstat_convert.c and
sas/readstat_sas7bdat_read.c support an opt-in per-variable skip_empty_string
flag. The package enables it only for mapped character columns other than
the final selected source column, after finalizing the source-to-output
mapping. This also preserves row completion if decoded names collide. The internal SAS converter returns a skipped
status directly from the existing zero-trimmed-length branch, after
destination-size validation. There is no separate post-conversion empty
string check on populated cells. The final column still signals row
completion. After a successful, uncancelled parse the adapter independently
checks its reconstructed row count against ReadStat's declared live row
count for every consumer. The adapter reconstructs omitted values as empty strings using
repeated offsets or implicit empty positions in sparse native R batches.
Numeric values, including tagged missing values, and
default ReadStat callback behavior are unchanged. The converter supplies the
converted C-string length to the SAS value callback, retaining the original
first-NUL semantics through a bounded check. The adapter no longer calls
strlen on each converted value. The parser reuses scratch capacity between
rows, growing only when necessary and retaining ownership on failure.

The C++ adapter calls native libiconv entry points on its worker thread, never
the R API wrappers Riconv_open/Riconv/Riconv_close. On Windows the raw libiconv
symbols are supplied by R's Riconv.dll, matching the iconv.h shipped with R.
No pause/resume changes were made to ReadStat: its callback stack remains alive
and waits for each new request. Its metadata seeks run once per reader.
