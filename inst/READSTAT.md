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

The SAS7BDAT reader requires at least one declared page. A zero-row table
still has a page describing its columns.

Text metadata is collected on demand. The initial forward scan collects all
text blocks on the first observation-bearing page and then stops. A missing
text-block reference completes the remaining legacy forward scan followed by
the legacy backward scan once, preserving text-block ordering. A separate
page buffer and saved file position protect the active parser during fallback.
If the final declared page is short, the reader checks the two-byte page
type against the same rules used by upstream's metadata scan. A missing type
or an incomplete metadata page fails at open. A DATA or COMP page may be
short if its body is never needed. Row decoding still requires every page
it reads to be complete. This check uses the file size obtained at open
and only seeks to the page type when the final page is partial.
Reference-index and bounds validation, including zero-length references,
remain unchanged. No row decoding or date/time conversion logic is changed.

Pages skipped during metadata setup undergo normal structural and observation
validation when consumed. Unreferenced text metadata may remain unvalidated
even after all observations have been read. Corruption can therefore be
reported later; stopping early does not validate unread pages. Opening is not
a whole-file validation.

Text-block allocation preserves owned pointers if allocation fails and updates
the block count only after the new entry is initialised, so error cleanup never
frees an uninitialised entry or loses an existing allocation. Both metadata
arrays are checked against the bundled allocator's 16 MiB limit before either
is grown, since an oversized ReadStat reallocation frees its original pointer.

The C++ adapter calls native libiconv entry points on its worker thread, never
the R API wrappers Riconv_open/Riconv/Riconv_close. On Windows the raw libiconv
symbols are supplied by R's Riconv.dll, matching the iconv.h shipped with R.
No pause/resume changes were made to ReadStat: its callback stack remains alive
and waits for each new request. Its metadata seeks run once per reader.
