package jcore

// Arena allocator, after Ryan Fleury's "Untangling Lifetimes: The Arena Allocator".
//
// Every allocation in the core belongs to an arena, and every arena is a lifetime:
// nothing is ever freed individually. An arena is a chain of large blocks; pushing
// bumps a position, popping moves the position back (returning whole blocks to the
// block pool once they are no longer reached). Positions are global across the chain,
// so arena_pos / arena_pop_to / Temp work across block boundaries.
//
// Blocks come from the platform:
//   * wasm32: fresh pages from memory.grow, recycled through a free list (wasm memory
//     can never shrink, so released blocks are kept for reuse instead).
//   * native (tests, benchmarks): the runtime heap.

import "base:intrinsics"

ARENA_DEFAULT_BLOCK :: 256 * 1024
ARENA_MAX_ALIGN :: 16
@(private)
PAGE_SIZE :: 64 * 1024
@(private)
ARENA_HEADER :: (size_of(Arena) + ARENA_MAX_ALIGN - 1) &~ (ARENA_MAX_ALIGN - 1)

// The first block of a chain *is* the arena handle. Later blocks reuse the same
// header layout; only the first block's 'current' and 'block_size' are meaningful.
Arena :: struct {
	prev:       ^Arena, // previous block in the chain
	current:    ^Arena, // newest block (valid on the handle only)
	base_pos:   uint, // global position of this block's first byte
	pos:        uint, // local bump position within this block
	cap:        uint, // usable bytes in this block, header included
	block_size: uint, // preferred size of new blocks (valid on the handle only)
}

// A saved position: a sub-lifetime inside an arena.
Temp :: struct {
	arena: ^Arena,
	pos:   uint,
}

@(private)
align_up :: #force_inline proc "contextless" (x, a: uint) -> uint {
	return (x + a - 1) &~ (a - 1)
}

arena_alloc :: proc "contextless" (block_size: uint = ARENA_DEFAULT_BLOCK) -> ^Arena {
	mem, cap := block_reserve(max(block_size, ARENA_HEADER + 1))
	if mem == nil {
		intrinsics.trap()
	}
	a := cast(^Arena)mem
	a^ = Arena {
		prev       = nil,
		current    = a,
		base_pos   = 0,
		pos        = ARENA_HEADER,
		cap        = cap,
		block_size = block_size,
	}
	return a
}

arena_release :: proc "contextless" (arena: ^Arena) {
	b := arena.current
	for b != nil {
		prev := b.prev
		block_release(b, b.cap)
		b = prev
	}
}

arena_push :: proc "contextless" (arena: ^Arena, size: uint, align: uint = 8) -> rawptr {
	cur := arena.current
	start := align_up(cur.pos, align)
	end := start + size
	if end > cur.cap {
		want := align_up(ARENA_HEADER + size + align, PAGE_SIZE)
		mem, cap := block_reserve(max(want, arena.block_size))
		if mem == nil {
			intrinsics.trap() // out of memory: the host re-instantiates
		}
		blk := cast(^Arena)mem
		blk^ = Arena {
			prev     = cur,
			current  = nil,
			base_pos = cur.base_pos + cur.cap,
			pos      = ARENA_HEADER,
			cap      = cap,
		}
		arena.current = blk
		cur = blk
		start = align_up(cur.pos, align)
		end = start + size
	}
	cur.pos = end
	return rawptr(uintptr(cur) + uintptr(start))
}

arena_push_zero :: proc "contextless" (arena: ^Arena, size: uint, align: uint = 8) -> rawptr {
	p := arena_push(arena, size, align)
	intrinsics.mem_zero(p, int(size))
	return p
}

arena_pos :: #force_inline proc "contextless" (arena: ^Arena) -> uint {
	cur := arena.current
	return cur.base_pos + cur.pos
}

// Moves the arena back to 'pos', releasing every block that lies entirely past it.
arena_pop_to :: proc "contextless" (arena: ^Arena, pos: uint) {
	target := max(pos, ARENA_HEADER)
	cur := arena.current
	for cur.base_pos >= target && cur.prev != nil {
		prev := cur.prev
		block_release(cur, cur.cap)
		cur = prev
	}
	arena.current = cur
	cur.pos = max(target - cur.base_pos, ARENA_HEADER)
}


