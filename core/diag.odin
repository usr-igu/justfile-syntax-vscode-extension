package jcore

// Diagnostics and a tiny byte builder. Messages are formatted straight into an
// arena-backed byte list; no fmt, no heap.

Severity :: enum u8 {
	Error   = 1, // same numbering as LSP DiagnosticSeverity
	Warning = 2,
	Info    = 3,
	Hint    = 4,
}

Diag :: struct {
	start, end:       u32, // byte range
	msg_off, msg_len: u32, // into the sink's text
	severity:         Severity,
	code:             u8,
}

Str_Buf :: struct {
	arena: ^Arena,
	bytes: List(u8),
}

Diag_Sink :: struct {
	items:   List(Diag),
	text:    Str_Buf,
	pending: u32,
	limit:   int,
}

DIAG_LIMIT :: 500

diag_sink_init :: proc "contextless" (d: ^Diag_Sink, arena: ^Arena) {
	d^ = {}
	d.text.arena = arena
	d.limit = DIAG_LIMIT
}

diag_begin :: proc "contextless" (d: ^Diag_Sink) -> ^Str_Buf {
	d.pending = u32(d.text.bytes.count)
	return &d.text
}

diag_end :: proc "contextless" (
	d: ^Diag_Sink,
	b: ^Str_Buf,
	start, end: int,
	sev: Severity,
	code: u8 = 0,
) {
	if d.items.count >= d.limit {
		return
	}
	off := d.pending
	list_push(
		d.text.arena,
		&d.items,
		Diag {
			start = u32(start),
			end = u32(max(end, start)),
			msg_off = off,
			msg_len = u32(d.text.bytes.count) - off,
			severity = sev,
			code = code,
		},
	)
}

diag_add :: proc "contextless" (
	d: ^Diag_Sink,
	start, end: int,
	sev: Severity,
	msg: string,
	code: u8 = 0,
) {
	b := diag_begin(d)
	sb_str(b, msg)
	diag_end(d, b, start, end, sev, code)
}

sb_byte :: #force_inline proc "contextless" (b: ^Str_Buf, c: u8) {
	list_push(b.arena, &b.bytes, c)
}

sb_bytes :: proc "contextless" (b: ^Str_Buf, s: []u8) {
	for c in s {
		list_push(b.arena, &b.bytes, c)
	}
}

sb_str :: proc "contextless" (b: ^Str_Buf, s: string) {
	for i in 0 ..< len(s) {
		list_push(b.arena, &b.bytes, s[i])
	}
}

sb_uint :: proc "contextless" (b: ^Str_Buf, v: u64) {
	buf: [20]u8
	i := len(buf)
	v := v
	for {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 {
			break
		}
	}
	sb_bytes(b, buf[i:])
}
