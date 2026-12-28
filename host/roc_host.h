#ifndef ROC_HOST_H
#define ROC_HOST_H
#include "../glue/roc_platform_abi.h"

// id3_parse copies `len` bytes into a Roc list, calls the Roc parser, and
// returns its JSON as a malloc'd, NUL-free buffer the caller frees.
uint8_t *id3_parse(const uint8_t *bytes, size_t len, size_t *out_len);
// id3_cover copies `len` bytes into a Roc list, asks Roc for the region's
// cover image, and returns its bytes as a malloc'd buffer the caller frees.
uint8_t *id3_cover(const uint8_t *bytes, size_t len, size_t *out_len);
extern long id3_live_allocs;
#endif
