module graphify

import os
import time

// pr_temp_dir makes a new empty folder in the temp folder; a test removes only what
// this made.
fn pr_temp_dir() string {
	stem := os.join_path(os.temp_dir(), 'graphify_pr_test_${os.getpid()}_${time.sys_mono_now()}')
	return make_new_dir([]string{len: 8, init: '${stem}_${index}'}) or { panic(err) }
}

// pr_link makes `link` a link to the folder `target`, a junction on Windows.
fn pr_link(link string, target string) {
	$if windows {
		assert os.exec(['cmd', '/c', 'mklink', '/J', link, target]).exit_code == 0
	} $else {
		os.symlink(target, link) or { panic(err) }
	}
}

// changes_between is declaration_changes of two trees, each written to a new
// temp folder, as `kind id` lines with a changed or removed one's callers.
fn changes_between(before map[string]string, after map[string]string) []string {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	mut graphs := []Graph{}
	for i, files in [before, after] {
		name := ['before', 'after'][i]
		for rel, src in files {
			path := os.join_path(tmp, '${name}', rel)
			os.mkdir_all(os.dir(path)) or { panic(err) }
			os.write_file(path, src) or { panic(err) }
		}
		graphs << build_graph(root: os.join_path(tmp, '${name}'))
	}
	mut out := []string{}
	for c in declaration_changes(graphs[0], graphs[1]) {
		calls := if c.callers.len > 0 { ' <- ' + c.callers.map(it.id).join(',') } else { '' }
		out << '${c.kind} ${c.sym.id}${calls}'
	}
	return out
}

// pr_before is read with LF line ends however git checked this file out: the tests
// below replace its `\n`.
const pr_before = pr_before_raw.replace('\r\n', '\n')

const pr_before_raw = 'module m

// Doc of f.
pub fn f() int {
	return 1
}

// Doc of g.
pub fn g() int {
	return f()
}

const one = 1
// Doc of two.
const two = 2

pub struct S {
	x int
}

pub fn gone() {}

pub fn user() {
	gone()
}
'

fn test_an_unchanged_or_only_moved_declaration_is_no_change() {
	moved := pr_before.replace('module m\n', 'module m\n\n\n\n')
	assert changes_between({
		'm/a.v': pr_before
	}, {
		'm/a.v': moved
	}) == []string{}
	// to another file, and with CRLF line ends
	assert changes_between({
		'm/a.v': pr_before
	}, {
		'm/b.v': pr_before.replace('\n', '\r\n')
	}) == []string{}
}

fn test_a_changed_body_doc_or_value_names_its_callers() {
	assert changes_between({
		'm/a.v': pr_before
	}, {
		'm/a.v': pr_before.replace('return 1', 'return 2')
	}) == ['changed m.f <- m.g']
	assert changes_between({
		'm/a.v': pr_before
	}, {
		'm/a.v': pr_before.replace('Doc of g.', 'Other doc.')
	}) == ['changed m.g']
	// the next declaration's doc comment is not the constant's before it
	assert changes_between({
		'm/a.v': pr_before
	}, {
		'm/a.v': pr_before.replace('Doc of two.', 'Other doc.')
	}) == ['changed m.two']
}

fn test_added_and_removed_declarations() {
	after := pr_before.replace('pub fn gone() {}\n', 'pub fn fresh() {}\n')
	assert changes_between({
		'm/a.v': pr_before
	}, {
		'm/a.v': after
	}) == ['added m.fresh', 'removed m.gone <- m.user']
}

fn test_a_changed_field_changes_the_field_and_its_struct() {
	assert changes_between({
		'm/a.v': pr_before
	}, {
		'm/a.v': pr_before.replace('x int', 'x i64')
	}) == ['changed m.S', 'changed m.S.x']
}

fn test_one_of_two_platform_copies_changed_is_one_change() {
	win := 'module m\n\nfn p() int {\n\treturn 1\n}\n'
	nix := 'module m\n\nfn p() int {\n\treturn 2\n}\n'
	assert changes_between({
		'm/a_windows.v': win
		'm/a_nix.v':     nix
	}, {
		'm/a_windows.v': win
		'm/a_nix.v':     nix.replace('2', '3')
	}) == ['changed m.p']
}

