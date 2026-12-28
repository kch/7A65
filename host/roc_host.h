#ifndef ROC_HOST_H
#define ROC_HOST_H
#include "../glue/roc_platform_abi.h"

// tags_parse copies `len` bytes into a Roc list, calls the Roc parser, and
// returns its JSON as a malloc'd, NUL-free buffer the caller frees.
uint8_t *tags_parse(const uint8_t *bytes, size_t len, size_t *out_len);
// tags_cover copies `len` bytes into a Roc list, asks Roc for the region's
// cover image, and returns its bytes as a malloc'd buffer the caller frees.
uint8_t *tags_cover(const uint8_t *bytes, size_t len, size_t *out_len);
// tags_list_alloc gives a buffer of `len` bytes for a Roc list, which the
// caller fills and hands to tags_audio, or else releases with
// tags_list_free.
uint8_t *tags_list_alloc(size_t len);
void tags_list_free(uint8_t *data);
// tags_audio takes over a filled buffer of `len` bytes of audio parts from
// tags_list_alloc as a Roc list, asks Roc what the audio is, and returns
// its JSON, empty when unknown, as a malloc'd buffer the caller frees.
uint8_t *tags_audio(uint8_t *data, size_t len, size_t *out_len);
extern long tags_live_allocs;
#endif
