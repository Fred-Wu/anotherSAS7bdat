
readstat_error_t readstat_convert(char *dst, size_t dst_len, const char *src, size_t src_len, iconv_t converter);
/* Same, but keeps trailing spaces (Stata treats them as significant) */
readstat_error_t readstat_convert_notrim(char *dst, size_t dst_len, const char *src, size_t src_len, iconv_t converter);

/* Internal SAS cell conversion: return this non-error status only when
 * skip_empty is enabled and the trimmed input length is zero. All other
 * results are readstat_error_t values. The skipped cell leaves dst untouched. */
#define READSTAT_CONVERT_SKIPPED_EMPTY (-1)
int readstat_convert_sas_cell(char *dst, size_t dst_len, const char *src, size_t src_len,
        iconv_t converter, int skip_empty);