fn test_a_type_alias_is_read_past_its_first_line() {
	before := 'module m\n\ntype T = int |\n\tstring\n\n// Doc.\nfn f() {}\n'
	assert changes_between({
		'm/a.v': before
	}, {
		'm/a.v': before.replace('string', 'bool')
	}) == ['changed m.T']
	assert changes_between({
		'm/a.v': before
	}, {
		'm/a.v': before.replace('Doc.', 'New.')
	}) == ['changed m.f']
}

fn pr_git(dir string, args ...string) string {
	mut cmd := ['-c', 'user.name=t', '-c', 'user.email=t@t.invalid', '-c', 'commit.gpgsign=false']
	cmd << args
	return git_do(dir, ...cmd) or { panic(err) }
}

fn pr_commit(dir string, file string, text string) string {
	os.write_file(os.join_path(dir, file), text) or { panic(err) }
	pr_git(dir, 'add', '.')
	pr_git(dir, 'commit', '-q', '-m', file)
	return pr_git(dir, 'rev-parse', 'HEAD')
}

// The repositories are made once for the file, in the folder this variable names,
// and copied for each test: git takes far longer to make them than to read them.
const pr_fixture_env = 'GRAPHIFY_PR_TEST_FIXTURE'

// testsuite_begin makes an origin repository with pull request 7 of branch main,
// which has moved on since it branched, and a clone of it.
fn testsuite_begin() {
	fixture := pr_temp_dir()
	os.setenv(pr_fixture_env, fixture, true)
	origin := os.join_path(fixture, 'origin')
	os.mkdir_all(origin) or { panic(err) }
	pr_git(origin, 'init', '-q', '-b', 'main')
	pr_commit(origin, 'a.v', 'module main\n')
	pr_git(origin, 'checkout', '-q', '-b', 'topic')
	head := pr_commit(origin, 'b.v', 'module main\n\nfn b() {}\n')
	pr_git(origin, 'update-ref', 'refs/pull/7/head', head)
	pr_git(origin, 'checkout', '-q', 'main')
	pr_commit(origin, 'c.v', 'module main\n\nfn c() {}\n')
	pr_git(fixture, 'clone', '-q', origin, os.join_path(fixture, 'clone'))
}

fn testsuite_end() {
	os.rmdir_all(os.getenv(pr_fixture_env)) or {}
}

// pr_repos copies the two repositories into `tmp` and returns the origin, the
// clone, the commit the pull request branched from, and its head.
fn pr_repos(tmp string) (string, string, string, string) {
	fixture := os.getenv(pr_fixture_env)
	origin := os.join_path(tmp, 'origin')
	clone := os.join_path(tmp, 'clone')
	os.mkdir_all(tmp) or { panic(err) }
	os.cp_all(os.join_path(fixture, 'origin'), origin, true) or { panic(err) }
	os.cp_all(os.join_path(fixture, 'clone'), clone, true) or { panic(err) }
	pr_git(clone, 'remote', 'set-url', 'origin', origin)
	fork := pr_git(origin, 'rev-parse', 'main~1')
	head := pr_git(origin, 'rev-parse', 'refs/pull/7/head')
	return origin, clone, fork, head
}

fn test_pr_number_takes_digits_only() {
	assert pr_number('7') or { 0 } == 7
	for bad in ['', '0', '-1', '7a', '../7', '1234567890'] {
		assert pr_number(bad) == none, bad
	}
}

fn test_a_pull_request_is_compared_with_where_it_branched() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	origin, clone, fork, head := pr_repos(tmp)
	assert pr_fetch(clone, 7, [head])! == PrCommits{head, fork}
	// the base branch moved up to the request, and then deleted
	pr_git(origin, 'checkout', '-q', 'main')
	pr_git(origin, 'reset', '-q', '--hard', head)
	assert pr_fetch(clone, 7, [head])! == PrCommits{head, fork}
	pr_git(origin, 'checkout', '-q', '-b', 'other', fork)
	pr_git(origin, 'branch', '-q', '-D', 'main', 'topic')
	assert pr_fetch(clone, 7, [head])! == PrCommits{head, fork}
}

