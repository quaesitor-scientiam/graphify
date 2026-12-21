module graphify

import os

// field_uses_of is what the graph records of the uses of the field `id`, one row per edge,
// sorted: `reads app.f [3, 9]`, and `[$if windows]` after it for a use only that build makes.
fn field_uses_of(g Graph, id string) []string {
	mut rows := g.edges.filter(it.is_field_use() && it.provenance != .undeclared && it.to == id).map(use_row(it))
	rows.sort()
	return rows
}

// unplaced_uses_of is the same for the uses of a name whose struct isn't known.
fn unplaced_uses_of(g Graph, name string) []string {
	mut rows := g.edges.filter(it.is_field_use() && it.provenance == .undeclared && it.to == name).map(use_row(it))
	rows.sort()
	return rows
}

fn use_row(e Edge) string {
	build := if e.build == '' { '' } else { ' [\$if ${e.build}]' }
	return '${e.kind} ${e.from} ${e.lines}${build}'
}

// graph_of_uses extracts `files` with the id stages an extract has.
fn graph_of_uses(files map[string]string) Graph {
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

const uses_builtin = 'module builtin

pub struct array {
pub:
	len int
}

pub fn (mut a array) clear() {}

pub fn (a array) clone() array {
	return a
}

pub struct map {
pub:
	len int
}

pub fn (mut m map) delete(key voidptr) {}

pub struct string {
pub:
	len int
}
'

fn test_a_read_and_a_write_of_a_field_are_told_apart() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct App {
mut:
	gen   int
	other int
}

fn (mut app App) bump() {
	app.gen++
	app.gen = 3
	app.gen += app.other
}

fn (app &App) fresh(n int) bool {
	return n == app.gen
		&& app.gen > 0
}
'
	})
	assert field_uses_of(g, 'app.App.gen') == ['reads app.App.fresh [16, 17]',
		'writes app.App.bump [10, 11, 12]']
	assert field_uses_of(g, 'app.App.other') == ['reads app.App.bump [12]']
}

fn test_a_use_goes_to_the_struct_its_receiver_has() {
	// two structs with a field of one name: only the receiver's type says which is meant
	g := graph_of_uses({
		'lib/lib.v': 'module lib

pub struct Node {
pub mut:
	pos int
}

pub struct Tok {
pub mut:
	pos  int
	node Node
}

pub fn make() Tok {
	return Tok{}
}
'
		'app/app.v': 'module app

import lib

fn param(n lib.Node) int {
	return n.pos
}

fn result() int {
	t := lib.make()
	return t.pos
}

fn chain(ts []lib.Tok) int {
	for t in ts {
		return t.node.pos
	}
	return ts[0].pos
}
'
	})
	assert field_uses_of(g, 'lib.Node.pos') == ['reads app.chain [16]', 'reads app.param [6]']
	assert field_uses_of(g, 'lib.Tok.pos') == ['reads app.chain [18]', 'reads app.result [11]']
	assert field_uses_of(g, 'lib.Tok.node') == ['reads app.chain [16]']
}

fn test_a_field_set_in_a_struct_literal_is_written() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Foo {
	a int
	b int
}

const origin = Foo{
	a: 1
}

fn make(f Foo) &Foo {
	return &Foo{
		...f
		b: f.a
	}
}
'
	})
	assert field_uses_of(g, 'app.Foo.a') == ['reads app.make [15]', 'writes app.origin [9]']
	assert field_uses_of(g, 'app.Foo.b') == ['writes app.make [15]']
}

fn test_every_way_to_change_a_field_in_place_is_a_write() {
	g := graph_of_uses({
		'vlib/builtin/b.v': uses_builtin
		'app/app.v':        'module app

struct App {
mut:
	list  []int
	table map[string]int
	a     int
	b     int
}

fn push(mut app App) {
	app.list << 1
}

fn index(mut app App) {
	app.list[0] = 2
	app.table["k"]++
}

fn several(mut app App) {
	app.a, app.b = app.b, app.a
}

fn from_call(mut app App) {
	app.a, app.b = pair()
}

fn pair() (int, int) {
	return 1, 2
}

fn passed(mut app App) {
	change(mut app.list)
}

fn change(mut l []int) {}

fn method(mut app App) {
	app.list.clear()
	app.table.delete("k")
}

fn loop(mut app App) {
	for mut x in app.list {
		x = 1
	}
}

fn only_read(app App) int {
	c := app.list.clone()
	d := app.a << 2
	for x in app.list {
		return x + d + c.len
	}
	return app.table["k"]
}
'
	})
	assert field_uses_of(g, 'app.App.list') == ['reads app.only_read [50, 52]', 'writes app.index [16]',
		'writes app.loop [44]', 'writes app.method [39]', 'writes app.passed [33]',
		'writes app.push [12]']
	assert field_uses_of(g, 'app.App.table') == ['reads app.only_read [55]', 'writes app.index [17]',
		'writes app.method [40]']
	assert field_uses_of(g, 'app.App.a') == ['reads app.only_read [51]', 'reads app.several [21]',
		'writes app.from_call [25]', 'writes app.several [21]']
	assert field_uses_of(g, 'app.App.b') == ['reads app.several [21]', 'writes app.from_call [25]',
		'writes app.several [21]']
}