arena_clear :: proc "contextless" (arena: ^Arena) {
	arena_pop_to(arena, 0)
}

temp_begin :: #force_inline proc "contextless" (arena: ^Arena) -> Temp {
	return Temp{arena, arena_pos(arena)}
}

temp_end :: #force_inline proc "contextless" (t: Temp) {
	arena_pop_to(t.arena, t.pos)
}

// ---------------------------------------------------------------------------
// Scratch arenas. The core is single threaded (one wasm instance), so the
// "thread-local" scratch pool is just a global pair. Two are enough as long as a
// code path only ever has one persistent arena in scope: pass it as a conflict.

when ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32 {
	@(private)
	scratch_pool: [2]^Arena
} else {
	@(private, thread_local)
	scratch_pool: [2]^Arena // native test runners are multi-threaded
}

scratch_begin :: proc "contextless" (conflicts: ..^Arena) -> Temp {
	for &slot in scratch_pool {
		if slot == nil {
			slot = arena_alloc()
		}
		clash := false
		for c in conflicts {
			if c == slot {clash = true; break}
		}
		if !clash {
			return temp_begin(slot)
		}
	}
	intrinsics.trap() // more conflicts than scratch arenas: a programming error
}

scratch_end :: temp_end

// ---------------------------------------------------------------------------
// Typed helpers.

push_struct :: #force_inline proc "contextless" (arena: ^Arena, $T: typeid) -> ^T {
	return cast(^T)arena_push_zero(arena, size_of(T), align_of(T))
}

push_array :: #force_inline proc "contextless" (arena: ^Arena, $T: typeid, n: int) -> []T {
	if n <= 0 {
		return nil
	}
	p := cast([^]T)arena_push_zero(arena, uint(n * size_of(T)), align_of(T))
	return p[:n]
}

// Uninitialised variant for buffers that are fully overwritten right away.
push_array_nz :: #force_inline proc "contextless" (arena: ^Arena, $T: typeid, n: int) -> []T {
	if n <= 0 {
		return nil
	}
	p := cast([^]T)arena_push(arena, uint(n * size_of(T)), align_of(T))
	return p[:n]
}


// ---------------------------------------------------------------------------
// Chunked list: append-only, arena backed, never relocates elements. Built in a
// scratch arena while the final count is unknown, then flattened into the arena of
// the consumer's lifetime.

List_Chunk :: struct($T: typeid) {
	next:  ^List_Chunk(T),
	count: int,
	cap:   int,
	items: [^]T,
}

List :: struct($T: typeid) {
	first, last: ^List_Chunk(T),
	count:       int,
}

list_push :: proc "contextless" (arena: ^Arena, l: ^List($T), v: T) -> ^T {
	c := l.last
	if c == nil || c.count == c.cap {
		n := 64 if c == nil else min(c.cap * 2, 16384)
		nc := push_struct(arena, List_Chunk(T))
		nc.cap = n
		nc.items = cast([^]T)arena_push(arena, uint(n * size_of(T)), align_of(T))
		if c == nil {
			l.first = nc
		} else {
			c.next = nc
		}
		l.last = nc
		c = nc
	}
	slot := &c.items[c.count]
	slot^ = v
	c.count += 1
	l.count += 1
	return slot
}

// Random access by walking the chunks; fine for the short lists it is used on.
list_at :: proc "contextless" (l: ^List($T), index: int) -> ^T {
	i := index
	for c := l.first; c != nil; c = c.next {
		if i < c.count {
			return &c.items[i]
		}
		i -= c.count
	}
	return nil
}

list_flatten :: proc "contextless" (arena: ^Arena, l: List($T)) -> []T {
	out := push_array_nz(arena, T, l.count)
	i := 0
	for c := l.first; c != nil; c = c.next {
		if c.count > 0 {
			intrinsics.mem_copy_non_overlapping(&out[i], c.items, c.count * size_of(T))
			i += c.count
		}
	}
	return out
}

// ---------------------------------------------------------------------------
// Block source.

// Block sources live in arena_wasm.odin and arena_native.odin.