fn test_a_request_of_two_commits_branched_before_the_older_one() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	origin, clone, fork, first := pr_repos(tmp)
	pr_git(origin, 'checkout', '-q', 'topic')
	head := pr_commit(origin, 'e.v', 'module main\n')
	pr_git(origin, 'update-ref', 'refs/pull/7/head', head)
	// as GitHub lists them, the oldest first
	assert pr_fetch(clone, 7, [first, head])! == PrCommits{head, fork}
}

fn test_a_request_that_merged_its_base_is_compared_with_what_it_merged() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	origin, clone, _, first := pr_repos(tmp)
	base := pr_git(origin, 'rev-parse', 'main')
	pr_git(origin, 'checkout', '-q', 'topic')
	pr_git(origin, 'merge', '-q', '--no-ff', 'main', '-m', 'update')
	head := pr_git(origin, 'rev-parse', 'HEAD')
	pr_git(origin, 'update-ref', 'refs/pull/7/head', head)
	assert pr_fetch(clone, 7, [first, head])! == PrCommits{head, base}
}

fn test_a_list_of_commits_that_gives_no_branch_point_is_refused_and_leaves_no_ref() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	origin, clone, fork, head := pr_repos(tmp)
	// two commits of the base branch, neither holding the other, both merged
	pr_git(origin, 'checkout', '-q', '-b', 'side', fork)
	side := pr_commit(origin, 'd.v', 'module main\n')
	pr_git(origin, 'checkout', '-q', '-b', 'two', 'main')
	pr_git(origin, 'merge', '-q', '--no-ff', 'side', '-m', 'both')
	merged := pr_git(origin, 'rev-parse', 'HEAD')
	pr_git(origin, 'update-ref', 'refs/pull/8/head', merged)
	main_tip := pr_git(origin, 'rev-parse', 'main')
	assert side != main_tip
	numbers := [7, 7, 8]
	lists := [[fork], [head, fork], [merged]]
	wanted := ['does not end at its head', 'no commit from before', 'none of which holds']
	for i, number in numbers {
		listed := lists[i]
		said := wanted[i]
		mut got := ''
		pr_fetch(clone, number, listed) or { got = err.msg() }
		assert got.contains(said), got
		assert git_out(clone, 'for-each-ref', 'refs/graphify') == ''
	}
}

fn test_checking_out_runs_no_hook_and_removing_takes_only_its_own() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	_, clone, fork, head := pr_repos(tmp)
	pr_fetch(clone, 7, [head])!
	marker := os.join_path(tmp, 'hook-ran').replace('\\', '/')
	hook := os.join_path(clone, '.git', 'hooks', 'post-checkout')
	os.write_file(hook, '#!/bin/sh\ntouch "${marker}"\n')!
	os.chmod(hook, 0o755)!
	dir := os.join_path(tmp, 'pr', '7')
	stores := os.join_path(tmp, 'stores')
	wt := os.join_path(dir, 'head')
	pr_checkout(clone, wt, head)!
	pr_checkout(clone, os.join_path(dir, 'base'), fork)!
	assert os.exists(os.join_path(wt, 'b.v'))
	// again, at another commit, and back
	pr_checkout(clone, wt, fork)!
	assert !os.exists(os.join_path(wt, 'b.v'))
	pr_checkout(clone, wt, head)!
	assert !os.exists(marker)
	// a folder that is no worktree is not checked out into
	other := os.join_path(tmp, 'other')
	os.mkdir_all(other)!
	pr_checkout(clone, other, head) or { assert err.msg().contains('no worktree') }
	assert os.ls(other)! == []string{}

	store := worktree_store(stores, wt)
	kept := os.join_path(stores, 'kept')
	os.mkdir_all(store)!
	os.mkdir_all(kept)!
	// a link in a worktree stops the removal before anything goes
	outside := os.join_path(tmp, 'outside')
	os.mkdir_all(outside)!
	os.write_file(os.join_path(outside, 'precious'), 'x')!
	link := os.join_path(wt, 'link')
	pr_link(link, outside)
	mut refused := false
	pr_remove(clone, dir, 7, '', stores) or { refused = err.msg().contains('is a link') }
	assert refused
	assert os.exists(os.join_path(dir, 'base', 'a.v')) && os.is_dir(store)
	$if windows {
		os.rmdir(link)!
	} $else {
		os.rm(link)!
	}
	pr_remove(clone, dir, 7, '', stores)!
	assert !os.exists(dir) && !os.exists(store)
	assert os.is_dir(kept) && os.exists(os.join_path(outside, 'precious'))
	assert git_out(clone, 'for-each-ref', 'refs/graphify') == ''
}

