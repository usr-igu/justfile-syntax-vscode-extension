#+build wasm32, wasm64p32
package jcore

// Block source for wasm: fresh pages from memory.grow, recycled through a free list
// (linear memory can never shrink, so released blocks are kept for reuse).

import "base:intrinsics"

@(private)
Free_Block :: struct {
	next: ^Free_Block,
	cap:  uint,
}
@(private)
free_blocks: ^Free_Block

@(private)
block_reserve :: proc "contextless" (request: uint) -> (rawptr, uint) {
	size := align_up(request, PAGE_SIZE)
	// First fit among recycled blocks, but don't burn a huge block on a tiny request.
	link := &free_blocks
	for b := free_blocks; b != nil; b = b.next {
		if b.cap >= size && b.cap <= size * 4 {
			link^ = b.next
			return b, b.cap
		}
		link = &b.next
	}
	old := intrinsics.wasm_memory_grow(0, uintptr(size / PAGE_SIZE))
	if old < 0 {
		return nil, 0
	}
	return rawptr(uintptr(old) * PAGE_SIZE), size
}

@(private)
block_release :: proc "contextless" (mem: rawptr, cap: uint) {
	b := cast(^Free_Block)mem
	b.cap = cap
	b.next = free_blocks
	free_blocks = b
}

// Total wasm pages owned by the module (reported in the result header).
memory_pages :: proc "contextless" () -> int {
	return intrinsics.wasm_memory_size(0)
}
