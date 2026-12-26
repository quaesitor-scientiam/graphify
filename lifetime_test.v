module graphify

// V code built with `-ownership` may name explicit lifetimes, `&'a T`. V's scanner reports them
// as errors unless the `ownership` define is set (vlang 0d00853dc6), and a file with an error
// is listed as partially parsed and can lose a declaration.

const lifetime_source = "module sync

pub struct View['a] {
	bytes &'a []u8
}

pub fn (view &View['a]) as_bytes['a]() &'a []u8 {
	return view.bytes
}

pub fn (view &View['a]) str['a]() string {
	return view.bytes.bytestr()
}
"

fn test_a_file_with_explicit_lifetimes_parses_whole() {
	for rel in ['view_d_ownership.v', 'view.v'] {
		fr := extract_v_text_result(lifetime_source, rel)
		assert fr.parse_error == '', rel
		methods := fr.symbols.filter(it.kind == .method).map(it.name)
		assert methods == ['as_bytes', 'str'], rel
	}
}