fn test_a_function_that_calls_itself_is_not_its_own_caller() {
	before := 'module m\n\nfn r(n int) int {\n\treturn r(n)\n}\n'
	assert changes_between({
		'm/a.v': before
	}, {
		'm/a.v': before.replace('r(n)\n', 'r(n) + 1\n')
	}) == ['changed m.r']
}

fn test_one_of_two_copies_with_the_same_text_removed_is_a_removal() {
	p := 'module m\n\nfn p() {}\n'
	assert changes_between({
		'm/a_windows.v': p
		'm/a_nix.v':     p
	}, {
		'm/a_windows.v': p + '\n// touched\n'
	}) == ['removed m.p']
}

fn test_a_file_that_cannot_be_read_again_shows_its_declarations_as_changed() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	mut graphs := []Graph{}
	for name in ['before', 'after'] {
		dir := os.join_path(tmp, name)
		os.mkdir_all(dir)!
		os.write_file(os.join_path(dir, 'a.v'), 'module m\n\nfn p() {}\n// ${name}\n')!
		graphs << build_graph(root: dir)
		os.rm(os.join_path(dir, 'a.v'))!
	}
	assert declaration_changes(graphs[0], graphs[1]).map(it.kind) == [PrChangeKind.changed]
}

fn test_the_report_caps_callers_and_says_when_nothing_changed() {
	assert pr_report([]).starts_with('no declaration was added')
	callers := []Symbol{len: max_pr_callers + 3, init: Symbol{
		id:   'm.c${index}'
		file: 'a.v'
	}}
	text := pr_report([
		PrChange{
			kind:    .changed
			sym:     Symbol{
				id:   'm.f'
				file: 'a.v'
				line: 4
			}
			callers: callers
		},
	])
	assert text.starts_with('changed (1)\n  m.f   // a.v:4')
	assert text.count('called by') == max_pr_callers
	assert text.contains('and 3 more callers')
}

fn test_a_link_in_a_pull_request_is_checked_out_as_a_file_and_a_stranger_is_not_removed() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	origin, clone, _, _ := pr_repos(tmp)
	// a commit with a link, made without one on disk
	os.write_file(os.join_path(origin, 'target.txt'), '../outside')!
	blob := pr_git(origin, 'hash-object', '-w', 'target.txt')
	pr_git(origin, 'update-index', '--add', '--cacheinfo', '120000,${blob},linked')
	pr_git(origin, 'commit', '-q', '-m', 'link')
	linked := pr_git(origin, 'rev-parse', 'HEAD')
	pr_git(clone, 'fetch', '-q', 'origin')
	dir := os.join_path(tmp, 'pr', '8')
	wt := os.join_path(dir, 'head')
	pr_checkout(clone, wt, linked)!
	assert !os.is_link(os.join_path(wt, 'linked'))
	assert os.read_file(os.join_path(wt, 'linked'))! == '../outside'
	// a folder under the pull request's that git did not make stays
	stranger := os.join_path(dir, 'base')
	os.mkdir_all(stranger)!
	os.write_file(os.join_path(stranger, 'mine'), 'x')!
	pr_remove(clone, dir, 8, '', os.join_path(tmp, 'stores')) or {
		assert err.msg().contains('no worktree')
	}
	assert os.exists(os.join_path(stranger, 'mine')) && os.exists(wt)
}

