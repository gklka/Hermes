// Package main adapts LibHermes's JSON API to the Swift application's C ABI.
package main

/*
#include <stdlib.h>
typedef void (*mm_callback)(const char *message);
static inline void mm_invoke(mm_callback cb, const char *message) { cb(message); }
*/
import "C"

import (
	"hermes/libhermes"
	"unsafe"
)

var requests = make(chan []byte, 4096)

//export MMStart
func MMStart(dataDir *C.char, callback C.mm_callback) {
	dir := C.GoString(dataDir)
	go func() {
		core := libhermes.NewCore(dir, func(data []byte) {
			if callback == nil {
				return
			}
			message := C.CString(string(data))
			C.mm_invoke(callback, message)
			C.free(unsafe.Pointer(message))
		})
		ready := make(chan struct{})
		go func() {
			<-ready
			for data := range requests {
				core.HandleRequest(data)
			}
		}()
		core.Start(ready)
	}()
}

//export MMRequest
func MMRequest(request *C.char) { requests <- []byte(C.GoString(request)) }

func main() {}