fn test_a_method_of_the_projects_own_says_whether_it_changes_the_field() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Cache {
mut:
	n int
}

fn (mut c Cache) reset() {}

fn (c &Cache) size() int {
	return 0
}

struct App {
mut:
	cache Cache
}

fn drop(mut app App) {
	app.cache.reset()
}

fn look(app App) int {
	return app.cache.size()
}
'
	})
	assert field_uses_of(g, 'app.App.cache') == ['reads app.look [24]', 'writes app.drop [20]']
}

fn test_a_field_of_an_embedded_struct_is_the_embedded_structs() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Base {
	id int
}

struct User {
	Base
}

type Account = User

fn own(u User) int {
	return u.id
}

fn aliased(a Account) int {
	return a.id
}

fn through(u User) int {
	return u.Base.id
}
'
	})
	assert field_uses_of(g, 'app.Base.id') == ['reads app.aliased [18]', 'reads app.own [14]',
		'reads app.through [22]']
}

fn test_a_field_every_variant_has_is_read_on_each() {
	// `s.pos` of a sum type reads whichever variant the value holds, so it is a use of each
	g := graph_of_uses({
		'app/app.v': 'module app

struct Aa {
	pos int
	own int
}

struct Bb {
	pos int
}

type Sum = Aa | Bb

fn shared_field(s Sum) int {
	return s.pos
}

fn narrowed(s Sum) int {
	if s is Aa {
		return s.own + s.pos
	}
	return 0
}
'
	})
	assert field_uses_of(g, 'app.Aa.pos') == ['reads app.narrowed [20]', 'reads app.shared_field [15]']
	assert field_uses_of(g, 'app.Bb.pos') == ['reads app.shared_field [15]']
	assert field_uses_of(g, 'app.Aa.own') == ['reads app.narrowed [20]']
}

fn test_a_use_whose_struct_is_unknown_is_kept_as_not_placed() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Foo {
	name string
}

fn known(f Foo) string {
	return f.name
}

fn unknown() string {
	x := missing()
	return x.name
}

fn generic[T](v T) string {
	return v.name
}

@[params]
struct Conf {
	name string
}

fn configured(c Conf) {}

fn short_form() {
	configured(name: "a")
}
'
	})
	assert field_uses_of(g, 'app.Foo.name') == ['reads app.known [8]']
	assert unplaced_uses_of(g, 'name') == ['reads app.generic [17]', 'reads app.unknown [13]',
		'writes app.short_form [28]']
}

fn test_what_looks_like_a_field_and_is_none_makes_no_use() {
	g := graph_of_uses({
		'vlib/builtin/b.v': uses_builtin
		'os/os.v':          'module os

pub const args = ["a"]

pub enum Signal {
	int
}
'
		'app/app.v':        'module app

import os

enum Color {
	red
}

struct Foo {
	n int
}

fn (f Foo) show() {}

fn run(f Foo, s string, xs []int, m map[string]int) int {
	a := os.args
	b := Color.red
	c := os.Signal.int
	own := app.Color.red
	made := main.Color.from
	limit := app.limit
	d := f.show
	f.show()
	return s.len + xs.len + m.len + a.len
}
'
	})
	uses := g.edges.filter(it.is_field_use())
	assert uses == [], uses.map('${it.to} ${use_row(it)}').str()
}

fn test_a_use_only_one_build_makes_keeps_its_condition() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Foo {
mut:
	n int
	m int
}

fn run(mut f Foo) int {
	\$if windows {
		f.n = 1
		f.m = 1
	}
	f.m = 2
	return 0
}
'
	})
	assert field_uses_of(g, 'app.Foo.n') == ['writes app.run [11] [\$if windows]']
	assert field_uses_of(g, 'app.Foo.m') == ['writes app.run [12, 14]']
}

