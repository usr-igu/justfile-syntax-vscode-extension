package main

// WebAssembly entry points. The module imports nothing (sans-io): the host writes
// UTF-8 source into a buffer the module hands out, calls jf_analyze, and reads the
// result tables straight out of linear memory.
//
// Lifetimes (one arena each):
//   input  - the source bytes; reset by every jf_input call
//   result - every table of the last analysis; reset by every jf_analyze call
// Temporaries of an analysis live in the core's scratch arenas and are gone by the
// time jf_analyze returns. Result pointers are valid until the next jf_analyze.

import jc "../core"
import "base:runtime"

ABI_VERSION :: 1

// Result header, read by the host as a Uint32Array. Pointers are wasm32 addresses.
Result_Header :: struct {
	version:     u32,
	sem_ptr:     u32,
	sem_len:     u32, // u32 count
	diag_ptr:    u32,
	diag_len:    u32,
	ent_ptr:     u32,
	ent_len:     u32,
	ref_ptr:     u32,
	ref_len:     u32,
	fold_ptr:    u32,
	fold_len:    u32,
	text_ptr:    u32,
	text_len:    u32, // bytes
	flags:       u32,
	line_count:  u32,
	token_count: u32,
	mem_pages:   u32,
}

@(private)
input_arena: ^jc.Arena
@(private)
result_arena: ^jc.Arena
@(private)
input_buf: [^]u8
@(private)
input_cap: u32

@(private)
ptr32 :: #force_inline proc "contextless" (s: []$T) -> u32 {
	return u32(uintptr(raw_data(s))) if len(s) > 0 else 0
}

// Returns a buffer of at least 'len' bytes for the host to write source text into.
@(export)
jf_input :: proc "c" (len: u32) -> rawptr {
	if input_arena == nil {
		input_arena = jc.arena_alloc()
	}
	jc.arena_clear(input_arena)
	input_buf = cast([^]u8)jc.arena_push(input_arena, uint(len) + 1, 16)
	input_cap = len
	return input_buf
}

// Analyses the first 'len' bytes of the input buffer.
@(export)
jf_analyze :: proc "c" (len: u32) -> ^Result_Header {
	context = runtime.default_context()
	if result_arena == nil {
		result_arena = jc.arena_alloc()
	}
	jc.arena_clear(result_arena)

	n := min(len, input_cap)
	src := input_buf[:n] if input_buf != nil else nil
	a := jc.analyze(result_arena, src)

	h := jc.push_struct(result_arena, Result_Header)
	h^ = Result_Header {
		version     = ABI_VERSION,
		sem_ptr     = ptr32(a.semantic),
		sem_len     = u32(len_of(a.semantic)),
		diag_ptr    = ptr32(a.diags),
		diag_len    = u32(len_of(a.diags)),
		ent_ptr     = ptr32(a.ents),
		ent_len     = u32(len_of(a.ents)),
		ref_ptr     = ptr32(a.refs),
		ref_len     = u32(len_of(a.refs)),
		fold_ptr    = ptr32(a.folds),
		fold_len    = u32(len_of(a.folds)),
		text_ptr    = ptr32(a.text),
		text_len    = u32(len_of(a.text)),
		flags       = transmute(u32)a.flags,
		line_count  = a.line_count,
		token_count = a.token_count,
		mem_pages   = u32(jc.memory_pages()),
	}
	return h
}

@(private)
len_of :: #force_inline proc "contextless" (s: []$T) -> int {return len(s)}

// Constants the host checks against its own copy of the layout.
@(export)
jf_abi_version :: proc "c" () -> u32 {return ABI_VERSION}
@(export)
jf_ent_stride :: proc "c" () -> u32 {return jc.ENT_STRIDE}
@(export)
jf_ref_stride :: proc "c" () -> u32 {return jc.REF_STRIDE}
