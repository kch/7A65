// Roc runtime symbols and the calls into the Roc parser.
#include "roc_host.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Every Roc allocation keeps the malloc base and length just before the
// pointer handed to Roc, so dealloc and realloc can find them.
typedef struct { void *base; size_t length; } AllocHeader;

static size_t norm_align(size_t a) { return a < sizeof(void *) ? sizeof(void *) : a; }

long tags_live_allocs;

void *roc_alloc(size_t length, size_t alignment) {
    __atomic_add_fetch(&tags_live_allocs, 1, __ATOMIC_RELAXED);
    alignment = norm_align(alignment);
    void *base = malloc(sizeof(AllocHeader) + alignment - 1 + length);
    if (!base) { fputs("roc_alloc: out of memory\n", stderr); exit(1); }
    uintptr_t u = ((uintptr_t)base + sizeof(AllocHeader) + alignment - 1) & ~(uintptr_t)(alignment - 1);
    AllocHeader *h = (AllocHeader *)u - 1;
    h->base = base;
    h->length = length;
    return (void *)u;
}

void roc_dealloc(void *ptr, size_t alignment) {
    (void)alignment;
    if (ptr) { __atomic_sub_fetch(&tags_live_allocs, 1, __ATOMIC_RELAXED); free(((AllocHeader *)ptr - 1)->base); }
}

void *roc_realloc(void *ptr, size_t new_length, size_t alignment) {
    if (!ptr) return roc_alloc(new_length, alignment);
    size_t old = ((AllocHeader *)ptr - 1)->length;
    void *n = roc_alloc(new_length, alignment);
    memcpy(n, ptr, old < new_length ? old : new_length);
    roc_dealloc(ptr, alignment);
    return n;
}

void roc_dbg(const uint8_t *b, size_t n) { fprintf(stderr, "[roc dbg] %.*s\n", (int)n, b); }
void roc_expect_failed(const uint8_t *b, size_t n) { fprintf(stderr, "[roc expect] %.*s\n", (int)n, b); }
// Roc never resumes after a crash, and a Go panic cannot unwind through the
// C and Roc frames, so ending the process is the only safe action.
void roc_crashed(const uint8_t *b, size_t n) { fprintf(stderr, "[roc crashed] %.*s\n", (int)n, b); exit(70); }

static int str_is_small(RocStr s) { return (intptr_t)s.length < 0; }

// Releases one reference. Refcount 0 marks static data, never freed.
static void rc_release(uint8_t *data, size_t header, size_t align) {
    intptr_t *rc = (intptr_t *)data - 1;
    if (*rc == 0) return;
    if (__atomic_sub_fetch(rc, 1, __ATOMIC_ACQ_REL) == 0) roc_dealloc(data - header, align);
}

static void str_decref(RocStr s) {
    if (str_is_small(s)) return;
    uint8_t *p = (s.capacity_or_alloc_ptr & 1) ? (uint8_t *)(s.capacity_or_alloc_ptr & ~(size_t)1) : s.bytes;
    if (p) rc_release(p, sizeof(size_t), sizeof(size_t));
}

// A List(U8) holds no refcounted elements, so its heap header is the
// refcount alone, one pointer-sized word before the data.
uint8_t *tags_list_alloc(size_t len) {
    uint8_t *data = (uint8_t *)roc_alloc(sizeof(size_t) + len, sizeof(size_t)) + sizeof(size_t);
    ((size_t *)data)[-1] = 1;
    return data;
}

void tags_list_free(uint8_t *data) { roc_dealloc(data - sizeof(size_t), sizeof(size_t)); }

// The list of `len` bytes at `data`, from tags_list_alloc.
static RocList list_at(uint8_t *data, size_t len) {
    RocList l = {0};
    l.elements = data;
    l.length = len;
    l.capacity_or_alloc_ptr = len << 1;
    return l;
}

static RocList u8_list(const uint8_t *bytes, size_t len) {
    RocList l = {0};
    if (len == 0) return l;
    uint8_t *data = tags_list_alloc(len);
    memcpy(data, bytes, len);
    return list_at(data, len);
}

// Copies a string Roc returned into a malloc'd buffer and releases it.
static uint8_t *str_out(RocStr s, size_t *out_len) {
    const uint8_t *p;
    size_t n;
    if (str_is_small(s)) {
        p = (const uint8_t *)&s;
        n = ((const uint8_t *)&s)[sizeof(RocStr) - 1] ^ 0x80;
    } else {
        p = s.bytes;
        n = s.length;
    }
    uint8_t *out = malloc(n ? n : 1);
    if (!out) { fputs("tags: out of memory\n", stderr); exit(1); }
    memcpy(out, p, n);
    str_decref(s);
    *out_len = n;
    return out;
}

uint8_t *tags_parse(const uint8_t *bytes, size_t len, size_t *out_len) {
    return str_out(roc_parse(u8_list(bytes, len)), out_len); // Roc owns the list from here
}

uint8_t *tags_audio(uint8_t *data, size_t len, size_t *out_len) {
    return str_out(roc_audio(list_at(data, len)), out_len); // Roc owns the list from here
}

// Releases a List(U8): one refcount word before the data, or, for a slice,
// before the allocation the slice points into.
static void u8_list_decref(RocList l) {
    uint8_t *p = (l.capacity_or_alloc_ptr & 1) ? (uint8_t *)(l.capacity_or_alloc_ptr & ~(size_t)1) : l.elements;
    if (p) rc_release(p, sizeof(size_t), sizeof(size_t));
}

uint8_t *tags_cover(const uint8_t *bytes, size_t len, size_t *out_len) {
    RocList l = roc_cover(u8_list(bytes, len)); // Roc owns the input list from here
    size_t n = l.length;
    uint8_t *out = malloc(n ? n : 1);
    if (!out) { fputs("tags_cover: out of memory\n", stderr); exit(1); }
    if (n) memcpy(out, l.elements, n);
    u8_list_decref(l);
    *out_len = n;
    return out;
}
