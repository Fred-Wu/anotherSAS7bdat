# Run from the repository root with Rscript. Use the same native iconv
# libraries as the bundled ReadStat allocation/cleanup test.
compiler <- Sys.getenv("CC", "gcc")
output <- tempfile(fileext = if (.Platform$OS.type == "windows") ".exe" else "")
sources <- c("tools/test-readstat-empty-string.c",
             setdiff(list.files("src/readstat", "[.]c$", recursive = TRUE, full.names = TRUE),
                     c("src/readstat/readstat_convert.c",
                       "src/readstat/sas/readstat_sas7bdat_read.c")))
flags <- c("-std=c99", "-O1", "-g", "-Wall", "-Wextra", "-Wno-sign-compare")
link <- "-lm"
if (.Platform$OS.type == "windows") {
  flags <- c(flags, "-DICONV_CONST=const", paste0("-I", shQuote(file.path(R.home(), "include"))))
  link <- c(link, paste0("-L", shQuote(file.path(R.home(), "bin", "x64"))), "-lRiconv")
  Sys.setenv(PATH = paste(file.path(R.home(), "bin", "x64"), Sys.getenv("PATH"),
                         sep = .Platform$path.sep))
} else if (Sys.info()[["sysname"]] == "Darwin") {
  link <- c(link, "-liconv")
}
tryCatch({
  status <- system2(compiler, c(flags, sources,
                                link, "-o", shQuote(output)))
  stopifnot(status == 0L)
  stopifnot(system2(output) == 0L)
}, finally = unlink(output))
