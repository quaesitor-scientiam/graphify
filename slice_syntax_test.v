module graphify

// Slice syntax, `a[1..]`, is a call V lowers to `array.slice`, or to `string.substr` for a
// string. The source writes no call, so the walk records one (record_lowered) and
// resolve_edges names the method from the receiver's type (Infer.lowered_slice).

const slice_array_decl = 'module builtin

pub fn (a array) slice(start int, end int) array {
	return a
}
'

const slice_string_decl = 'module builtin

pub fn (s string) substr(start int, end int) string {
	return s
}
'

// slice_app is the program: each function is one shape of receiver, named for it.
const slice_app = "module app

struct Box {
	n int
}

fn (b Box) slice(a int, c int) int {
	return a
}

fn (b Box) substr(a int, c int) int {
	return a
}

struct Holder {
	items []int
}

type Words = []string

fn (w Words) slice(a int, c int) Words {
	return w
}

fn array_of() []int {
	a := [1, 2, 3]
	return a[1..]
}

fn fixed_of() []int {
	a := [3]int{}
	return a[1..]
}

fn string_of() string {
	s := 'abc'
	return s[1..]
}

fn written() []int {
	a := [1, 2, 3]
	return a.slice(1, 2)
}

fn written_and_sliced() []int {
	a := [1, 2, 3]
	b := a.slice(0, 1)
	_ = b
	return a[1..]
}

fn sliced_and_written() []int {
	a := [1, 2, 3]
	b := a[1..]
	_ = b
	return a.slice(0, 1)
}

fn sliced_twice() []int {
	a := [1, 2, 3]
	b := a[..1]
	_ = b
	return a[2..]
}

fn __slice() int {
	return 1
}

fn calls_a_function_named_like_the_placeholder() int {
	return __slice()
}

fn sliced_two_kinds_of_array(a []int, b []string) int {
	x := a[1..]
	y := b[1..]
	return x.len + y.len
}

fn indexed() int {
	a := [1, 2, 3]
	m := {'k': 1}
	return a[0] + m['k']
}

fn of_a_struct(b Box) {
	_ = b[1..]
}

fn of_nothing_known() {
	x := make_it()
	_ = x[1..]
}

fn of_a_parameter(mut a []int) []int {
	return a[1..]
}

fn of_an_alias(w Words) []string {
	return w[1..]
}

fn of_a_field(h Holder) []int {
	return h.items[1..]
}

fn (b Box) of_a_pointer(p &[]int) []int {
	return p[1..]
}

fn pick(n int) int {
	return n
}

fn nested_bounds(a []int, s string) []int {
	return a[pick(s[1..].len)..]
}

fn of_variadic(xs ...int) []int {
	return xs[1..]
}

fn in_a_build(a []int) []int {
	\$if windows {
		return a[1..]
	}
	return a
}
"

// slice_graph resolves the program against a vlib/builtin of one array method and one string
// method, so a test sees only the edges the slice syntax gives.
fn slice_graph() Graph {
	return slice_graph_of({
		'vlib/builtin/array.v':  slice_array_decl
		'vlib/builtin/string.v': slice_string_decl
		'app/main.v':            slice_app
	})
}

// slice_graph_of is slice_graph over the files given, so a test can leave a declaration out.
fn slice_graph_of(files map[string]string) Graph {
	mut g := Graph{}
	for rel, src in files {
		syms, edges := extract_v_text(src, rel)
		g.symbols << syms
		g.edges << edges
	}
	resolve_edges(mut g)
	return g
}

// slice_rows are the calls of `from` to a slice or substr, as `to provenance`.
fn slice_rows(g Graph, from string) []string {
	return g.edges.filter(it.kind == .calls && it.from == from && (it.to.ends_with('.slice')
		|| it.to.ends_with('.substr'))).map('${it.to} ${it.provenance}')
}

fn slice_lines(g Graph, from string) []int {
	for e in g.edges {
		if e.kind == .calls && e.from == from && (e.to.ends_with('.slice') || e.to.ends_with('.substr')) {
			return e.lines
		}
	}
	return []
}

