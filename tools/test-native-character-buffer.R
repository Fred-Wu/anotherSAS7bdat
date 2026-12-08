# Run from the repository root with Rscript; the test has no R dependencies.
compiler <- Sys.getenv("CXX", "g++")
output <- tempfile(fileext = if (.Platform$OS.type == "windows") ".exe" else "")
tryCatch({
  status <- system2(compiler, c("-std=c++17", "-O1", "-Wall", "-Wextra",
                                "tools/test-native-character-buffer.cpp",
                                "-o", shQuote(output)))
  stopifnot(status == 0L)
  stopifnot(system2(output) == 0L)
}, finally = unlink(output))