fn test_a_name_two_programs_declare_keeps_each_ones_uses_apart() {
	src := 'module main

struct Conf {
	n int
}

fn show(c Conf) int {
	return c.n
}

fn main() {}
'
	g := graph_of_uses({
		'tools/a.v': src
		'tools/b.v': src
	})
	for f in ['tools/a.v', 'tools/b.v'] {
		id := g.symbols.filter(it.kind == .field && it.file == f)[0].id
		from := g.symbols.filter(it.name == 'show' && it.file == f)[0].id
		assert field_uses_of(g, id) == ['reads ${from} [8]']
	}
}

const explain_src = 'module app

struct App {
mut:
	gen  int
	idle int
}

fn (mut app App) bump() {
	app.gen++
}

fn (app &App) fresh() bool {
	return app.gen > 0
		|| app.gen < 9
}

fn unknown() int {
	x := missing()
	return x.gen
}
'

fn test_explain_lists_who_reads_and_who_changes_a_field() {
	g := graph_of_uses({
		'app/app.v': explain_src
	})
	text := g.explain('App.gen')
	assert text.contains('read by       : fresh (app/app.v:13) at lines 14, 15'), text
	assert text.contains('changed by    : bump (app/app.v:9) at line 10'), text
	assert text.contains('not placed    : 1 more use of a `.gen` whose struct could not be worked out: unknown (app/app.v:18) at line 20'), text
	assert g.report().contains('- reads and writes: 2 placed on a field, 1 not placed'), g.report()
	idle := g.explain('App.idle')
	assert idle.contains('used by       : nothing found'), idle
	// the function's own summary stays as it was
	bump := g.explain('bump')
	assert !bump.contains('changed') && !bump.contains('gen (app'), bump
}

fn test_explain_says_when_a_graph_has_no_field_uses() {
	// one written before they were recorded must not read as "nobody uses this"
	mut g := graph_of_uses({
		'app/app.v': explain_src
	})
	g.edges = g.edges.filter(!it.is_field_use())
	text := g.explain('App.gen')
	assert !text.contains('used by') && !text.contains('read by'), text
}

fn test_explain_says_that_uses_of_a_builtin_containers_field_are_not_recorded() {
	g := graph_of_uses({
		'vlib/builtin/b.v': uses_builtin
		'app/app.v':        explain_src
	})
	id := g.symbols.filter(it.kind == .field && it.parent.ends_with('.string'))[0].id
	text := g.explain(id)
	assert text.contains('used by       : not recorded for a string, an array or a map'), text
}

fn test_field_uses_change_no_other_answer() {
	// path, query, neighbors, communities and the exports read the index's edges and
	// adjacency: neither has a field use, so each answers as it does without them
	with := graph_of_uses({
		'app/app.v': explain_src
	})
	mut without := with
	without.edges = with.edges.filter(!it.is_field_use())
	assert with.edges.len > without.edges.len
	a := with.index()
	b := without.index()
	assert a.edges == b.edges
	assert a.adj == b.adj
	assert with.query('gen', 2000, false) == without.query('gen', 2000, false)
	assert with.neighbor_names('App.gen') == without.neighbor_names('App.gen')
	assert with.path_between('bump', 'App.gen') == without.path_between('bump', 'App.gen')
	assert with.explain('bump') == without.explain('bump')
}

fn test_a_projects_use_of_a_library_field_keeps_the_field() {
	base := os.join_path(os.vtmp_dir(), 'graphify_field_uses_library_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	for rel, src in {
		'v/vlib/http/http.v': 'module http

pub struct Response {
pub mut:
	body   string
	unused int
}

pub fn get() Response {
	mut r := Response{}
	r.body = "x"
	return r
}
'
		'proj/v.mod':         "Module {\n\tname: 'proj'\n}\n"
		'proj/main.v':        'module main

import http

fn main() {
	r := http.get()
	println(r.body)
}
'
	} {
		path := os.join_path(base, rel)
		os.mkdir_all(os.dir(path))!
		os.write_file(path, src)!
	}
	g, _ := build_graph_with_library(os.join_path(base, 'proj'), '', os.join_path(base, 'out'), LibraryRoots{
		vroot: os.real_path(os.join_path(base, 'v'))
	})
	uses := g.edges.filter(it.is_field_use()).map('${it.to} ${use_row(it)}')
	// the library's own body is not the project's, so its write is not recorded
	assert uses == ['vlib.http.Response.body reads main.main [7]'], uses.str()
	kept := g.library.symbols.filter(it.kind == .field).map(it.id)
	assert kept == ['vlib.http.Response.body'], kept.str()
	text := g.explain('vlib.http.Response.body')
	assert text.contains('read by       : main (main.v:5) at line 7'), text
}