fn test_a_changed_declaration_lists_the_callers_the_pull_request_has() {
	before := 'module m\n\nfn f() int {\n\treturn 1\n}\n'
	assert changes_between({
		'm/a.v': before
	}, {
		'm/a.v': before.replace('1', '2') + '\nfn late() int {\n\treturn f()\n}\n'
	}) == ['changed m.f <- m.late', 'added m.late']
}

fn test_a_body_under_a_header_of_several_lines_is_read() {
	before := 'module m\n\nfn f(a int,\n\tb int) int {\n\treturn a + 1\n}\n'
	assert changes_between({
		'm/a.v': before
	}, {
		'm/a.v': before.replace('a + 1', 'a + 2')
	}) == ['changed m.f']
}

fn test_a_one_line_function_ends_on_its_line() {
	before := 'module m\n\nfn a() int { return 1 }\n\n\$if windows {\n\tfn w() {}\n}\n'
	assert changes_between({
		'm/a.v': before
	}, {
		'm/a.v': before.replace('\$if windows {', '\$if linux {')
	}) == []string{}
}

fn test_removing_takes_the_graph_of_a_worktree_deleted_by_hand() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	_, clone, _, head := pr_repos(tmp)
	pr_fetch(clone, 7, [head])!
	dir := os.join_path(tmp, 'pr', '7')
	stores := os.join_path(tmp, 'stores')
	wt := os.join_path(dir, 'head')
	pr_checkout(clone, wt, head)!
	store := worktree_store(stores, wt)
	os.mkdir_all(store)!
	os.rmdir_all(wt)!
	pr_remove(clone, dir, 7, '', stores)!
	assert !os.exists(store) && !os.exists(dir)
}

fn test_removing_finds_the_graph_of_a_deleted_worktree_under_a_link() {
	tmp := pr_temp_dir()
	via := os.join_path(tmp, 'via')
	defer {
		// the link first, so that nothing is removed through it
		$if windows {
			os.rmdir(via) or {}
		} $else {
			os.rm(via) or {}
		}
		os.rmdir_all(tmp) or {}
	}
	_, clone, _, head := pr_repos(tmp)
	pr_fetch(clone, 7, [head])!
	real := os.join_path(tmp, 'real')
	os.mkdir_all(real)!
	pr_link(via, real)
	// the folders of the request are reached through a link: the macOS CI run failed
	// the test above that has none, with a temp folder that is one
	dir := os.join_path(via, 'pr', '7')
	stores := os.join_path(tmp, 'stores')
	wt := os.join_path(dir, 'head')
	pr_checkout(clone, wt, head)!
	// the graph is named after the folder as it is while it is there
	store := worktree_store(stores, wt)
	os.mkdir_all(store)!
	os.rmdir_all(wt)!
	pr_remove(clone, dir, 7, '', stores)!
	assert !os.exists(store), store
}

fn pr_symbol(id string, file string, line int) Symbol {
	return Symbol{
		id:       id
		kind:     .function
		file:     file
		line:     line
		end_line: line
	}
}

fn test_the_report_lists_each_kind_in_order_and_cuts_long_caller_lists() {
	callers := []Symbol{len: 22, init: pr_symbol('c${index:02}', 'c.v', index + 1)}
	report := pr_report([
		PrChange{ kind: .removed, sym: pr_symbol('r', 'a.v', 9) },
		PrChange{
			kind:    .changed
			sym:     pr_symbol('x', 'a.v', 1)
			callers: callers[..20].clone()
		},
		PrChange{ kind: .added, sym: pr_symbol('a1', 'a.v', 3) },
		PrChange{ kind: .changed, sym: pr_symbol('y', 'a.v', 5), callers: callers },
		PrChange{ kind: .added, sym: pr_symbol('a2', 'a.v', 4) },
	])
	mut want := ['added (2)', '  a1   // a.v:3', '  a2   // a.v:4', '', 'changed (2)', '  x   // a.v:1']
	for i in 0 .. 20 {
		want << '    called by c${i:02}   // c.v:${i + 1}'
	}
	want << '  y   // a.v:5'
	for i in 0 .. 20 {
		want << '    called by c${i:02}   // c.v:${i + 1}'
	}
	want << ['    … and 2 more callers', '', 'removed (1)', '  r   // a.v:9', '',
		'Only .v files are compared, by the text of each declaration: one that only uses a changed constant or type is not listed.']
	assert report.split('\n') == want
}

