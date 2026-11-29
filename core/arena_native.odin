#+build !wasm32
#+build !wasm64p32
package jcore

// Block source for native builds (tests, benchmarks): the runtime heap.

import "base:runtime"

@(private)
block_reserve :: proc "contextless" (request: uint) -> (rawptr, uint) {
	context = runtime.default_context()
	size := align_up(request, PAGE_SIZE)
	p := runtime.heap_alloc(int(size), false)
	return p, (size if p != nil else 0)
}

@(private)
block_release :: proc "contextless" (mem: rawptr, _: uint) {
	context = runtime.default_context()
	runtime.heap_free(mem)
}
