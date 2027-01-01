// Package main adapts LibHermes's JSON API to the Swift application's C ABI.
package main

/*
#include <stdlib.h>
typedef void (*mm_callback)(const char *account, const char *message);
static inline void mm_invoke(mm_callback cb, const char *account, const char *message) { cb(account, message); }
*/
import "C"

import (
	"hermes/libhermes"
	"sync"
	"unsafe"
)

// Each account has its own engine, by the key the app gave it. Their requests wait here until
// the engine is ready.
var (
	enginesLock sync.Mutex
	engines     = map[string]chan []byte{}
)

// MMStart starts the account's engine. Starting one that runs already does nothing.
//
//export MMStart
func MMStart(account, dataDir *C.char, callback C.mm_callback) {
	key, dir := C.GoString(account), C.GoString(dataDir)
	requests := make(chan []byte, 4096)
	enginesLock.Lock()
	_, running := engines[key]
	if !running {
		engines[key] = requests
	}
	enginesLock.Unlock()
	if running {
		return
	}
	go func() {
		core := libhermes.NewCore(dir, func(data []byte) {
			if callback == nil {
				return
			}
			name, message := C.CString(key), C.CString(string(data))
			C.mm_invoke(callback, name, message)
			C.free(unsafe.Pointer(name))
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

// MMRequest sends a request to the account's engine, returning whether there's one.
//
//export MMRequest
func MMRequest(account, request *C.char) bool {
	enginesLock.Lock()
	requests, ok := engines[C.GoString(account)]
	enginesLock.Unlock()
	if ok {
		requests <- []byte(C.GoString(request))
	}
	return ok
}

func main() {}
