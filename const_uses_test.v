module graphify

import os

// const_graph extracts `files` with the id stages an extract has.
fn const_graph(files map[string]string) Graph {
	mut g := Graph{}
	for rel, src in files {
		syms, edges := extract_v_text(src, rel)
		g.symbols << syms
		g.edges << edges
	}
	disambiguate_ids(mut g)
	separate_member_ids(mut g)
	resolve_edges(mut g)
	return g
}

// const_users is what the graph records of the uses of the constant `id`: one row per
// `references` edge to it, `<from> <lines>`, sorted.
fn const_users(g Graph, id string) []string {
	mut out := g.edges.filter(it.kind == .references && it.to == id).map('${it.from} ${it.lines}')
	out.sort()
	return out
}

fn test_a_constant_has_an_edge_from_each_body_that_uses_it() {
	g := const_graph({
		'a/a.v': "module a

const size = 4

struct Box {
	depth int
}

fn compared(n int) bool {
	return n > size
}

fn in_literal() Box {
	return Box{
		depth: size + 1
	}
}

fn interpolated() string {
	return '\${size}'
}

fn matched(n int) {
	match n {
		size {}
		0...size {}
		else {}
	}
}

fn ranged() []int {
	mut out := []int{len: size}
	for i in 0 .. size {
		out[i] = i
	}
	return out
}

fn received() string {
	return size.str()
}
"
	})
	assert const_users(g, 'a.size') == ['a.compared [10]', 'a.in_literal [15]', 'a.interpolated [20]',
		'a.matched [25, 26]', 'a.ranged [32, 33]', 'a.received [40]']
}

fn test_a_constant_used_in_a_declaration_value_has_an_edge_from_it() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

const twice = size * 2

__global total = size

struct S {
	n int = size
}

enum E {
	first = size
	second
}
'
	})
	assert const_users(g, 'a.size') == ['a.E [14]', 'a.S.n [10]', 'a.total [7]', 'a.twice [5]']
}

fn test_a_constant_sizing_an_array_has_an_edge_wherever_the_type_is_written() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

struct S {
	plain  [size]int
	summed [size + 1]int
	nested [size][size]int
	mapped map[string][size]int
}

fn param(x [size]int) {}

fn result() [size]u8 {
	return [size]u8{}
}

type Buf = [size]u8

fn cast_to(x voidptr) {
	_ := unsafe { &[size]u8(x) }
}

fn generic_is_no_size[T](m map[string]T) Box[string] {}
'
	})
	assert const_users(g, 'a.size') == ['a.Buf [18]', 'a.S [6, 7, 8, 9]', 'a.cast_to [21]',
		'a.param [12]', 'a.result [14, 15]']
	assert g.edges.filter(it.to == 'a.string' || it.to.starts_with('const\x00')).len == 0
}

fn test_the_size_in_an_embedded_structs_type_argument_is_a_use() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

struct Box[T] {
	v T
}

struct S {
	Box[[size]int]
}
'
	})
	assert const_users(g, 'a.size') == ['a.S [10]']
}

fn test_the_size_in_a_receivers_type_argument_is_a_use() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

struct Box[T] {
	v T
}

fn (b Box[[size]int]) show() {}
'
	})
	assert const_users(g, 'a.size') == ['a.Box[[size]int].show [9]']
}

// the id of a `main` file in a folder is the folder's, but its module is still `main`, with
// or without a module clause
fn test_a_constant_a_main_file_in_a_folder_names_through_main_is_a_use() {
	g := const_graph({
		'cmd/one/a.v': 'module main

const size = 4

fn main() {
	println(main.size)
}
'
		'cmd/two/b.v': 'const count = 4

fn main() {
	println(main.count)
}
'
	})
	assert const_users(g, 'cmd.one.size') == ['cmd.one.main [6]']
	assert const_users(g, 'cmd.two.count') == ['cmd.two.main [4]']
}

