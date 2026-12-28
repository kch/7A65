package main

/*
#cgo CFLAGS: -O2
#cgo darwin,arm64 LDFLAGS: ${SRCDIR}/../lib/arm64mac/libapp.a
#cgo darwin,amd64 LDFLAGS: ${SRCDIR}/../lib/x64mac/libapp.a
#cgo linux,arm64 LDFLAGS: ${SRCDIR}/../lib/arm64musl/libapp.a
#cgo linux,amd64 LDFLAGS: ${SRCDIR}/../lib/x64musl/libapp.a
#include <stdlib.h>
#include "roc_host.h"
*/
import "C"

import (
	"bytes"
	"unsafe"
)

// parseRegion hands one tag region to the Roc parser and returns its JSON.
func parseRegion(region []byte) []byte {
	var n C.size_t
	var p *C.uint8_t
	if len(region) == 0 {
		p = C.tags_parse(nil, 0, &n)
	} else {
		p = C.tags_parse((*C.uint8_t)(unsafe.Pointer(&region[0])), C.size_t(len(region)), &n)
	}
	defer C.free(unsafe.Pointer(p))
	return goBytes(unsafe.Pointer(p), uint64(n))
}

// goBytes copies n bytes from C memory at p into Go memory. C.GoBytes takes
// its length as a C int, which a result over 2 GB would overflow.
func goBytes(p unsafe.Pointer, n uint64) []byte {
	if n == 0 {
		return []byte{}
	}
	return bytes.Clone(unsafe.Slice((*byte)(p), n))
}

// audioOf hands n bytes of packed audio parts, which fill writes into a
// buffer Roc then owns, to the Roc reader and returns its JSON, empty when
// it found no audio. Filling it in place keeps a stretch of audio from
// being copied.
func audioOf(n int, fill func([]byte) error) ([]byte, error) {
	if n == 0 {
		return nil, nil
	}
	data := C.tags_list_alloc(C.size_t(n))
	if err := fill(unsafe.Slice((*byte)(unsafe.Pointer(data)), n)); err != nil {
		C.tags_list_free(data)
		return nil, err
	}
	var out C.size_t
	p := C.tags_audio(data, C.size_t(n), &out)
	defer C.free(unsafe.Pointer(p))
	return goBytes(unsafe.Pointer(p), uint64(out)), nil
}

// coverOf asks Roc for one tag region's cover image; nil when it has none.
func coverOf(region []byte) []byte {
	if len(region) == 0 {
		return nil
	}
	var n C.size_t
	p := C.tags_cover((*C.uint8_t)(unsafe.Pointer(&region[0])), C.size_t(len(region)), &n)
	defer C.free(unsafe.Pointer(p))
	if n == 0 {
		return nil
	}
	return goBytes(unsafe.Pointer(p), uint64(n))
}

// liveAllocs counts Roc allocations not yet released, for leak checks.
func liveAllocs() int64 { return int64(C.tags_live_allocs) }