fn test_a_merged_graph_keeps_its_field_uses() {
	g := graph_of_uses({
		'app/app.v': explain_src
	})
	m := merge_graphs([g, g], ['one', 'two'])
	text := m.explain('one::app.App.gen')
	assert text.contains('changed by    : bump (app/app.v:9) at line 10'), text
	// the other graph's use of the name is not this one's
	assert text.contains('not placed    : 1 more use of'), text
}

fn test_a_change_reaches_the_field_through_an_index_or_parentheses() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct App {
mut:
	rows [][]int
	a    int
	b    int
	c    int
}

fn change(mut l []int) {}

fn row(mut app App) {
	change(mut app.rows[0])
}

fn wrapped(mut app App) {
	(app.a) = 1
}

fn three(mut app App) {
	app.a, app.b, app.c = triple()
}

fn triple() (int, int, int) {
	return 1, 2, 3
}
'
	})
	assert field_uses_of(g, 'app.App.rows') == ['writes app.row [14]']
	assert field_uses_of(g, 'app.App.a') == ['writes app.three [22]', 'writes app.wrapped [18]']
	assert field_uses_of(g, 'app.App.b') == ['writes app.three [22]']
	assert field_uses_of(g, 'app.App.c') == ['writes app.three [22]']
}

fn test_a_name_that_is_no_value_makes_no_unplaced_use() {
	// none of these has a struct to look for, so none may be counted as not placed
	g := graph_of_uses({
		'vlib/builtin/b.v': uses_builtin
		'app/app.v':        'module app

type Names = []string

struct Base {
	id int
}

struct User {
	Base
}

fn sizes(n Names) int {
	return n.len
}

fn type_name[T](v T) string {
	return T.name + typeof(v).name
}

fn from_c() int {
	return C.errno
}

fn unknown_call() {
	x := missing()
	x.name()
}

fn embedded(u User) Base {
	return u.Base
}
'
	})
	uses := g.edges.filter(it.is_field_use())
	assert uses == [], uses.map('${it.to} ${use_row(it)}').str()
}

fn test_a_narrowed_variable_reads_the_field_of_its_declared_type() {
	// the type it is narrowed to isn't in the graph, the interface it is declared as is
	g := graph_of_uses({
		'app/app.v': 'module app

interface Named {
	id int
}

fn show(n Named) int {
	if n is Elsewhere {
		return n.id
	}
	return 0
}
'
	})
	assert field_uses_of(g, 'app.Named.id') == ['reads app.show [9]']
}

fn test_one_function_reading_a_field_through_two_values_is_one_edge() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Foo {
	n int
}

fn make() Foo {
	return Foo{}
}

fn both(f Foo) int {
	a := f.n
	g := make()
	return a + g.n
}
'
	})
	assert field_uses_of(g, 'app.Foo.n') == ['reads app.both [12, 14]']
}

