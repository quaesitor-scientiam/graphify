module graphify

// edge_chunk_len is how many edges one chunk of an EdgeChunks holds: 4 MiB of edges, where
// the vlang graph's edges in one array are 190 MiB, a block Boehm can refuse. Boehm warned
// of a chunk 4 times as large in one of 3 extracts of the vlang tree, and of this size in none.
const edge_chunk_len = 16384

// EdgeChunks is a list of edges kept in chunks of `chunk_len`, so that a list as long as the
// graph's edges is never one giant block. It is filled in order and read by index; an index
// out of range panics, as an array's does.
struct EdgeChunks {
	chunk_len int = edge_chunk_len
mut:
	chunks [][]Edge
	len    int
}

// push adds `e` at index `c.len`, in a new chunk when the last one is full.
fn (mut c EdgeChunks) push(e Edge) {
	if c.len % c.chunk_len == 0 {
		c.chunks << []Edge{cap: c.chunk_len}
	}
	c.chunks[c.chunks.len - 1] << e
	c.len++
}

// at is the edge at index `i`.
fn (c &EdgeChunks) at(i int) Edge {
	return c.chunks[i / c.chunk_len][i % c.chunk_len]
}

// set replaces the edge at index `i` with `e`.
fn (mut c EdgeChunks) set(i int, e Edge) {
	c.chunks[i / c.chunk_len][i % c.chunk_len] = e
}

// add_lines adds the call sites of `e` to the edge at index `at`, as add_lines does in an array.
fn (mut c EdgeChunks) add_lines(at int, e Edge) {
	add_lines(mut c.chunks[at / c.chunk_len], at % c.chunk_len, e)
}

// any reports whether some edge meets `pred`.
fn (c &EdgeChunks) any(pred fn (e Edge) bool) bool {
	for chunk in c.chunks {
		for e in chunk {
			if pred(e) {
				return true
			}
		}
	}
	return false
}

// write_into makes `dst` the edges of `c`, in order, and nothing else. When they fit in the
// capacity of `dst`, they go into its own buffer over its first `c.len` edges: no new block is
// made. The earlier edges past `c.len`, when `dst` held more, are set to `Edge{}` in the buffer
// beyond its new length, so that what they referenced can be freed. Otherwise `dst` becomes one
// new array of exactly `c.len`. The earlier content of `dst` is never read, so `dst` may be a
// list that is no longer needed.
fn (c &EdgeChunks) write_into(mut dst []Edge) {
	if c.len <= dst.cap {
		for i in c.len .. dst.len {
			dst[i] = Edge{}
		}
		dst.clear()
	} else {
		dst = []Edge{cap: c.len}
	}
	for chunk in c.chunks {
		dst << chunk
	}
}