// `registry.value` is the global's field, and `one.size` in a `main` file is the field of
// the global `one`: `one` is the folder's name, not the module's
fn test_a_name_that_is_not_the_files_module_is_no_way_to_its_constant() {
	g := const_graph({
		'x/held/a.v':  'module registry

struct Record {
	value int
}

__global registry = Record{}

const value = 42

fn read() int {
	return registry.value
}
'
		'cmd/one/b.v': 'module main

const size = 4

__global one = Box{}

fn main() {
	println(one.size)
	println(main.size)
}
'
	})
	assert const_users(g, 'x.held.value') == []
	assert const_users(g, 'cmd.one.size') == ['cmd.one.main [9]']
}

// V reads `registry.value` as the global's field there, in whichever file of the module
// declares it; a bare name is still the constant
fn test_a_global_named_like_its_module_hides_the_way_to_a_constant_through_it() {
	g := const_graph({
		'registry/a.v': 'module registry

__global registry = Record{}

pub const value = 42
'
		'registry/b.v': 'module registry

fn through_global() int {
	return registry.value
}

fn bare() int {
	return value
}
'
		'other/c.v':    'module other

__global count = 0

const limit = 3

fn own() int {
	return other.limit
}
'
		'main.v':       'module main

import registry

fn main() {
	println(registry.value)
}
'
	})
	assert const_users(g, 'registry.value') == ['main.main [6]', 'registry.bare [8]']
	assert const_users(g, 'other.limit') == ['other.own [8]']
}

// a `_test.v` with no module clause is of module `main`, which says nothing about the
// files of the folder that declare another module
fn test_a_main_test_file_in_the_folder_does_not_unhide_a_modules_constant() {
	g := const_graph({
		'registry/a.v':      'module registry

__global registry = Record{}

pub const value = 42

fn through_global() int {
	return registry.value
}
'
		'registry/x_test.v': 'fn test_x() {}
'
	})
	assert const_users(g, 'registry.value') == []
}

// `main.size` sizes an array in a `main` file in a folder, and `a.size` in module `x.a`
// is that module's own, not the constant of another module that ends in `a`
fn test_a_size_named_through_the_files_own_module_is_that_modules() {
	g := const_graph({
		'cmd/one/a.v': 'module main

const size = 4

struct S {
	b [main.size]int
}

fn param(x [main.size]int) {}

fn literal() {
	_ := [main.size]int{}
}
'
		'x/a/b.v':     'module a

const size = 4

struct T {
	b [a.size]int
	// `q` is no import of this file
	c [q.count]int
}
'
		'z/q/d.v':     'module q

pub const count = 6
'
		'y/a/c.v':     'module a

const size = 5
'
	})
	assert const_users(g, 'cmd.one.size') == ['cmd.one.S [6]', 'cmd.one.literal [12]',
		'cmd.one.param [9]']
	assert const_users(g, 'x.a.size') == ['x.a.T [6]']
	assert const_users(g, 'y.a.size') == []
	assert const_users(g, 'z.q.count') == []
}

// V compiles the tests of a folder named unlike their module, and reads the module's name
fn test_a_files_own_name_is_its_module_clauses_not_its_folders() {
	g := const_graph({
		'held/a.v':  'module registry

const value = 42

fn read() int {
	return registry.value
}
'
		'other/b.v': 'module registry

__global registry = Record{}

const limit = 3

fn read() int {
	return registry.limit
}
'
	})
	assert const_users(g, 'held.value') == ['held.read [6]']
	assert const_users(g, 'other.limit') == []
}

// a candidate is told by its prefix, which no name written in the source can begin with
fn test_a_reference_to_a_name_that_starts_as_the_candidate_prefix_stays() {
	g := const_graph({
		'cli/c.v': 'module cli

pub struct Foo {}
'
		'a/a.v':   'module a

import cli

fn takes(x cli.Foo) {}
'
	})
	assert g.edges.filter(it.from == 'a.takes' && it.kind == .references).map(it.to) == [
		'cli.Foo',
	]
}