fn test_a_written_slice_call_is_an_inferred_edge_to_array_slice() {
	// the control: the call the source writes already had its edge. `slice` is also a method
	// of Box, so the name alone does not pick array.slice: the receiver's type does
	g := slice_graph()
	assert slice_rows(g, 'app.written') == ['vlib.builtin.array.slice inferred']
}

fn test_slice_syntax_on_an_array_calls_array_slice() {
	g := slice_graph()
	assert slice_rows(g, 'app.array_of') == ['vlib.builtin.array.slice lowered']
	// it is a call of a method, as a written one is, with the line it is written on
	e := g.edges.filter(it.kind == .calls && it.from == 'app.array_of')[0]
	assert e.is_method
	assert e.lines.len == 1 && e.lines[0] > 0
}

fn test_slice_syntax_on_an_alias_that_declares_its_own_slice_calls_array_slice_not_that() {
	// V slices an alias of an array as the array, so the alias's own `slice` is not called
	g := slice_graph()
	assert !g.edges.any(it.kind == .calls && it.to == 'app.Words.slice')
	assert slice_rows(g, 'app.of_an_alias') == ['vlib.builtin.array.slice lowered']
}

fn test_slice_syntax_on_a_fixed_array_calls_array_slice() {
	g := slice_graph()
	assert slice_rows(g, 'app.fixed_of') == ['vlib.builtin.array.slice lowered']
}

fn test_slice_syntax_on_a_string_calls_string_substr() {
	g := slice_graph()
	assert slice_rows(g, 'app.string_of') == ['vlib.builtin.string.substr lowered']
}

fn test_slice_syntax_on_a_parameter_an_alias_a_field_and_a_pointer_calls_the_method() {
	g := slice_graph()
	assert slice_rows(g, 'app.of_a_parameter') == ['vlib.builtin.array.slice lowered']
	assert slice_rows(g, 'app.of_an_alias') == ['vlib.builtin.array.slice lowered']
	assert slice_rows(g, 'app.of_a_field') == ['vlib.builtin.array.slice lowered']
	assert slice_rows(g, 'app.Box.of_a_pointer') == ['vlib.builtin.array.slice lowered']
}

fn test_an_index_that_is_no_slice_calls_nothing() {
	g := slice_graph()
	assert slice_rows(g, 'app.indexed') == []
}

fn test_slice_syntax_on_a_type_that_is_neither_array_nor_string_calls_no_method_of_it() {
	// a struct's own `slice` and `substr` are not what `b[1..]` calls
	g := slice_graph()
	assert slice_rows(g, 'app.of_a_struct') == []
	assert !g.edges.any(it.kind == .calls && (it.to == 'app.Box.slice' || it.to == 'app.Box.substr'))
}

fn test_slice_syntax_on_a_receiver_of_no_known_type_leaves_no_edge() {
	g := slice_graph()
	assert slice_rows(g, 'app.of_nothing_known') == []
}

fn test_the_placeholder_name_is_never_in_the_graph() {
	g := slice_graph()
	// the fixture declares one function of that name, `app.__slice`, and one call of it
	assert !g.edges.any(it.to.contains('__slice') && it.kind != .defines
		&& it.from != 'app.calls_a_function_named_like_the_placeholder')
	assert !g.edges.any(it.from.contains('__slice') && it.from != 'app.__slice')
	assert !g.symbols.any(it.id.contains('__slice') && it.id != 'app.__slice')
}

fn test_a_written_call_and_a_slice_of_one_method_share_one_edge_with_the_written_calls_provenance() {
	// the edge is a call the source writes, so it has that call's provenance however the two
	// come in order
	g := slice_graph()
	assert slice_rows(g, 'app.written_and_sliced') == ['vlib.builtin.array.slice inferred']
	assert slice_rows(g, 'app.sliced_and_written') == ['vlib.builtin.array.slice inferred']
	assert slice_lines(g, 'app.written_and_sliced').len == 2
	assert slice_lines(g, 'app.sliced_and_written').len == 2
}

fn test_two_slices_of_one_array_share_one_edge_with_both_lines() {
	g := slice_graph()
	assert slice_rows(g, 'app.sliced_twice') == ['vlib.builtin.array.slice lowered']
	assert slice_lines(g, 'app.sliced_twice').len == 2
}

