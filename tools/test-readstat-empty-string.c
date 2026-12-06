/* Count actual iconv calls in the bundled conversion implementation. */
#include <assert.h>
#include <iconv.h>
#include <stdio.h>
#include <string.h>

#ifndef ICONV_CONST
#define ICONV_CONST
#endif

static unsigned int converter_calls;

static size_t counted_iconv(iconv_t converter, ICONV_CONST char **src,
        size_t *src_len, char **dst, size_t *dst_len) {
    ++converter_calls;
    return iconv(converter, src, src_len, dst, dst_len);
}

/* Include the implementation so the test measures its converter calls,
 * without modifying the production API or replacing the real converter. */
#undef iconv
#define iconv counted_iconv
#include "../src/readstat/readstat_convert.c"
#undef iconv

typedef readstat_error_t (*convert_fn)(char *, size_t, const char *, size_t, iconv_t);

static void check_value(convert_fn convert, iconv_t converter, const char *src,
        size_t src_len, const char *expected, unsigned int calls) {
    char out[32];
    memset(out, 'X', sizeof(out));
    unsigned int before = converter_calls;
    assert(convert(out, sizeof(out), src, src_len, converter) == READSTAT_OK);
    assert(strcmp(out, expected) == 0);
    assert(out[strlen(expected) + 1] == 'X');
    assert(converter_calls - before == calls);
}

static void check_empty(iconv_t converter) {
    char out = 'X';
    unsigned int before = converter_calls;
    assert(readstat_convert(&out, 0, "   ", 3, converter) ==
            READSTAT_ERROR_CONVERT_LONG_STRING);
    assert(out == 'X');
    assert(readstat_convert(&out, 1, "   ", 3, converter) == READSTAT_OK);
    assert(out == '\0');
    assert(converter_calls == before);

    check_value(readstat_convert, converter, "", 0, "", 0);
    check_value(readstat_convert, converter, "        ", 8, "", 0);
    check_value(readstat_convert, converter, "\0\0", 2, "", 0);
    check_value(readstat_convert, converter, " \0 \0", 4, "", 0);
    check_value(readstat_convert_notrim, converter, "", 0, "", 0);
    check_value(readstat_convert_notrim, converter, "\0\0", 2, "", 0);
}

int main(void) {
    iconv_t converter = iconv_open("UTF-8", "ISO-8859-1");
    assert(converter != (iconv_t)-1);

    check_empty(converter);
    check_empty((iconv_t)0);

    check_value(readstat_convert, converter, "J189    ", 8, "J189", 1);
    check_value(readstat_convert, converter, "  code  ", 8, "  code", 1);
    check_value(readstat_convert, converter, "caf\xe9  ", 6, "caf\xc3\xa9", 1);
    check_value(readstat_convert_notrim, converter, "   \0", 4, "   ", 1);
    check_value(readstat_convert_notrim, converter, "A  ", 3, "A  ", 1);
    check_value(readstat_convert, (iconv_t)0, "J189    ", 8, "J189", 0);
    check_value(readstat_convert_notrim, (iconv_t)0, "   ", 3, "   ", 0);

    char out[1];
    unsigned int before = converter_calls;
    assert(readstat_convert(out, sizeof(out), "A", 1, converter) ==
            READSTAT_ERROR_CONVERT_LONG_STRING);
    assert(converter_calls == before + 1);
    assert(readstat_convert(out, sizeof(out), "A", 1, (iconv_t)0) ==
            READSTAT_ERROR_CONVERT_LONG_STRING);
    assert(converter_calls == before + 1);
    assert(iconv_close(converter) == 0);
    puts("ReadStat empty-string converter bypass and non-empty conversion passed");
    return 0;
}
