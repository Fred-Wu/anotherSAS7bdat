# Binary fixture transformations for the bundled 32-bit little-endian examples.
# Offsets below are zero-based SAS offsets, not R vector indices. Observation
# bytes are never changed: metadata is relocated into real text subheaders.
amd_uint <- function(bytes, offset, size = 2L) {
  sum(as.integer(bytes[offset + seq_len(size)]) * 256^(seq_len(size) - 1L))
}

amd_set_uint <- function(bytes, offset, value, size = 2L) {
  bytes[offset + seq_len(size)] <- as.raw(floor(value / 256^(seq_len(size) - 1L)) %% 256)
  bytes
}

amd_source <- function(compression) {
  path <- example_path(compression)
  bytes <- readBin(path, "raw", n = file.size(path))
  stopifnot(bytes[33L] != as.raw(0x33), bytes[38L] == as.raw(1))
  alignment <- if (bytes[36L] == as.raw(0x33)) 4L else 0L
  header_size <- amd_uint(bytes, 196L + alignment, 4L)
  page_size <- amd_uint(bytes, 200L + alignment, 4L)
  count <- amd_uint(bytes, 204L + alignment, 4L)
  pages <- lapply(seq_len(count), function(i) {
    bytes[header_size + (i - 1L) * page_size + seq_len(page_size)]
  })
  list(header = bytes[seq_len(header_size)], pages = pages, page_size = page_size,
       count_offset = 204L + alignment)
}

amd_subheaders <- function(page) {
  lapply(seq_len(amd_uint(page, 20L)), function(i) {
    pointer <- 24L + (i - 1L) * 12L
    offset <- amd_uint(page, pointer, 4L)
    length <- amd_uint(page, pointer + 4L, 4L)
    list(pointer = pointer, offset = offset, length = length,
         signature = if (length >= 4L) amd_uint(page, offset, 4L) else 0)
  })
}

amd_text_page <- function(text, page_size, type = 0x400) {
  page <- raw(page_size)
  page <- amd_set_uint(page, 16L, type)
  page <- amd_set_uint(page, 18L, 1L)
  page <- amd_set_uint(page, 20L, 1L)
  offset <- page_size - length(text)
  page <- amd_set_uint(page, 24L, offset, 4L)
  page <- amd_set_uint(page, 28L, length(text), 4L)
  page[34L] <- as.raw(1) # text subheader flag
  page[offset + seq_along(text)] <- text
  page
}

amd_empty_data_page <- function(page_size) {
  amd_set_uint(raw(page_size), 16L, 0x100)
}

amd_write <- function(source, path = tempfile(fileext = ".sas7bdat"),
                      page_count = length(source$pages)) {
  source$header <- amd_set_uint(source$header, source$count_offset, page_count, 4L)
  writeBin(c(source$header, do.call(c, source$pages)), path)
  path
}

amd_fixture <- function(compression, layout = c("all", "ordered", "forward")) {
  layout <- match.arg(layout)
  source <- amd_source(compression)
  page <- source$pages[[1L]]
  subheaders <- amd_subheaders(page)
  text_info <- Filter(function(x) x$signature == 0xfffffffd, subheaders)[[1L]]
  text <- page[text_info$offset + seq_len(text_info$length)]
  empty <- amd_empty_data_page(source$page_size)
  # Move the last observation page after AMD, retaining observation order.
  # The trailing page contains real rows, not just an empty DATA marker.
  tail <- source$pages[[length(source$pages)]]
  middle <- source$pages[-c(1L, length(source$pages))]

  if (layout == "all") {
    # Remove the initial text pointer. Labels and the compression signature
    # now require fallback while the row-size subheader is being parsed.
    page[text_info$pointer + 9L] <- as.raw(1) # truncated/unused subheader
    source$pages <- c(list(page), middle, list(empty,
      amd_text_page(text, source$page_size), tail))
  } else if (layout == "forward") {
    page[text_info$pointer + 9L] <- as.raw(1)
    source$pages <- c(list(page, amd_text_page(text, source$page_size, 0)),
                      source$pages[-1L])
  } else {
    # Keep block 0 for dataset label/compression. Put names in forward block 1,
    # formats/informats in backward block 2, and labels in backward block 3.
    # Different block contents ensure an ordering error cannot pass by chance.
    blocks <- replicate(3L, text, simplify = FALSE)
    for (i in seq_along(blocks)) blocks[[i]][13L:length(text)] <- as.raw(0)
    relocate <- function(ref, block) {
      offset <- amd_uint(page, ref + 2L)
      length <- amd_uint(page, ref + 4L)
      if (length) {
        positions <- 4L + offset + seq_len(length)
        blocks[[block]][positions] <<- text[positions]
      }
      page <<- amd_set_uint(page, ref, block)
    }
    for (sh in subheaders) {
      if (sh$signature == 0xffffffff) {
        for (i in seq_len((sh$length - 20L) / 8L))
          relocate(sh$offset + 12L + (i - 1L) * 8L, 1L)
      } else if (sh$signature == 0xfffffbfe) {
        relocate(sh$offset + 28L, 2L)
        relocate(sh$offset + 34L, 2L)
        relocate(sh$offset + 40L, 3L)
      }
    }
    source$pages <- c(list(page, amd_text_page(blocks[[1L]], source$page_size, 0)),
      middle, list(empty,
        amd_text_page(blocks[[3L]], source$page_size),
        amd_text_page(blocks[[2L]], source$page_size), tail))
  }
  source
}

amd_move_first_row <- function(source) {
  page <- source$pages[[1L]]
  rows <- Filter(function(sh) page[sh$pointer + 9L] == as.raw(4), amd_subheaders(page))
  sh <- rows[[1L]]
  row <- page[sh$offset + seq_len(sh$length)]
  moved <- amd_text_page(row, source$page_size, 0)
  moved[33L] <- as.raw(6) # ROW_MOVED, followed only through a reference
  # Insert before the trailing DATA/AMD/AMD/observations group so it cannot change
  # the backwards metadata scan's stopping boundary.
  before <- length(source$pages) - 4L
  source$pages <- append(source$pages, list(moved), after = before)
  page <- amd_set_uint(page, sh$pointer, before + 1L, 4L)
  page <- amd_set_uint(page, sh$pointer + 4L, 1L, 4L)
  page[sh$pointer + 9L] <- as.raw(3) # REFERENCE
  source$pages[[1L]] <- page
  source
}