// a type an enum's value names has no edge from the enum
fn test_an_enum_has_edges_only_to_the_constants_its_values_name() {
	g := const_graph({
		'a/a.v': 'module a

const base = 1

struct Foo {
	x int
}

enum Color {
	red = base + int(sizeof(Foo))
}
'
	})
	assert g.edges.filter(it.from == 'a.Color').map(it.to) == ['a.base']
}

// V3 writes a fixed array parameter of a function type as `x[size] int`
fn test_a_size_of_a_named_parameter_of_a_function_type_is_a_use() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

type Alias = fn (x [size]int)

struct S {
	cb fn (a int, b [size][size]int) = unsafe { nil }
}

fn takes(cb fn (mut c [size]int)) {}

fn gives() ?fn (x [size]int) {
	return none
}
'
	})
	assert const_users(g, 'a.size') == ['a.Alias [5]', 'a.S [8]', 'a.gives [13]', 'a.takes [11]']
}

fn test_only_a_sizing_bracket_is_read_in_a_function_types_parameters() {
	assert size_names('fn(x[k] int)') == ['k']
	assert size_names('fn(a int, b[m.k] [n]u8)') == ['m.k', 'n']
	assert size_names('fn(x[sizeof([n]int)] int)') == ['sizeof', 'n', 'int']
	assert size_names('fn(x Box[Foo], m map[string]int) Box[Foo]') == []
}

// V rejects `import m { picked }` of a constant; graphify reads it all the same, and the
// row pins that a selected name is looked up in its module.
fn test_a_constant_of_an_imported_module_has_an_edge_however_it_is_named() {
	g := const_graph({
		'm/m.v':               'module m

pub const big = 10

pub const picked = 20
'
		'builtin/int.v':       'module builtin

pub const top = 30
'
		'a/a.v':               'module a

import m
import m as other
import m { picked }

fn qualified() int {
	return m.big + other.big
}

fn selected() int {
	return picked
}

fn from_builtin() int {
	return top
}

fn sized(x [m.big]int) {
	_ := [other.big]u8{}
	_ := [picked]u8{}
}
'
		'stranger/stranger.v': 'module stranger

pub const lonely = 40
'
		'b/b.v':               'module b

fn unimported() int {
	return lonely
}
'
	})
	assert const_users(g, 'm.big') == ['a.qualified [8]', 'a.sized [19, 20]']
	assert const_users(g, 'm.picked') == ['a.selected [12]', 'a.sized [21]']
	assert const_users(g, 'builtin.top') == ['a.from_builtin [16]']
	assert const_users(g, 'stranger.lonely') == []
}

fn test_a_selected_function_is_no_constant_of_its_name() {
	g := const_graph({
		'm/m.v':         'module m

pub fn top() {}
'
		'builtin/int.v': 'module builtin

pub const top = 30
'
		'a/a.v':         'module a

import m { top }

fn run(f fn ()) {}

fn passed() {
	run(top)
}
'
	})
	assert const_users(g, 'builtin.top') == []
}

fn test_a_local_that_hides_a_constant_is_no_use_of_it() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

fn two() (int, int) {
	return 1, 2
}

fn param(size int) int {
	return size
}

fn declared() int {
	size := 9
	return size
}

fn multi() int {
	size, b := two()
	return size + b
}

fn counted() {
	for size := 0; size < 3; size++ {
		println(size)
	}
}

fn iterated(xs []int) {
	for size in xs {
		println(size)
	}
	for i, size in xs {
		println(size + i)
	}
}

fn guarded(m map[string]int) int {
	if size := m["x"] {
		return size
	}
	return 0
}

fn lambdas(xs []int) []int {
	return xs.map(|size| size + 1)
}

fn literal() {
	f := fn (size int) int {
		return size
	}
	local := 1
	g := fn [local] (size int) int {
		return size + local
	}
	println(f(g(1)))
}

fn selected(ch chan int) {
	select {
		size := <-ch {
			println(size)
		}
	}
}

struct S {
	size int
}

fn (size S) received() int {
	return size.size
}

fn field_name() S {
	return S{
		size: 1
	}
}