fn test_the_text_of_a_declaration_stays_inside_its_file() {
	lines := ['// Doc.', '@[inline]', 'fn f() {}', '', '// next']
	f := pr_symbol('f', 'a.v', 3)
	assert declaration_text(lines, f, [f]) == '// Doc.\n@[inline]\nfn f() {}'
	// a graph older than its file: a symbol before the first line or past the last
	assert declaration_text(lines, pr_symbol('g', 'a.v', 0), []) == ''
	assert declaration_text(lines, pr_symbol('g', 'a.v', 6), []) == ''
	assert declaration_text(['fn f() {}'], pr_symbol('f', 'a.v', 1), []) == 'fn f() {}'
	long := Symbol{
		kind:     .struct_
		line:     1
		end_line: 9
	}
	assert declaration_text(['struct S {', '}'], long, []) == 'struct S {\n}'
	// a graph that gives no end: the next declaration bounds it
	open := Symbol{
		kind: .struct_
		file: 'a.v'
		line: 1
	}
	assert declaration_text(['struct S {', '\tx int', '}', '   ', 'fn f() {}'], open,
		[open, pr_symbol('f', 'a.v', 5)]) == 'struct S {\n\tx int\n}'
}

fn test_the_end_of_a_function_whose_header_is_one_line_or_several() {
	ends := fn (lines []string, header_end int) int {
		s := Symbol{
			kind:     .function
			line:     1
			end_line: header_end
		}
		return decl_end(lines, s, [s])
	}
	assert ends(['fn a() int { return 1 } // note', 'x', '}'], 1) == 1
	assert ends(['fn C.a() int // note', '', 'x'], 1) == 1
	assert ends(['fn f(a struct {', '\tx int', '}, b int) {', '\tg()', '}'], 3) == 5
	assert ends(['fn f(a int,', '\tb map[string]int{}) {', '\tg()', '}'], 2) == 4
	// the body opens on the header's line and ends on a later one
	assert ends(['fn f() { m := map[int]int{}', '\tg(m)', '}'], 1) == 3
	// a header that ends outside the file it is read from
	assert ends(['fn f() {', '}'], 9) == 2
}

fn test_a_file_with_no_recorded_hash_counts_as_different() {
	symbols := [pr_symbol('a', 'a.v', 1), pr_symbol('b', 'b.v', 1), pr_symbol('c', 'c.v', 1)]
	g := Graph{
		symbols:     symbols
		file_hashes: {
			'a.v': '1'
			'c.v': '3'
		}
	}
	other := Graph{
		file_hashes: {
			'a.v': '1'
			'c.v': '4'
		}
	}
	assert files_that_differ(g, other).keys() == ['b.v', 'c.v']
}

fn test_changes_are_listed_in_file_order_under_one_id() {
	// two platform copies of one declaration: both changed, in the order of the files
	got := changes_between({
		'm/a_nix.c.v':     'module m\n\nfn f() {\n\tprintln(1)\n}\n'
		'm/a_windows.c.v': 'module m\n\nfn f() {\n\tprintln(2)\n}\n'
		'm/u.v':           'module m\n\nfn z() {\n\tf()\n}\n\nfn b() {\n\tf()\n}\n\nfn r() {\n\tr()\n}\n'
	}, {
		'm/a_nix.c.v':     'module m\n\nfn f() {\n\tprintln(3)\n}\n'
		'm/a_windows.c.v': 'module m\n\nfn f() {\n\tprintln(4)\n}\n'
		'm/u.v':           'module m\n\nfn z() {\n\tf()\n}\n\nfn b() {\n\tf()\n}\n\nfn r() {\n\tr()\n}\n\nfn n2() {}\n\nfn n1() {}\n'
	})
	assert got == ['changed m.f <- m.b,m.z', 'changed m.f <- m.b,m.z', 'added m.n1', 'added m.n2']
}

