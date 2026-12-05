# Small synthetic SAS files with explicit 32/64-bit and endian layouts. Each
# has one MIX observation and two DATA observations, including one after AMD.
# Only text placement differs between the baseline and fallback variants.
amd_architecture_fixture <- function(u64, endian, layout = "initial") {
  word <- if (u64) 8L else 4L
  page_header <- if (u64) 40L else 24L
  pointer_size <- if (u64) 24L else 12L
  page_size <- 4096L
  put <- function(bytes, offset, value, size = 2L) {
    shifts <- seq_len(size) - 1L
    if (endian == "big") shifts <- rev(shifts)
    bytes[offset + seq_len(size)] <- as.raw(floor(value / 256^shifts) %% 256)
    bytes
  }
  subheader <- function(signature, size, remainder = FALSE) {
    bytes <- raw(size)
    # In 64-bit BE files the FFFF family has an FFFFFFFF prefix, whereas
    # ROW_SIZE/COLUMN_SIZE occupy the first four bytes, with unused padding.
    sig_offset <- if (u64 && endian == "big" && signature >= 0xffff0000) 4L else 0L
    if (u64 && signature >= 0xffff0000) bytes[seq_len(word)] <- as.raw(255)
    bytes <- put(bytes, sig_offset, signature, 4L)
    if (remainder) bytes <- put(bytes, word, size - 4L - 2L * word)
    bytes
  }
  text <- subheader(0xfffffffd, 256L, TRUE)
  strings <- c(dataset = "Architecture fixture", day = "day", text = "text",
               format = "DATE", day_label = "Observation day", text_label = "Row text")
  offsets <- setNames(16L + c(0L, head(cumsum(nchar(strings)), -1L)), names(strings))
  for (name in names(strings)) {
    text[word + offsets[[name]] + seq_len(nchar(strings[[name]]))] <- charToRaw(strings[[name]])
  }
  reference <- function(bytes, offset, name, block = 0L) {
    bytes <- put(bytes, offset, block)
    bytes <- put(bytes, offset + 2L, offsets[[name]])
    put(bytes, offset + 4L, nchar(strings[[name]]))
  }
  rowsize <- subheader(0xf7f7f7f7, if (u64) 808L else 480L)
  rowsize <- put(rowsize, 5L * word, 16L, word)
  rowsize <- put(rowsize, 6L * word, 3L, word)
  rowsize <- put(rowsize, 15L * word, 1L, word)
  rowsize <- reference(rowsize, length(rowsize) - 130L, "dataset")
  colsize <- put(subheader(0xf6f6f6f6, 2L * word), word, 2L, word)
  names <- subheader(0xffffffff, 12L + 2L * word + 16L, TRUE)
  attrs <- subheader(0xfffffffc, 12L + 2L * word + 2L * (word + 8L), TRUE)
  formats <- list()
  for (i in 1:2) {
    name <- c("day", "text")[[i]]
    names <- reference(names, word + 8L + (i - 1L) * 8L, name,
                       if (layout == "ordered") 1L else 0L)
    offset <- word + 8L + (i - 1L) * (word + 8L)
    attrs <- put(attrs, offset, (i - 1L) * 8L, word)
    attrs <- put(attrs, offset + word, 8L, 4L)
    attrs[offset + word + 7L] <- as.raw(i)
    fmt <- subheader(0xfffffbfe, if (u64) 64L else 48L)
    ref_offset <- if (u64) 40L else 28L
    if (i == 1L) {
      fmt <- put(fmt, if (u64) 24L else 12L, 9L)
      fmt <- reference(fmt, ref_offset, "format", if (layout == "ordered") 2L else 0L)
      fmt <- reference(fmt, ref_offset + 6L, "format", if (layout == "ordered") 2L else 0L)
    }
    formats[[i]] <- reference(fmt, ref_offset + 12L, paste0(name, "_label"),
                              if (layout == "ordered") 3L else 0L)
  }
  row <- function(i) c(writeBin(as.double(i - 1L), raw(), endian = endian),
                       charToRaw(sprintf("row%d    ", i)))
  page <- function(type, headers = list(), observation = NULL) {
    bytes <- put(raw(page_size), page_header - 8L, type)
    bytes <- put(bytes, page_header - 6L, length(headers) + !is.null(observation))
    bytes <- put(bytes, page_header - 4L, length(headers))
    end <- page_size
    for (i in seq_along(headers)) {
      sh <- headers[[i]]
      end <- end - length(sh)
      pointer <- page_header + (i - 1L) * pointer_size
      bytes <- put(bytes, pointer, end, word)
      bytes <- put(bytes, pointer + word, length(sh), word)
      bytes[pointer + 2L * word + 2L] <- as.raw(1)
      bytes[end + seq_along(sh)] <- sh
    }
    if (!is.null(observation)) {
      start <- ceiling((page_header + length(headers) * pointer_size) / 8L) * 8L
      stopifnot(start + length(observation) <= end)
      bytes[start + seq_along(observation)] <- observation
    }
    bytes
  }
  headers <- c(list(rowsize, colsize, names, attrs), formats)
  if (layout %in% c("initial", "ordered")) headers <- c(headers, list(text))
  pages <- list(page(0x200, headers, row(1L)))
  if (layout == "forward") pages <- c(pages, list(page(0, list(text))))
  if (layout == "ordered") {
    # Distinct contents ensure incorrect forward/backward ordering fails.
    blocks <- lapply(list(c("day", "text"), "format", c("day_label", "text_label")), function(keys) {
      block <- text
      block[(word + 16L + 1L):length(block)] <- as.raw(0)
      for (key in keys) {
        positions <- word + offsets[[key]] + seq_len(nchar(strings[[key]]))
        block[positions] <- text[positions]
      }
      block
    })
    pages <- c(pages, list(page(0, list(blocks[[1L]]))))
  }
  pages <- c(pages, list(page(0x100, observation = row(2L))))
  if (layout == "all") pages <- c(pages, list(page(0x400, list(text))))
  if (layout == "ordered") pages <- c(pages, list(page(0x400, list(blocks[[3L]])),
                                                 page(0x400, list(blocks[[2L]]))))
  pages <- c(pages, list(page(0x100, observation = row(3L))))
  # Reuse only the magic/file identity bytes of our bundled SAS example.
  header <- raw(if (u64) 8192L else 1024L)
  header[1:164] <- amd_source("uncompressed")$header[1:164]
  header[33L] <- as.raw(if (u64) 0x33 else 0x22)
  header[36L] <- as.raw(if (u64) 0x33 else 0x22)
  header[38L] <- as.raw(if (endian == "little") 1 else 0)
  alignment <- if (u64) 4L else 0L
  header <- put(header, 196L + alignment, length(header), 4L)
  header <- put(header, 200L + alignment, page_size, 4L)
  header <- put(header, 204L + alignment, length(pages), word)
  header[204L + alignment + word + 8L + seq_len(8L)] <- charToRaw("9.0401M0")
  path <- tempfile(fileext = ".sas7bdat")
  writeBin(c(header, do.call(c, pages)), path)
  path
}