fn still_the_constant() int {
	n := size
	return n
}
'
	})
	assert const_users(g, 'a.size') == ['a.still_the_constant [83]']
}

fn test_the_right_side_of_a_shadowing_declaration_is_a_use() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

fn doubled() int {
	size := size * 2
	return size
}
'
	})
	assert const_users(g, 'a.size') == ['a.doubled [6]']
}

fn test_a_test_files_constant_is_its_own() {
	g := const_graph({
		'a/a_test.v': 'module a

const helper = 1

fn test_it() {
	assert helper == 1
}
'
		'a/a.v':      'module a

fn other() int {
	return helper
}
'
	})
	assert const_users(g, 'a.helper') == ['a.test_it [6]']
}

fn test_a_constant_declared_in_several_programs_is_linked_in_neither() {
	g := const_graph({
		'one.v': 'module main

const size = 1

fn main() {
	println(size)
}
'
		'two.v': 'module main

const size = 2

fn main() {
	println(size)
}
'
	})
	assert g.edges.filter(it.kind == .references).len == 0
}

fn test_a_constant_declared_once_per_platform_takes_each_use_once() {
	g := const_graph({
		'a/a_windows.c.v': 'module a

const sep = 1
'
		'a/a_nix.c.v':     'module a

const sep = 2
'
		'a/a.v':           'module a

fn joined() int {
	return sep
}
'
	})
	assert const_users(g, 'a.sep') == ['a.joined [4]']
}

fn test_a_called_constant_stays_a_call_alone() {
	g := const_graph({
		'a/a.v': 'module a

const handlers = [fn () int {
	return 1
}]

fn run() int {
	return handlers[0]()
}

fn passed() {
	println(handlers)
}
'
	})
	assert g.edges.filter(it.from == 'a.run' && it.to == 'a.handlers').map(it.kind) == [
		EdgeKind.calls,
	]
	assert const_users(g, 'a.handlers') == ['a.passed [12]']
}

fn test_explain_lists_the_users_of_a_constant_with_their_lines() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

fn compared(n int) bool {
	return n > size || n < -size
}
'
	})
	assert g.explain('size').contains('referenced by : compared (a/a.v:5) at line 6')
}

fn test_a_called_constant_of_a_function_type_is_no_second_use() {
	g := const_graph({
		'a/a.v': 'module a

const handler = fn () {}

fn run() {
	handler()
}
'
	})
	assert g.edges.filter(it.from == 'a.run' && it.to == 'a.handler').map(it.kind) == [
		EdgeKind.calls,
	]
}

fn test_a_name_that_is_a_module_or_a_local_is_read_as_that() {
	g := const_graph({
		'm/m.v': 'module m

pub const big = 10
'
		'a/a.v': 'module a

import m

const m = 1

struct Foo {
	big int
}

fn module_named() int {
	return m.big
}

fn local_named(m Foo) int {
	return m.big
}
'
	})
	assert const_users(g, 'a.m') == []
	assert const_users(g, 'm.big') == ['a.module_named [12]']
}

fn test_only_a_size_in_a_type_is_a_use() {
	g := const_graph({
		'a/a.v': 'module a

const word = 1

const x10 = 2

struct S {
	keyed map[word]int
	boxed Box[word]
	hexed [0x10]int
	held  struct {
		inner [word]int
	}
}
'
	})
	assert const_users(g, 'a.word') == ['a.S [11]']
	assert const_users(g, 'a.x10') == []
}

fn test_a_size_in_a_global_or_an_interface_is_a_use() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

__global buffer [size]u8

interface Reader {
	held [size]u8
	mapped map[string][size]u8
	read(into [size]u8)
	peek() [size]u8
}
'
	})
	assert const_users(g, 'a.size') == ['a.Reader [8, 9]', 'a.Reader.peek [11]', 'a.Reader.read [10]',
		'a.buffer [5]']
}