fn test_a_number_of_nine_digits_is_a_request_and_git_says_what_failed() {
	assert pr_number('999999999')? == 999999999
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	mut said := ''
	git_do(tmp, 'rev-parse', '--verify', 'HEAD') or { said = err.msg() }
	assert said.starts_with('git rev-parse --verify HEAD: '), said
}

fn test_only_the_root_of_a_worktree_of_the_repository_is_one() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	_, clone, _, head := pr_repos(tmp)
	pr_fetch(clone, 7, [head])!
	wt := os.join_path(tmp, 'wt')
	pr_checkout(clone, wt, head)!
	assert is_worktree_of(wt, clone)
	os.mkdir_all(os.join_path(wt, 'below'))!
	assert !is_worktree_of(os.join_path(wt, 'below'), clone)
	_, other, _, _ := pr_repos(os.join_path(tmp, 'second'))
	assert !is_worktree_of(wt, other)
	assert !is_worktree_of(tmp, clone)
}

fn test_a_link_below_the_top_of_a_worktree_is_found() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	outside := os.join_path(tmp, 'outside')
	root := os.join_path(tmp, 'root')
	os.mkdir_all(outside)!
	os.mkdir_all(os.join_path(root, 'a'))!
	os.mkdir_all(os.join_path(root, 'z'))!
	assert first_link(root)! == ''
	link := os.join_path(root, 'a', 'j')
	pr_link(link, outside)
	assert first_link(root)! == link
	// past a folder with none in it
	second := os.join_path(tmp, 'second')
	os.mkdir_all(os.join_path(second, 'a'))!
	os.mkdir_all(os.join_path(second, 'z'))!
	pr_link(os.join_path(second, 'z', 'j'), outside)
	assert first_link(second)! == os.join_path(second, 'z', 'j')
	mut failed := false
	first_link(os.join_path(tmp, 'absent')) or { failed = true }
	assert failed
}

fn test_a_link_in_the_place_of_a_worktree_is_not_removed() {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	_, clone, _, head := pr_repos(tmp)
	pr_fetch(clone, 7, [head])!
	real := os.join_path(tmp, 'elsewhere')
	pr_checkout(clone, real, head)!
	dir := os.join_path(tmp, 'pr', '7')
	os.mkdir_all(dir)!
	pr_link(os.join_path(dir, 'head'), real)
	mut said := ''
	pr_remove(clone, dir, 7, '', os.join_path(tmp, 'stores')) or { said = err.msg() }
	assert said.contains('nothing was removed'), said
	assert os.is_dir(real) && os.exists(os.join_path(dir, 'head'))
}

fn test_the_copy_reported_removed_is_in_the_file_that_lost_it() {
	p := 'module m\n\nfn p() {}\n'
	for lost, kept in {
		'm/a_nix.v':     'm/a_windows.v'
		'm/a_windows.v': 'm/a_nix.v'
	} {
		tmp := pr_temp_dir()
		defer {
			os.rmdir_all(tmp) or {}
		}
		mut graphs := []Graph{}
		for name in ['before', 'after'] {
			dir := os.join_path(tmp, name, 'm')
			os.mkdir_all(dir)!
			// the file that keeps its copy changes too, so both are compared
			gone := if name == 'after' { 'module m\n' } else { p }
			os.write_file(os.join_path(tmp, name, lost), gone)!
			os.write_file(os.join_path(tmp, name, kept), p + '\n// ${name}\n')!
			graphs << build_graph(root: os.join_path(tmp, name))
		}
		got := declaration_changes(graphs[0], graphs[1])
		assert got.map('${it.kind} ${it.sym.file}') == ['removed ${lost}']
	}
}

