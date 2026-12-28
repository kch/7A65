#ifndef ROC_HOST_H
#define ROC_HOST_H
#include "../glue/roc_platform_abi.h"

// tags_parse copies `len` bytes into a Roc list, calls the Roc parser, and
// returns its JSON as a malloc'd, NUL-free buffer the caller frees.
uint8_t *tags_parse(const uint8_t *bytes, size_t len, size_t *out_len);
// tags_cover copies `len` bytes into a Roc list, asks Roc for the region's
// cover image, and returns its bytes as a malloc'd buffer the caller frees.
uint8_t *tags_cover(const uint8_t *bytes, size_t len, size_t *out_len);
// tags_audio copies `len` bytes of audio parts into a Roc list, asks Roc
// what the audio is, and returns its JSON, empty when unknown, as a
// malloc'd buffer the caller frees.
uint8_t *tags_audio(const uint8_t *bytes, size_t len, size_t *out_len);
extern long tags_live_allocs;
#endif