fn test_a_programs_constant_is_not_anothers_to_use() {
	g := const_graph({
		'one.v': 'module main

const lonely = 1

fn main() {
	println(lonely)
}
'
		'two.v': 'module main

fn main() {
	println(lonely)
}
'
		'b/b.v': 'module b

import main

fn imported() int {
	return main.lonely
}
'
	})
	assert const_users(g, 'main.lonely') == ['main.main@one.v [6]']
}

fn test_a_constant_two_test_files_declare_is_linked_in_neither() {
	g := const_graph({
		'a/one_test.v': 'module a

const helper = 1

fn test_one() {
	assert helper == 1
}
'
		'a/two_test.v': 'module a

const helper = 2

fn test_two() {
	assert helper == 2
}
'
	})
	assert g.edges.filter(it.kind == .references).len == 0
}

fn test_a_copy_of_v_in_the_tree_keeps_its_constants_to_itself() {
	g := const_graph({
		'one/vlib/builtin/a.v': 'module builtin

pub const top = 1
'
		'one/app/app.v':        'module app

fn used() int {
	return top
}
'
		'two/vlib/builtin/b.v': 'module builtin

pub fn two_has_none() {}
'
		'two/app/app.v':        'module app

fn used() int {
	return top
}
'
	})
	assert g.edges.filter(it.kind == .references && it.to.ends_with('.top')).map(it.from) == ['one.app.used']
}

fn test_the_size_of_a_filled_fixed_array_literal_is_a_use() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

fn filled() {
	_ := [size]int[1, 2, 3, 4]
}
'
	})
	assert const_users(g, 'a.size') == ['a.filled [6]']
}

fn test_a_layered_graph_lists_the_projects_and_vlibs_uses_of_a_vlib_constant() {
	vlib := {
		'vlib/math/const.v': 'module math

pub const pi = 3
'
		'vlib/math/area.v':  'module math

fn area() f64 {
	return pi
}
'
	}
	mut files := vlib.clone()
	files['proj.v'] = 'module main

import math

fn show() f64 {
	return math.pi
}
'
	mut project := const_graph(files)
	// as an extract with the library keeps the project's own, and what it reaches apart
	project.library.roots['vlib'] = os.vtmp_dir()
	project.library.symbols = project.symbols.filter(it.id == 'vlib.math.pi')
	project.symbols = project.symbols.filter(it.file == 'proj.v')
	project.edges = project.edges.filter(it.file != 'vlib/math/area.v')
	g := layer_graph(project, const_graph(vlib))
	got := g.explain('vlib.math.pi')
	assert got.contains('show (proj.v:5) at line 6'), got
	assert got.contains('area (vlib/math/area.v:3) [library] at line 4'), got
}

fn test_a_constant_named_through_its_own_module_is_a_use() {
	g := const_graph({
		'm/m.v':  'module m

pub const size = 4

fn qualified() int {
	return m.size
}
'
		'main.v': 'module main

const top = 1

fn main() {
	println(main.top)
}
'
	})
	assert const_users(g, 'm.size') == ['m.qualified [6]']
	assert const_users(g, 'main.top') == ['main.main [6]']
}

fn test_a_use_picked_among_same_named_constants_is_inferred() {
	g := const_graph({
		'a/a.v': 'module a

const size = 1

const only = 2

fn use() int {
	return size + only
}
'
		'b/b.v': 'module b

const size = 3
'
	})
	got := g.edges.filter(it.from == 'a.use' && it.to.starts_with('a.')).map('${it.to} ${it.provenance}')
	assert got == ['a.size inferred', 'a.only extracted']
}

fn test_a_name_qualified_by_its_own_module_is_not_builtins() {
	g := const_graph({
		'builtin/int.v': 'module builtin

pub const top = 30
'
		'a/a.v':         'module a

fn use() int {
	return a.top
}
'
	})
	assert const_users(g, 'builtin.top') == []
}

fn test_a_match_branch_on_an_array_type_uses_the_constant_that_sizes_it() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

type Sum = []int | [size]int