fn test_a_graph_without_calls_has_no_field_uses() {
	base := os.join_path(os.vtmp_dir(), 'graphify_field_uses_no_calls_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	os.mkdir_all(base)!
	os.write_file(os.join_path(base, 'app.v'), explain_src)!
	assert build_graph(Options{ root: base }).edges.any(it.is_field_use())
	assert !build_graph(Options{ root: base, with_calls: false }).edges.any(it.is_field_use())
}

fn test_explain_lists_at_most_ten_uses_it_could_not_place() {
	mut src := 'module app\n\nstruct Foo {\n\tn int\n}\n'
	for i in 0 .. 12 {
		src += '\nfn f${i}() int {\n\tx := missing()\n\treturn x.n\n}\n'
	}
	text := graph_of_uses({
		'app/app.v': src
	}).explain('Foo.n')
	assert text.contains('not placed    : 12 more uses of a `.n`'), text
	assert text.contains('(+2 more)'), text
}

fn test_a_layered_graph_lists_vlibs_uses_of_vlibs_fields_only() {
	base := graph_of_uses({
		'vlib/lib/lib.v':      'module lib

pub struct Conf {
pub mut:
	name string
}

pub fn (mut c Conf) set() {
	c.name = "x"
}

fn unknown() string {
	x := missing()
	return x.name
}
'
		'vlib/lib/lib_test.v': 'module lib

fn test_conf(c Conf) {
	assert c.name == ""
}
'
	})
	mut project := graph_of_uses({
		'proj.v': 'module main

struct Mine {
	name string
}

fn show(m Mine) string {
	return m.name
}
'
	})
	project.library.roots['vlib'] = os.vtmp_dir()
	g := layer_graph(project, base)
	theirs := g.explain('vlib.lib.Conf.name')
	assert theirs.contains('changed by    : set (vlib/lib/lib.v:8) [library] at line 9'), theirs
	assert theirs.contains('not placed    : 1 more use'), theirs
	// vlib's tests are not part of the layer
	assert !theirs.contains('read by'), theirs
	// vlib's code can't use a field of the project's
	mine := g.explain('main.Mine.name')
	assert mine.contains('read by       : show (proj.v:7) at line 8'), mine
	assert !mine.contains('not placed'), mine
}

fn test_a_local_named_like_an_import_is_a_value() {
	g := graph_of_uses({
		'doc/doc.v': 'module doc

pub struct Page {
pub:
	head string
}

pub fn pages() []Page {
	return []
}
'
		'app/app.v': 'module app

import doc

fn heads() string {
	for doc in doc.pages() {
		return doc.head
	}
	return ""
}
'
	})
	assert field_uses_of(g, 'doc.Page.head') == ['reads app.heads [7]']
}

fn test_a_literals_field_is_on_the_line_its_name_is_written_on() {
	// the parser places a literal's field where its value ends
	g := graph_of_uses({
		'app/app.v': 'module app

struct Inner {
	aa int
	bb int
}

struct Outer {
	inner Inner
	table map[string]int
	run   fn (int) int = unsafe { nil }
	total int
	next
		int
}

fn make(aa int) Outer {
	return Outer{
		inner: Inner{
			aa: aa
			bb: 2
		}
		table: {
			"inner: ": 1
		}
		run:   fn (i int) int {
			return i
		}
		total: aa +
			1
		next:
			4
	}
}

fn change(o Outer) Outer {
	return Outer{
		...o
		inner: Inner{
			bb: 1
		}
	}
}
'
	})
	assert field_uses_of(g, 'app.Outer.inner') == ['writes app.change [39]', 'writes app.make [19]']
	assert field_uses_of(g, 'app.Inner.aa') == ['writes app.make [20]']
	assert field_uses_of(g, 'app.Inner.bb') == ['writes app.change [40]', 'writes app.make [21]']
	assert field_uses_of(g, 'app.Outer.table') == ['writes app.make [23]']
	assert field_uses_of(g, 'app.Outer.run') == ['writes app.make [26]']
	assert field_uses_of(g, 'app.Outer.total') == ['writes app.make [29]']
	assert field_uses_of(g, 'app.Outer.next') == ['writes app.make [31]']
}

fn test_a_literal_the_parser_writes_sets_nothing() {
	g := graph_of_uses({
		'vlib/v/embed_file/embed_file.v': 'module embed_file

pub struct EmbedFileData {
pub:
	path  string
	apath string
}
'
		'app/app.v':                      'module app

fn logo() string {
	f := \$embed_file("path.png")
	return f.path
}
'
	})
	uses := g.edges.filter(it.is_field_use()).map('${it.to} ${use_row(it)}')
	assert uses.all(!it.contains('writes')), uses.str()
	assert uses.len == 1 && uses[0].contains('reads app.logo [5]'), uses.str()
}

fn test_a_literal_without_names_sets_its_fields_in_order() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Point {
	px int
	py int
}

type Spot = Point

struct Base {
	id int
}

struct User {
	Base
	age int
}

fn both() Point {
	return Point{1, 2}
}

fn first(f fn () Point) Spot {
	return Spot{
		3
	}
}

fn embedding(b Base) User {
	return User{b, 4}
}

fn unknown() {
	x := Missing{1}
}

struct F {
	n int
}

// a type of one letter is read as a type parameter
fn letter() {
	x := F{1}
}
'
	})
	assert field_uses_of(g, 'app.Point.px') == ['writes app.both [20]', 'writes app.first [25]']
	assert field_uses_of(g, 'app.Point.py') == ['writes app.both [20]']
	// which value is whose isn't worked out where a struct embeds another
	assert g.edges.filter(it.is_field_use() && it.from == 'app.embedding') == []
	// nor is there a name to count a value under when the struct isn't in the graph
	assert g.edges.filter(it.is_field_use() && it.from in ['app.unknown', 'app.letter']) == []
}