fn test_only_the_copy_that_changed_is_reported() {
	nix := 'module m\n\nfn p() {\n\tprintln(1)\n}\n'
	win := nix.replace('1', '2')
	before := {
		'm/a_nix.v':     nix
		'm/a_windows.v': win
	}
	// the file whose copy stays changes too, so both copies are compared
	assert changed_places(before, {
		'm/a_nix.v':     nix.replace('1', '3')
		'm/a_windows.v': win + '\n// x\n'
	}) == ['changed m/a_nix.v:3 ']
	assert changed_places(before, {
		'm/a_nix.v':     nix + '\n// x\n'
		'm/a_windows.v': win.replace('2', '3')
	}) == ['changed m/a_windows.v:3 ']
}

fn test_a_copy_moved_beside_a_kept_one_with_the_same_text_is_no_change() {
	p := 'module m\n\nfn p() {}\n'
	assert changed_places({
		'm/a_macos.v': p
		'm/a_nix.v':   p
	}, {
		'm/a_macos.v':   p + '\n// x\n'
		'm/a_nix.v':     'module m\n'
		'm/a_windows.v': p
	}) == []string{}
}

// changed_places is the changes from `before` to `after` as `kind place` lines,
// each with the places of its callers.
fn changed_places(before map[string]string, after map[string]string) []string {
	tmp := pr_temp_dir()
	defer {
		os.rmdir_all(tmp) or {}
	}
	mut graphs := []Graph{}
	for i, files in [before, after] {
		dir := os.join_path(tmp, ['before', 'after'][i])
		for rel, src in files {
			os.mkdir_all(os.dir(os.join_path(dir, rel))) or { panic(err) }
			os.write_file(os.join_path(dir, rel), src) or { panic(err) }
		}
		graphs << build_graph(root: dir)
	}
	return declaration_changes(graphs[0], graphs[1]).map('${it.kind} ${it.sym.loc()} ' +
		it.callers.map(it.file).join(','))
}

fn test_copies_under_one_id_are_listed_in_the_order_of_files_and_lines() {
	// two copies in one file
	two := 'module m\n\n\$if windows {\n\tfn p() {\n\t\tprintln(1)\n\t}\n} \$else {\n\tfn p() {\n\t\tprintln(2)\n\t}\n}\n'
	assert changed_places({
		'm/a.v': two
	}, {
		'm/a.v': two.replace('1', '3').replace('2', '4')
	}) == ['changed m/a.v:4 ', 'changed m/a.v:8 ']
	// one copy before and two after: the first is the changed one
	one := 'module m\n\nfn p() {\n\tprintln(1)\n}\n'
	assert changed_places({
		'm/a_nix.v': one
	}, {
		'm/a_nix.v':     one.replace('1', '2')
		'm/a_windows.v': one.replace('1', '3')
	}) == ['changed m/a_nix.v:3 ', 'added m/a_windows.v:3 ']
}

fn test_a_caller_with_two_copies_is_named_at_the_last_of_them() {
	p := 'module m\n\nfn p() {\n\tprintln(1)\n}\n'
	z := 'module m\n\nfn z() {\n\tp()\n}\n'
	assert changed_places({
		'm/a.v':         p
		'm/z_nix.v':     z
		'm/z_windows.v': z
	}, {
		'm/a.v':         p.replace('1', '2')
		'm/z_nix.v':     z
		'm/z_windows.v': z
	}) == ['changed m/a.v:3 m/z_windows.v']
}

fn test_an_indented_comment_belongs_to_the_field_below_it() {
	before := 'module m\n\nstruct S {\n\t// doc\n\tx int\n}\n'
	assert changes_between({
		'm/a.v': before
	}, {
		'm/a.v': before.replace('// doc', '// other')
	}) == ['changed m.S', 'changed m.S.x']
}

fn test_the_text_of_a_declaration_ends_before_blank_and_comment_lines() {
	s := Symbol{
		kind:     .struct_
		line:     1
		end_line: 4
	}
	assert declaration_text(['struct S {', '}', '', '   '], s, []) == 'struct S {\n}'
	// a graph older than its file, with a comment now where the declaration was:
	// the line the graph names stays
	moved := Symbol{
		kind:     .struct_
		line:     2
		end_line: 3
	}
	assert declaration_text(['x', '// c', '// d'], moved, []) == '// c'
}