fn kind(x Sum) {
	match x {
		[size]int {}
		else {}
	}
}
'
	})
	assert const_users(g, 'a.size') == ['a.Sum [5]', 'a.kind [9]']
}

fn test_every_value_of_an_enum_is_read_for_constants() {
	g := const_graph({
		'a/a.v': 'module a

const low = 1

const high = 9

enum E {
	first  = low
	middle = 5
	last   = high
}
'
	})
	assert const_users(g, 'a.low') == ['a.E [8]']
	assert const_users(g, 'a.high') == ['a.E [10]']
}

fn test_a_main_programs_constant_is_seen_from_its_other_files() {
	// one `main` in the folder: its files are one program
	one := const_graph({
		'p/main.v':   'module main

fn main() {
	println(size)
}
'
		'p/consts.v': 'module main

const size = 4
'
	})
	assert const_users(one, 'p.size') == ['p.main [4]']
	// no `main` at all: only a test is built with the files beside it
	none_ := const_graph({
		'p/use.v':      'module main

fn shown() {
	println(size)
}
'
		'p/use_test.v': 'module main

fn test_it() {
	assert size == 4
}
'
		'p/consts.v':   'module main

const size = 4
'
	})
	assert const_users(none_, 'p.size') == ['p.test_it [4]']
	// two programs in the folder: a test is built with neither one's files
	two := const_graph({
		'p/one.v':      'module main

fn main() {}
'
		'p/two.v':      'module main

fn main() {}
'
		'p/use_test.v': 'module main

fn test_it() {
	assert size == 4
}
'
		'p/consts.v':   'module main

const size = 4
'
	})
	assert const_users(two, 'p.size') == []
}

fn test_every_name_a_multi_value_declaration_declares_is_no_use() {
	g := const_graph({
		'a/a.v': 'module a

const mid = 1

const last = 2

fn three() (int, int, int) {
	return 1, 2, 3
}

fn run() int {
	first, mid, last := three()
	return first + mid + last
}
'
	})
	assert const_users(g, 'a.mid') == []
	assert const_users(g, 'a.last') == []
}

fn test_a_field_named_like_a_module_is_not_the_module() {
	g := const_graph({
		'm/m.v': 'module m

pub const big = 10
'
		'a/a.v': 'module a

import m

struct Inner {
	big int
}

struct Holder {
	m Inner
}

fn field(h Holder) int {
	return h.m.big
}
'
	})
	assert const_users(g, 'm.big') == []
}

fn test_a_called_constant_of_an_imported_module_stays_a_call_alone() {
	g := const_graph({
		'm/m.v': 'module m

pub const hook = fn () {}
'
		'a/a.v': 'module a

import m

fn run() {
	m.hook()
}
'
	})
	assert const_users(g, 'm.hook') == []
}

fn test_a_function_passed_by_name_is_no_constant() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

fn double(n int) int {
	return n * 2
}

fn run() []int {
	return [size].map(double)
}
'
	})
	assert g.edges.filter(it.kind == .references && it.to == 'a.double').len == 0
}

fn test_every_constant_of_one_type_is_found() {
	g := const_graph({
		'a/a.v': 'module a

const low = 2

const high = 3

fn two_sizes() {
	_ := [low][high]int{}
}

fn anonymous() {
	_ := struct {
		a [low]int
		b [high]int
	}{}
}

struct S {
	nested struct {
		a [low]int
		b [high]int
	}
}
'
	})
	assert const_users(g, 'a.low') == ['a.S [19]', 'a.anonymous [13]', 'a.two_sizes [8]']
	assert const_users(g, 'a.high') == ['a.S [19]', 'a.anonymous [14]', 'a.two_sizes [8]']
}

fn test_the_names_sizing_an_array_are_read_from_its_type() {
	assert size_names('[max_size]int') == ['max_size']
	assert size_names('[_size]int') == ['_size']
	assert size_names('[rows + m.cols_2]int') == ['rows', 'm.cols_2']
	assert size_names('Box_[T]') == []
	assert size_names('[0x10]int') == []
	assert size_names(']') == []
}