fn test_a_method_on_an_element_changes_the_field_as_one_on_the_field_does() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Cell {
mut:
	n int
}

fn (mut c Cell) reset() {}

fn (c Cell) size() int {
	return 0
}

struct App {
mut:
	cells []Cell
	grid  [][]Cell
	named map[string]Cell
}

fn drop(mut app App) {
	app.cells[0].reset()
	app.grid[1][2].reset()
	app.named["k"].reset()
	(app.cells[1]).reset()
}

fn look(app App) int {
	return app.cells[0].size() + app.grid[1][2].size()
}
'
	})
	assert field_uses_of(g, 'app.App.cells') == ['reads app.look [29]', 'writes app.drop [22, 25]']
	assert field_uses_of(g, 'app.App.grid') == ['reads app.look [29]', 'writes app.drop [23]']
	assert field_uses_of(g, 'app.App.named') == ['writes app.drop [24]']
}

fn test_a_constant_named_like_its_module_is_a_value() {
	g := graph_of_uses({
		'registry/registry.v': 'module registry

struct Record {
	value int
}

const registry = Record{
	value: 1
}

const copied = registry.value
'
	})
	assert field_uses_of(g, 'registry.Record.value') == ['reads registry.copied [11]',
		'writes registry.registry [8]']
}

fn test_the_fields_of_an_anonymous_struct_keep_their_lines() {
	g := graph_of_uses({
		'app/app.v': 'module app

fn made() int {
	pt := struct {
		alpha int
	}{
		alpha: 3
	}
	return pt.alpha
}
'
	})
	assert unplaced_uses_of(g, 'alpha') == ['reads app.made [9]', 'writes app.made [7]']
}

fn test_an_element_is_reached_through_an_alias_and_a_shared_field() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Cell {
mut:
	n int
}

fn (mut c Cell) reset() {}

type Cells = []Cell

struct App {
mut:
	cells Cells
	held  shared []Cell
	row   []Cell
}

fn drop(mut app App) {
	app.cells[0].reset()
	lock app.held {
		app.held[0].reset()
	}
	app.row[1..].reset()
}
'
	})
	assert field_uses_of(g, 'app.App.cells') == ['writes app.drop [20]']
	assert field_uses_of(g, 'app.App.held') == ['reads app.drop [21]', 'writes app.drop [22]']
	// a slice is no element
	assert field_uses_of(g, 'app.App.row') == ['reads app.drop [24]']
}

fn test_a_literal_inside_another_that_sets_a_field_of_the_same_name() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Span {
	pos int
}

struct Node {
	pos  Span
	next struct {
		pos int
	}
}

fn make() Node {
	return Node{
		pos : Span{
			pos: 1
		}
		next: struct {
			pos: 2
		}
	}
}
'
	})
	assert field_uses_of(g, 'app.Node.pos') == ['writes app.make [16]']
	assert field_uses_of(g, 'app.Span.pos') == ['writes app.make [17]']
	assert field_uses_of(g, 'app.Node.next') == ['writes app.make [19]']
}

fn test_a_receivers_embedded_struct_is_a_value() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Base {
	id int
}

struct User {
	Base
}

fn (u &User) own() int {
	return u.Base.id
}

fn all(us []User) []int {
	return us.map(it.Base.id)
}
'
	})
	assert field_uses_of(g, 'app.Base.id') == ['reads app.User.own [12]', 'reads app.all [16]']
}

fn test_a_field_that_is_only_called_is_not_said_to_be_unused() {
	g := graph_of_uses({
		'app/app.v': 'module app

struct Hooks {
	on_run fn (int) int
	idle   fn (int) int
}

fn run(h Hooks) int {
	return h.on_run(1)
}

fn show(h Hooks) voidptr {
	return voidptr(h.idle)
}
'
	})
	text := g.explain('Hooks.on_run')
	assert text.contains('called by     : run') && !text.contains('used by'), text
}

fn test_a_field_use_inside_vlib_is_not_one_of_the_projects() {
	for kind in [EdgeKind.reads, .writes] {
		assert !keeps_library_edge(Edge{ kind: kind }, 'os/os.v')
		// a module from VMODULES is kept whole
		assert keeps_library_edge(Edge{ kind: kind }, lib_vmodules_prefix + 'ui/ui.v')
	}
}