fn test_a_call_and_a_slice_inside_the_bounds_of_a_slice_are_found_too() {
	// the walk goes on into the children of a slice, as it does for any other node
	g := slice_graph()
	assert slice_rows(g, 'app.nested_bounds').sorted() == [
		'vlib.builtin.array.slice lowered',
		'vlib.builtin.string.substr lowered',
	]
	assert g.edges.any(it.kind == .calls && it.from == 'app.nested_bounds' && it.to == 'app.pick')
}

fn test_slice_syntax_on_a_variadic_parameter_calls_array_slice() {
	// `xs ...int` is a `[]int` in the body
	g := slice_graph()
	assert slice_rows(g, 'app.of_variadic') == ['vlib.builtin.array.slice lowered']
}

fn test_a_lowered_edge_carries_the_file_the_call_site_and_the_build_of_the_slice() {
	g := slice_graph()
	plain := g.edges.filter(it.kind == .calls && it.from == 'app.array_of' && it.provenance == .lowered)
	assert plain.len == 1
	assert plain[0].file == 'app/main.v'
	assert plain[0].arg_sites.starts_with('at:')
	assert plain[0].build == ''
	gated := g.edges.filter(it.kind == .calls && it.from == 'app.in_a_build' && it.provenance == .lowered)
	assert gated.len == 1
	assert gated[0].build.contains('windows')
}

fn test_the_call_sites_of_two_slices_are_kept_in_source_order() {
	// the two arrays are of different types, so the walk makes two raw edges, which resolve to
	// the one `array.slice`
	g := slice_graph()
	es := g.edges.filter(it.kind == .calls && it.from == 'app.sliced_two_kinds_of_array')
	assert es.len == 1
	offsets := es[0].arg_sites.split('\x08').filter(it.starts_with('at:')).map(it.all_after('at:').int())
	assert offsets.len == 2
	assert offsets[0] < offsets[1], es[0].arg_sites
}

fn test_a_plain_call_of_a_function_named_like_the_placeholder_is_an_ordinary_call() {
	// only a method call named `__slice` is the placeholder: a function of that name, called
	// plainly, keeps its edge
	g := slice_graph()
	assert g.edges.any(it.kind == .calls && it.from == 'app.calls_a_function_named_like_the_placeholder'
		&& it.to == 'app.__slice' && it.provenance != .lowered)
}

fn test_slice_syntax_leaves_no_edge_when_the_method_is_not_declared() {
	// an array receiver with no `array.slice` in the graph (a project graph without vlib):
	// no edge, and no edge to an empty id
	g := slice_graph_of({
		'vlib/builtin/string.v': slice_string_decl
		'app/main.v':            slice_app
	})
	assert slice_rows(g, 'app.array_of') == []
	assert !g.edges.any(it.kind == .calls && (it.to == '' || it.to.ends_with('.slice')))
	assert slice_rows(g, 'app.string_of') == ['vlib.builtin.string.substr lowered']
}

fn test_explain_marks_a_slice_call_lowered_and_says_what_that_is() {
	g := slice_graph()
	out := g.explain('vlib.builtin.array.slice')
	called_by := out.split('\n').filter(it.starts_with('called by'))[0]
	callers := called_by.all_after(': ').split(', ')
	assert callers.any(it.starts_with('array_of (') && it.contains(') [lowered] at line')), called_by
	assert callers.any(it.starts_with('written (') && it.contains(') [inferred] at line')), called_by
	assert out.contains('^ [lowered] = slice syntax')
	// a symbol no slice reaches has no such note
	assert !g.explain('app.written').contains('[lowered]')
	calls := g.explain('app.array_of').split('\n').filter(it.starts_with('calls'))[0]
	assert calls.contains('slice (vlib/builtin/array.v:') && calls.contains(') [lowered] at line'), calls
}

fn test_the_report_counts_lowered_calls_and_names_the_kind() {
	g := slice_graph()
	report := g.report()
	calls := report.split('\n').filter(it.starts_with('- calls: extracted'))[0]
	assert calls.contains(', lowered '), calls
	assert report.contains('`lowered` = a call the source never writes')
}

fn test_the_exports_give_a_lowered_call_its_own_provenance() {
	g := slice_graph()
	assert g.emit_cypher().contains("{provenance: 'lowered'}")
	assert g.emit_graphml().contains('<data key="e_prov">lowered</data>')
}