fn test_a_program_that_declares_a_constant_twice_in_one_file_still_links_it() {
	g := const_graph({
		'p/main.v': 'module main

$if windows {
	const sep = 1
} $else {
	const sep = 2
}

fn main() {
	println(sep)
}
'
	})
	assert const_users(g, 'p.sep') == ['p.main [10]']
}

fn test_a_qualified_name_its_module_does_not_declare_is_linked_to_no_other() {
	g := const_graph({
		'm/m.v':               'module m

pub const other = 1
'
		'stranger/stranger.v': 'module stranger

pub const big = 10
'
		'a/a.v':               'module a

import m

fn run() int {
	return m.big
}
'
	})
	assert const_users(g, 'stranger.big') == []
}

fn test_a_program_in_a_folder_named_builtin_gives_nobody_its_constants() {
	g := const_graph({
		'x/builtin/main.v': 'module main

const top = 1

fn main() {}
'
		'a/a.v':            'module a

fn run() int {
	return top
}
'
	})
	assert g.edges.filter(it.kind == .references && it.to.ends_with('.top')).len == 0
}

fn test_the_lines_of_an_enums_uses_are_in_order() {
	g := const_graph({
		'a/a.v': 'module a

const size = 4

enum E {
	first = size
	last  = size + 1
}
'
	})
	assert const_users(g, 'a.size') == ['a.E [6, 7]']
}

fn test_a_size_in_a_function_types_parameters_is_a_use_of_the_alias() {
	g := const_graph({
		'a/a.v': 'module a

const rows = 4

const cols = 2

type Bare = fn ([rows * 2]u8)

type Two = fn ([cols + 1]int, int) [rows - 1]u8

type Sum = [cols * 3]int | string
'
	})
	assert const_users(g, 'a.rows') == ['a.Bare [7]', 'a.Two [9]']
	assert const_users(g, 'a.cols') == ['a.Sum [11]', 'a.Two [9]']
}

fn test_a_constant_of_a_submodule_named_as_it_makes_the_link_inferred() {
	// the ids are a.size and a.size.x.size: the one begins the other
	g := const_graph({
		'a/a.v':        'module a

const size = 1

fn used() int {
	return size
}
'
		'a/size/x/s.v': 'module x

const size = 2
'
	})
	assert const_users(g, 'a.size') == ['a.used [6]']
	found := g.edges.filter(it.to == 'a.size' && it.kind == .references)
	assert found.len == 1
	assert found[0].provenance == .inferred
}

fn test_a_constant_whose_id_begins_as_a_shared_one_is_still_linked() {
	g := const_graph({
		'one.v': 'module main

const size = 1

fn main() {}
'
		'two.v': 'module main

const size = 2

const size_max = 3

fn main() {
	println(size_max)
}
'
	})
	assert const_users(g, 'main.size_max') == ['main.main@two.v [8]']
}

fn test_an_import_wins_over_the_modules_own_name() {
	// V rejects such an import, so this only pins which one is read
	g := const_graph({
		'x/a/x.v': 'module a

pub const size = 1
'
		'a/a.v':   'module a

import x.a

const size = 2

fn used() int {
	return a.size
}
'
	})
	assert const_users(g, 'x.a.size') == ['a.used [8]']
	assert const_users(g, 'a.size') == []
}

fn test_a_modules_own_constant_wins_over_builtins() {
	g := const_graph({
		'builtin/int.v': 'module builtin

pub const top = 1
'
		'a/a.v':         'module a

const top = 2

fn used() int {
	return top
}
'
	})
	assert const_users(g, 'a.top') == ['a.used [6]']
	assert const_users(g, 'builtin.top') == []
}

fn test_a_constant_sizing_an_array_in_a_nested_anonymous_struct_is_used() {
	g := const_graph({
		'a/a.v': 'module a

const deep = 2

struct Outer {
	mid struct {
		low struct {
			cells [deep]int
		}
	}
}
'
	})
	assert const_users(g, 'a.deep').len == 1
}
