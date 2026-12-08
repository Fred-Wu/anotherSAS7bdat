
#include <errno.h>
#include "readstat.h"
#include "readstat_iconv.h"
#include "readstat_convert.h"

static int readstat_convert_impl(char *dst, size_t dst_len, const char *src, size_t src_len,
        iconv_t converter, int trim_spaces, int skip_empty, size_t *value_len) {
    size_t converted_len = 0;
    /* strip off spaces from the input because the programs use ASCII space
     * padding even with non-ASCII encoding. */
    while (src_len && ((trim_spaces && src[src_len-1] == ' ') || src[src_len-1] == '\0')) {
        src_len--;
    }
    if (dst_len == 0) {
        return READSTAT_ERROR_CONVERT_LONG_STRING;
    } else if (src_len == 0 && value_len) {
        /* SAS observation cells only. Keep both generic conversion entry
         * points (including metadata conversion) on the original path. */
        if (skip_empty)
            return READSTAT_CONVERT_SKIPPED_EMPTY;
        dst[0] = '\0';
    } else if (converter) {
        size_t dst_left = dst_len - 1;
        char *dst_end = dst;
        size_t status = iconv(converter, (readstat_iconv_inbuf_t)&src, &src_len, &dst_end, &dst_left);
        if (status == (size_t)-1) {
            if (errno == E2BIG) {
                return READSTAT_ERROR_CONVERT_LONG_STRING;
            } else if (errno == EILSEQ) {
                return READSTAT_ERROR_CONVERT_BAD_STRING;
            } else if (errno != EINVAL) { /* EINVAL indicates improper truncation; accept it */
                return READSTAT_ERROR_CONVERT;
            }
        }
        converted_len = dst_len - dst_left - 1;
        dst[converted_len] = '\0';
    } else if (src_len + 1 > dst_len) {
        return READSTAT_ERROR_CONVERT_LONG_STRING;
    } else {
        memcpy(dst, src, src_len);
        dst[src_len] = '\0';
        converted_len = src_len;
    }
    if (value_len) {
        /* Preserve the historical C-string prefix, even if malformed input
         * contains an embedded NUL. The converter already knows the bound. */
        const char *nul = converted_len ? memchr(dst, '\0', converted_len) : NULL;
        *value_len = nul ? (size_t)(nul - dst) : converted_len;
    }
    return READSTAT_OK;
}

readstat_error_t readstat_convert(char *dst, size_t dst_len, const char *src, size_t src_len, iconv_t converter) {
    return readstat_convert_impl(dst, dst_len, src, src_len, converter, 1, 0, NULL);
}

readstat_error_t readstat_convert_notrim(char *dst, size_t dst_len, const char *src, size_t src_len, iconv_t converter) {
    return readstat_convert_impl(dst, dst_len, src, src_len, converter, 0, 0, NULL);
}

int readstat_convert_sas_cell(char *dst, size_t dst_len, const char *src, size_t src_len,
        iconv_t converter, int skip_empty, size_t *value_len) {
    return readstat_convert_impl(dst, dst_len, src, src_len, converter, 1, skip_empty, value_len);
}
