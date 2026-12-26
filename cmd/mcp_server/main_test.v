module main

import os
import sync
import time
import net.unix
import x.json2
import graphify

fn test_a_windows_file_uri_has_no_slash_before_its_drive() {
	$if windows {
		assert dir_of_uri('file:///C:/Windows') or { '' } == 'C:/Windows'
	} $else {
		assert dir_of_uri('file:///tmp') or { '' } == '/tmp'
	}
}

fn test_the_session_dir_is_the_directory_a_root_names() {
	dir := os.join_path(os.temp_dir(), 'graphify roots ${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// as Claude Code sends it, for a session in a worktree: a space percent-encoded
	assert slashed(dir_of_uri(file_uri(dir)) or { '' }) == slashed(dir)
	// a root that is no local directory
	assert dir_of_uri('https://example.com/x') == none
	assert dir_of_uri('file:///no/such/dir/here') == none
}

fn test_a_client_has_roots_when_its_capabilities_say_so() {
	assert caps_have_roots('{"roots":{"listChanged":true}}')
	assert caps_have_roots('{"roots":{}}')
	assert !caps_have_roots('{"sampling":{}}')
	assert !caps_have_roots('')
}

// file_uri is the `file://` URI of the directory `dir`, as a client sends it: with
// forward slashes, a slash before a Windows drive, and a space percent-encoded.
fn file_uri(dir string) string {
	path := dir.replace('\\', '/').replace(' ', '%20')
	return if path.starts_with('/') { 'file://${path}' } else { 'file:///${path}' }
}

// slashed is `path` with forward slashes, which dir_of_uri gives on Windows.
fn slashed(path string) string {
	return path.replace('\\', '/')
}

fn test_a_daemon_socket_too_long_for_a_unix_socket_goes_under_tmp() {
	old := os.getenv('GRAPHIFY_DAEMON_DIR')
	defer {
		os.setenv('GRAPHIFY_DAEMON_DIR', old, true)
	}
	os.setenv('GRAPHIFY_DAEMON_DIR', '/tmp/short', true)
	assert daemon_dir() == '/tmp/short'
	os.setenv('GRAPHIFY_DAEMON_DIR', '/tmp/' + 'x'.repeat(90), true)
	// Windows has no /tmp: its temporary directory
	short := if os.user_os() == 'windows' {
		os.join_path(os.temp_dir(), 'graphify')
	} else {
		os.join_path('/tmp', 'graphify-${os.getuid()}')
	}
	assert daemon_dir() == short
}

fn test_a_daemon_running_from_a_copy_answers_for_the_binary_it_was_copied_from() {
	old := os.getenv('GRAPHIFY_MCP_EXE')
	defer {
		os.setenv('GRAPHIFY_MCP_EXE', old, true)
	}
	os.setenv('GRAPHIFY_MCP_EXE', '', true)
	assert server_exe() == os.executable()
	a := Config{
		graph_path: '/g/vlang/graph.json'
	}
	here := daemon_name(a)
	// a copy, named after what it was copied from, is named as the server that copied it
	os.setenv('GRAPHIFY_MCP_EXE', os.executable(), true)
	assert server_exe() == os.executable()
	assert daemon_name(a) == here
}

fn test_the_daemon_is_named_after_what_it_serves() {
	a := Config{
		graph_path: '/g/vlang/graph.json'
	}
	b := Config{
		graph_path:   '/g/vlang/graph.json'
		projects_dir: '/g'
	}
	assert daemon_name(a) == daemon_name(a)
	assert daemon_name(a) != daemon_name(b)
	assert daemon_name(a).starts_with('mcp-') && daemon_name(a).len == 20
}

// With no directory to make its socket in, there is no daemon to connect to: none, not a
// null connection that looks like one.
fn test_a_daemon_that_cannot_be_reached_is_none() {
	old := os.getenv('GRAPHIFY_DAEMON_DIR')
	defer {
		os.setenv('GRAPHIFY_DAEMON_DIR', old, true)
	}
	dir := daemon_files_dir('none')
	defer {
		os.rmdir_all(dir) or {}
	}
	// a regular file where a directory is wanted: the directory cannot be made under it
	blocker := os.join_path(dir, 'file')
	os.write_file(blocker, 'x') or { panic(err) }
	os.setenv('GRAPHIFY_DAEMON_DIR', os.join_path(blocker, 'sub'), true)
	cfg := Config{
		graph_path: '/g/vlang/graph.json'
	}
	if conn := connect_daemon(cfg) {
		_ = conn
		assert false, 'a daemon was connected to under a regular file'
	}
	assert !os.exists(os.join_path(blocker, 'sub'))
}

// With a directory and no daemon in it, one is to be started: under test that fails
// (start_daemon), and there is none, not a test binary run again as a daemon.
fn test_a_daemon_that_cannot_be_started_is_none() {
	old := os.getenv('GRAPHIFY_DAEMON_DIR')
	defer {
		os.setenv('GRAPHIFY_DAEMON_DIR', old, true)
	}
	dir := daemon_files_dir('nostart')
	defer {
		os.rmdir_all(dir) or {}
	}
	os.setenv('GRAPHIFY_DAEMON_DIR', dir, true)
	cfg := Config{
		graph_path: '/g/vlang/graph.json'
	}
	if conn := connect_daemon(cfg) {
		_ = conn
		assert false, 'a daemon was connected to where none was started'
	}
	assert !os.exists(os.join_path(dir, daemon_name(cfg) + '.sock'))
}

// A daemon that went away is connected to again, once: the answer is the one the second
// connection gets, from the daemon that is there now, and the session keeps that
// connection. Here a fake daemon at the socket's path drops the first connection and
// answers on the second.
fn test_a_session_whose_daemon_went_away_asks_the_one_that_is_there_now() {
	old := os.getenv('GRAPHIFY_DAEMON_DIR')
	defer {
		os.setenv('GRAPHIFY_DAEMON_DIR', old, true)
	}
	dir := daemon_files_dir('redial')
	defer {
		os.rmdir_all(dir) or {}
	}
	os.setenv('GRAPHIFY_DAEMON_DIR', dir, true)
	cfg := Config{
		graph_path: '/g/vlang/graph.json'
	}
	socket := os.join_path(dir, daemon_name(cfg) + '.sock')
	mut listener := unix.listen_stream(socket) or { panic(err) }
	defer {
		listener.close() or {}
	}
	listener.set_accept_timeout(10 * time.second)
	fake := spawn fn [mut listener] () bool {
		mut gone := listener.accept() or { return false }
		gone.close() or {}
		mut conn := listener.accept() or { return false }
		conn.set_read_timeout(10 * time.second)
		mut pending := []u8{}
		read_line(mut conn, mut pending) or { return false }
		conn.write_string('{"text":"from the second daemon","is_error":false}\n') or {
			return false
		}
		conn.close() or {}
		return true
	}()
	mut s := &Session{
		cfg:  cfg
		here: dir
	}
	s.remote = unix.connect_stream(socket) or { panic(err) }
	text, is_error := s.answer('get_body', '{"node":"helper"}')
	served := fake.wait()
	assert served, 'the fake daemon did not get two connections and one request'
	assert !is_error && text == 'from the second daemon', text
	assert !isnil(s.remote)
}

// a directory of daemon files for the tests below, with a path short enough for a Unix
// socket's: under /tmp, since the temporary directory on macOS is too long for one
fn daemon_files_dir(label string) string {
	root := if os.user_os() == 'windows' { os.temp_dir() } else { '/tmp' }
	dir := os.join_path(root, 'gfd${label}${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// touch writes `name` in `dir`, last written `age` seconds ago.
fn touch(dir string, name string, age i64) {
	path := os.join_path(dir, name)
	os.write_file(path, 'x') or { panic(err) }
	then := time.now().unix() - age
	os.utime(path, then, then) or { panic(err) }
}

fn files_in(dir string) []string {
	mut names := os.ls(dir) or { panic(err) }
	names.sort()
	return names
}

// A daemon that exits on its own removes its socket and nothing else: its log, and on
// Windows the copy of the binary it ran from, stay behind. The next daemon to start
// clears them away.
fn test_a_daemon_that_has_exited_leaves_no_log_or_copy_behind() {
	dir := daemon_files_dir('gone')
	defer {
		os.rmdir_all(dir) or {}
	}
	// named as a real one is, in lower-case hex digits
	touch(dir, 'mcp-931cec369e831a42.log', 3600)
	touch(dir, 'mcp-931cec369e831a42.exe', 3600)
	touch(dir, 'mcp-0a1b2c3d4e5f6789.log', 3600)
	touch(dir, 'mcp-0a1b2c3d4e5f6789.exe', 3600)
	remove_dead_daemons(dir, 'mcp-2222222222222222')
	assert files_in(dir) == []
}

// ...but not those of a daemon that is only starting: it has made its log, and has not
// yet listened.
fn test_a_daemon_that_is_still_starting_keeps_its_log_and_copy() {
	dir := daemon_files_dir('new')
	defer {
		os.rmdir_all(dir) or {}
	}
	touch(dir, 'mcp-1111111111111111.log', 0)
	touch(dir, 'mcp-1111111111111111.exe', 3600)
	// a copy made for a daemon not yet started has no log at all, however old its file
	touch(dir, 'mcp-3333333333333333.exe', 3600)
	remove_dead_daemons(dir, 'mcp-2222222222222222')
	assert files_in(dir) == ['mcp-1111111111111111.exe', 'mcp-1111111111111111.log',
		'mcp-3333333333333333.exe']
}

// GRAPHIFY_DAEMON_DIR can be a directory that other things write to: what the sweep
// removes has the exact name of a daemon's file (`mcp-` and 16 hex digits, then `.sock`,
// `.log` or `.exe`), and no other file is its business.
fn test_files_that_are_no_daemons_are_left_alone() {
	dir := daemon_files_dir('else')
	defer {
		os.rmdir_all(dir) or {}
	}
	touch(dir, 'mcp-server.log', 3600)
	touch(dir, 'mcp-server.exe', 3600)
	touch(dir, 'mcp-11111111111111111.log', 3600)
	touch(dir, 'mcp-111111111111111.log', 3600)
	touch(dir, 'mcp-ABCDEFABCDEFABCD.log', 3600)
	touch(dir, 'mcp-4444444444444444.bak', 3600)
	touch(dir, 'mcp-4444444444444444', 3600)
	before := files_in(dir)
	remove_dead_daemons(dir, 'mcp-2222222222222222')
	assert files_in(dir) == before
}

// A killed daemon leaves its socket, which nothing listens at: that one goes with its
// log and copy, however recently it was written.
fn test_a_killed_daemons_socket_log_and_copy_are_removed() {
	dir := daemon_files_dir('dead')
	defer {
		os.rmdir_all(dir) or {}
	}
	touch(dir, 'mcp-1111111111111111.sock', 0)
	touch(dir, 'mcp-1111111111111111.log', 0)
	touch(dir, 'mcp-1111111111111111.exe', 0)
	remove_dead_daemons(dir, 'mcp-2222222222222222')
	assert files_in(dir) == []
}

fn test_a_running_daemon_and_the_one_clearing_up_are_left_alone() {
	dir := daemon_files_dir('live')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut listener := unix.listen_stream(os.join_path(dir, 'mcp-1111111111111111.sock')) or {
		panic(err)
	}
	defer {
		listener.close() or {}
	}
	touch(dir, 'mcp-1111111111111111.log', 3600)
	touch(dir, 'mcp-1111111111111111.exe', 3600)
	// the daemon doing the clearing has its log and copy, and no socket until it listens
	touch(dir, 'mcp-2222222222222222.log', 3600)
	touch(dir, 'mcp-2222222222222222.exe', 3600)
	// and a file that is no daemon's
	touch(dir, 'notes.log', 3600)
	remove_dead_daemons(dir, 'mcp-2222222222222222')
	assert files_in(dir) == ['mcp-1111111111111111.exe', 'mcp-1111111111111111.log',
		'mcp-1111111111111111.sock', 'mcp-2222222222222222.exe', 'mcp-2222222222222222.log', 'notes.log']
}

// check_daemon is a daemon that has just been used, as run_daemon makes one, with the
// idle time GRAPHIFY_DAEMON_IDLE names left alone for the length of the test.
fn check_daemon(used_ago i64) &Daemon {
	return &Daemon{
		cfg:     Config{
			graph_path: os.join_path(os.temp_dir(), 'graphify no such graph.json')
		}
		used_at: time.now().unix() - used_ago
	}
}

// A daemon that has gone down on its own since the running one started would otherwise
// leave its log and copy until the next daemon starts, a rebuild away: the running one
// clears them away when it looks whether it is done, at least once a minute.
fn test_a_running_daemon_clears_away_one_that_exits_while_it_runs() {
	dir := daemon_files_dir('run')
	defer {
		os.rmdir_all(dir) or {}
	}
	old := os.getenv('GRAPHIFY_DAEMON_IDLE')
	defer {
		os.setenv('GRAPHIFY_DAEMON_IDLE', old, true)
	}
	os.setenv('GRAPHIFY_DAEMON_IDLE', '900', true)
	exe := os.executable()
	mut d := check_daemon(0)
	touch(dir, 'mcp-1111111111111111.log', 3600)
	touch(dir, 'mcp-1111111111111111.exe', 3600)
	// its own files, which a running daemon has all of
	touch(dir, 'mcp-2222222222222222.log', 3600)
	touch(dir, 'mcp-2222222222222222.exe', 3600)
	assert !d.check(dir, 'mcp-2222222222222222', exe, file_stamp(exe))
	assert files_in(dir) == ['mcp-2222222222222222.exe', 'mcp-2222222222222222.log']
}

// ...and reports whether it is done all the same, which is what ends its loop.
fn test_a_daemon_that_has_been_idle_is_done_when_it_checks() {
	dir := daemon_files_dir('idle')
	defer {
		os.rmdir_all(dir) or {}
	}
	old := os.getenv('GRAPHIFY_DAEMON_IDLE')
	defer {
		os.setenv('GRAPHIFY_DAEMON_IDLE', old, true)
	}
	os.setenv('GRAPHIFY_DAEMON_IDLE', '900', true)
	exe := os.executable()
	mut d := check_daemon(901)
	assert d.check(dir, 'mcp-2222222222222222', exe, file_stamp(exe))
	// the binary rebuilt since it started, with no server connected, ends it as well
	mut fresh := check_daemon(0)
	assert fresh.check(dir, 'mcp-2222222222222222', exe, 'a stamp the binary no longer has')
}

// A server that connects to a daemon counts as a session to it: the connection lasts
// for as long as the daemon takes to see it closed, and restarts its time to idle.
// Looking at the other daemons' sockets once a minute would hold each of two daemons up
// for ever, so a running daemon leaves the daemons that have a socket alone.
fn test_a_running_daemon_does_not_connect_to_the_daemons_that_listen() {
	dir := daemon_files_dir('probe')
	defer {
		os.rmdir_all(dir) or {}
	}
	old := os.getenv('GRAPHIFY_DAEMON_IDLE')
	defer {
		os.setenv('GRAPHIFY_DAEMON_IDLE', old, true)
	}
	os.setenv('GRAPHIFY_DAEMON_IDLE', '900', true)
	mut listener := unix.listen_stream(os.join_path(dir, 'mcp-1111111111111111.sock')) or {
		panic(err)
	}
	defer {
		listener.close() or {}
	}
	touch(dir, 'mcp-1111111111111111.log', 3600)
	exe := os.executable()
	mut d := check_daemon(0)
	assert !d.check(dir, 'mcp-2222222222222222', exe, file_stamp(exe))
	// a connection would be waiting to be accepted
	listener.set_accept_timeout(time.millisecond * 300)
	mut seen := true
	listener.wait_for_accept() or { seen = false }
	assert !seen
	assert files_in(dir) == ['mcp-1111111111111111.log', 'mcp-1111111111111111.sock']
}

// The daemon answers the sessions of two directories from one base graph, read once.
fn test_the_daemon_shares_one_base_graph_between_sessions() {
	dir := os.join_path(os.temp_dir(), 'graphify daemon ${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'src')
	os.mkdir_all(os.join_path(src, 'lib')) or { panic(err) }
	os.write_file(os.join_path(src, 'lib', 'lib.v'), 'module lib\n\npub fn shared_helper() int {\n\treturn 1\n}\n') or {
		panic(err)
	}
	out := os.join_path(dir, 'out')
	g := graphify.build_graph(graphify.Options{ root: src })
	graphify.write_bundle(g, out, graphify.ExtractReport{}) or { panic(err) }
	one := os.join_path(dir, 'one')
	two := os.join_path(dir, 'two')
	os.mkdir_all(one) or { panic(err) }
	os.mkdir_all(two) or { panic(err) }
	mut d := &Daemon{
		cfg: Config{
			graph_path: os.join_path(out, 'graph.json')
		}
	}
	for session in [one, two] {
		request := json2.encode({
			'dir':       json2.Any(session)
			'name':      json2.Any('get_node')
			'arguments': json2.Any('{"node":"shared_helper"}')
		})
		text, is_error := d.answer(request)
		assert !is_error
		assert text.contains('fn shared_helper  (lib/lib.v:3)'), text
	}
	assert d.apps.len == 2
	assert d.bases.graphs.len == 1
	// a request it can't read is an error, not a crash
	_, bad := d.answer('not json')
	assert bad
}

// shortest_path lists 5 chains of calls, or the `routes` it is given, up to 50.
fn test_shortest_path_lists_as_many_routes_as_it_is_asked_for() {
	dir := os.join_path(os.temp_dir(), 'graphify routes ${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'src')
	os.mkdir_all(src) or { panic(err) }
	mut code := 'module m\n\npub fn goal() {}\n\npub fn start() {\n'
	for i in 0 .. 7 {
		code += '\tvia_${i}()\n'
	}
	code += '}\n'
	for i in 0 .. 7 {
		code += '\nfn via_${i}() {\n\tgoal()\n}\n'
	}
	os.write_file(os.join_path(src, 'm.v'), code) or { panic(err) }
	g := graphify.build_graph(graphify.Options{ root: src })
	served := Served{
		g:       g
		project: g
	}
	mut args := {
		'a': json2.Any('start')
		'b': json2.Any('goal')
	}
	text, is_error := tool_text('shortest_path', args, served)
	assert !is_error
	assert text.contains('5. start') && !text.contains('6. start'), text
	args['routes'] = json2.Any(7)
	all, _ := tool_text('shortest_path', args, served)
	assert all.contains('7. start') && !all.contains('the 5 shortest'), all
	args['routes'] = json2.Any(0)
	one, _ := tool_text('shortest_path', args, served)
	assert one.contains('the 1 shortest') && !one.contains('2. start'), one
}

fn test_notes_are_joined_as_sentences() {
	// a worktree's note has no full stop, and ran on into the stale note after it
	assert join_notes('it is being extracted again', 'the project: out of date.') == 'it is being extracted again. The project: out of date.'
	assert join_notes('', 'out of date.') == 'out of date.'
	assert sentences(['a', '', 'b.']) == 'a. B.'
}

fn test_a_lookup_that_finds_nothing_is_told_from_an_answer() {
	assert missed('get_node', 'no symbol matches: f')
	assert missed('get_body', 'no symbol matches: f')
	assert missed('query_graph', 'no symbols match: f')
	assert missed('get_neighbors', no_neighbors)
	assert missed('shortest_path', no_path)
	assert !missed('get_node', 'fn f  (a.v:3)')
	assert !missed('overview', 'no symbol matches: f')
}

fn test_a_lookup_waits_for_the_extract_running_and_leaves_its_outcome() {
	mut app := &App{
		wt: Worktree{
			done: chan string{cap: 1}
		}
	}
	app.wt.running = true
	assert !app.wait_extract(50 * time.millisecond)
	app.wt.done <- ''
	assert app.wait_extract(50 * time.millisecond)
	// poll still takes it, so that refresh serves the graph it published
	assert app.wt.poll() && !app.wt.running
	// one taken by another call while this one waited is done as well
	app.wt.running = false
	assert app.wait_extract(50 * time.millisecond)
}

fn test_a_lookup_waiting_for_the_extract_lets_the_daemon_answer_other_sessions() {
	mut mu := sync.new_mutex()
	mut app := &App{
		wt:   Worktree{
			done: chan string{cap: 1}
		}
		held: mu
	}
	app.wt.running = true
	// another session's tool call, which takes the daemon's lock and ends the extract
	mu.lock()
	other := spawn fn [mut mu, app] () {
		mu.lock()
		app.wt.done <- ''
		mu.unlock()
	}()
	started := time.now()
	assert app.wait_extract(5 * time.second)
	assert time.since(started) < 2 * time.second
	mu.unlock()
	other.wait()
}

fn test_a_lookup_waits_for_the_extract_when_the_graph_served_is_from_before_an_update() {
	dir := os.join_path(os.temp_dir(), 'graphify stale worktree ${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'src')
	os.mkdir_all(os.join_path(src, 'lib')) or { panic(err) }
	lib := os.join_path(src, 'lib', 'lib.v')
	os.write_file(lib, 'module lib\n\npub fn helper() int {\n\treturn 1\n}\n') or { panic(err) }
	// the worktree's graph as an earlier graphify left it
	store := os.join_path(dir, 'store')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), store, graphify.ExtractReport{}) or {
		panic(err)
	}
	path := os.join_path(store, 'graph.json')
	mut app := new_app(Config{ graph_path: path }, dir, &BaseCache{}) or { panic(err) }
	app.wt = Worktree{
		graph:   path
		root:    src
		path:    path
		ready:   true
		running: true
		stale:   true
		done:    chan string{cap: 1}
	}
	// the extract publishes the worktree's graph as it is now, with helper moved down
	os.write_file(lib, 'module lib\n\nfn first() {}\n\npub fn helper() int {\n\treturn 1\n}\n') or {
		panic(err)
	}
	// and took the worktree's state as it started, as Worktree.extract does, so that
	// refresh, which looks again after it (always, with state_at long ago), finds
	// nothing changed: with no state, a run slower than two seconds extracted again
	app.wt.state = graphify.worktree_state(src)
	app.wt.state_at = 0
	done := app.wt.done
	extract := spawn fn [src, store, done] () {
		time.sleep(200 * time.millisecond)
		graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), store,
			graphify.ExtractReport{}) or { panic(err) }
		done <- ''
	}()
	text, is_error := app.answer('get_node', '{"node":"helper"}')
	extract.wait()
	assert !is_error
	// found in the old graph too, but answered from the new one
	assert text.contains('fn helper  (lib/lib.v:5)'), text
	assert !text.contains('extracted again'), text
	assert !app.wt.stale && !app.wt.running
}

fn test_a_graph_from_before_an_update_is_waited_for_once() {
	mut app := &App{
		wt: Worktree{
			running: true
			stale:   true
			done:    chan string{cap: 1}
		}
	}
	// the extract does not end in time: answered from the graph there is, and the
	// next lookups do not wait again
	app.wait_stale(50 * time.millisecond)
	assert !app.wt.stale && app.wt.running
	started := time.now()
	app.wait_stale(5 * time.second)
	assert time.since(started) < time.second
}

// write_big_tree writes `files` files of 250 functions each to `src`, module `big`:
// a tree whose graph takes long to read.
fn write_big_tree(src string, files int) {
	os.mkdir_all(src) or { panic(err) }
	for i in 0 .. files {
		mut sb := []string{}
		sb << 'module big\n'
		for j in 0 .. 250 {
			sb << 'pub fn f_${i}_${j}(a int) int {\n\treturn f_${i}_${(j + 1) % 250}(a)\n}\n'
		}
		os.write_file(os.join_path(src, 'f${i}.v'), sb.join('\n')) or { panic(err) }
	}
}

// stamp_race_fixture makes `dir`, a new folder (as the tests of graphify_test.v make
// theirs, so that it never removes what it did not make), and writes under it a large graph at `dir/graphs/g/graph.json`,
// taken from `dir/src`, and the graph an extract would publish over it at
// `dir/next/graph.json`: the same, and `marker`. It returns the two paths. The
// graph is large, so that reading it outlasts the 200 ms after which
// publish_after replaces it.
fn stamp_race_fixture(dir string) (string, string) {
	os.mkdir(dir, mode: 0o700) or { panic(err) }
	src := os.join_path(dir, 'src')
	write_big_tree(src, 80)
	graph := os.join_path(dir, 'graphs', 'g')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), graph,
		graphify.ExtractReport{}) or { panic(err) }
	os.write_file(os.join_path(src, 'marker.v'), 'module big\n\npub fn marker() {}\n') or {
		panic(err)
	}
	next := os.join_path(dir, 'next')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), next,
		graphify.ExtractReport{}) or { panic(err) }
	return os.join_path(graph, 'graph.json'), os.join_path(next, 'graph.json')
}

// publish_after puts `next` in place of `published` after 200 ms, as an extract
// publishes a graph, with graphify.atomic_replace: one step, in which a reader finds the
// old graph or the new one and never none. On Windows it waits for new_app to close the
// file, so the new graph lands once new_app has read it, while it decodes what it read.
// (Removing the file and then renaming the new one in leaves a gap in which new_app
// fails to open it: see the test below.)
fn publish_after(next string, published string) {
	time.sleep(200 * time.millisecond)
	publish_now(next, published)
}

// publish_now is the publish itself, without the wait.
fn publish_now(next string, published string) {
	graphify.atomic_replace(next, published) or { panic(err) }
}

// A reader of the graph must never find it missing while a graph is published over it: a
// removal followed by a rename leaves a gap in which a reader (new_app, in the two tests
// below) fails with "failed to open file; code: 2".
fn test_publishing_a_graph_never_leaves_it_missing_for_a_reader() {
	dir := os.join_path(os.real_path(os.temp_dir()), 'gf publish gap ${os.getpid()} ${time.now().unix_micro()}')
	os.mkdir(dir, mode: 0o700) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	published := os.join_path(dir, 'graph.json')
	os.write_file(published, 'old') or { panic(err) }
	stop := chan bool{cap: 1}
	missing := chan int{cap: 1}
	reader := spawn fn [published, stop, missing] () {
		mut gone := 0
		for {
			select {
				_ := <-stop {
					missing <- gone
					return
				}
				else {
				}
			}
			os.read_file(published) or {
				// code 2 is "not found", the failure this test is about. A read can also fail
				// while the move itself is under way, with another code (13 on Windows): not
				// counted here
				if err.code() == 2 {
					gone++
				}
				''
			}
			// without this pause, 9 of 48 runs on a busy machine (6 at once, Windows) failed:
			// the move gave up after its 2 s wait ("MoveFileEx, error 5")
			time.sleep(time.millisecond)
		}
	}()
	for i in 0 .. 150 {
		next := os.join_path(dir, 'next${i}')
		os.write_file(next, 'new ${i}') or { panic(err) }
		publish_now(next, published)
	}
	stop <- true
	reader.wait()
	gone := <-missing
	assert gone == 0, 'a reader found the published graph missing ${gone} times'
	assert (os.read_file(published) or { panic(err) }) == 'new 149'
}

// assert_served_next asserts that `app` was made from the graph from before
// (new_app read it before it was replaced, so the race the test is about happened)
// and that the next lookup answers from the graph published meanwhile.
fn assert_served_next(mut app App) {
	args := '{"node":"marker"}'
	before, _ := tool_text('get_node', json2.decode[json2.Any](args) or { panic(err) }.as_map(),
		app.served)
	assert before.starts_with('no symbol matches: '), 'the new graph was published before new_app read the old one: no race to test; make the graph larger'
	text, is_error := app.answer('get_node', args)
	assert !is_error
	assert text.contains('fn marker'), text
}

// A project's graph.json replaced while new_app reads it, as a worktree's extract that
// ends first publishes one, is served on the next lookup: the App does not keep the old
// graph under the new file's stamp. With `src_dir` set, new_app looks for no worktree
// (git), so that it starts the read at once.
fn test_a_project_graph_published_while_the_app_reads_it_is_served_next() {
	dir := os.join_path(os.real_path(os.temp_dir()), 'gf stamp race project ${os.getpid()} ${time.now().unix_micro()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	graph, next := stamp_race_fixture(dir)
	base_src := os.join_path(dir, 'base')
	os.mkdir_all(base_src) or { panic(err) }
	os.write_file(os.join_path(base_src, 'b.v'), 'module b\n\npub fn base_fn() {}\n') or {
		panic(err)
	}
	base_out := os.join_path(dir, 'base_out')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: base_src }), base_out,
		graphify.ExtractReport{}) or { panic(err) }
	publish := spawn publish_after(next, graph)
	mut app := new_app(Config{
		graph_path:   os.join_path(base_out, 'graph.json')
		projects_dir: os.join_path(dir, 'graphs')
		src_dir:      base_src
		base_root:    base_src
	}, os.join_path(dir, 'src'), &BaseCache{}) or { panic(err) }
	publish.wait()
	assert app.project_path == graph
	assert_served_next(mut app)
}

// The same for the base graph, as a V worktree's extract publishes it: replaced while
// new_app reads it, it is served on the next lookup.
fn test_a_base_graph_published_while_the_app_reads_it_is_served_next() {
	dir := os.join_path(os.real_path(os.temp_dir()), 'gf stamp race base ${os.getpid()} ${time.now().unix_micro()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	graph, next := stamp_race_fixture(dir)
	src := os.join_path(dir, 'src')
	publish := spawn publish_after(next, graph)
	mut app := new_app(Config{
		graph_path: graph
		src_dir:    src
	}, src, &BaseCache{}) or { panic(err) }
	publish.wait()
	assert app.project_path == ''
	assert_served_next(mut app)
}

// worktree_race_base writes a graph of `files` files under `fx.dir` and returns its
// graph.json. race_base_files says how many make reading it outlast a worktree's
// extract, so that the extract new_app starts is done before new_app has read the base.
fn worktree_race_base(fx FolderFixture, files int) string {
	src := os.join_path(fx.dir, 'big')
	write_big_tree(src, files)
	out := os.join_path(fx.dir, 'big_out')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), out,
		graphify.ExtractReport{}) or { panic(err) }
	return os.join_path(out, 'graph.json')
}

// race_base_files times the extract new_app would start for `dir` under `cfg`, and a
// read of `base`, written with `files` files, as new_app reads it. It returns how many
// files make that read take twice as long as the extract, at least `files` and
// at most 4000. The extract's store is removed again, so that the App the test starts
// extracts afresh. Call it inside with_cli. On a Mac the extract took 1.7 s and the
// read of 200 files 2.7 to 3.5 s; on Windows the extract outlasted that read.
fn race_base_files(cfg Config, dir string, stores string, base string, files int) int {
	project := graphify.project_for(cfg.projects_dir, dir, cfg.base_root) or { '' }
	mut sw := time.new_stopwatch()
	mut wt := start_worktree(cfg.projects_dir, dir, project, cfg.graph_path, cfg.base_root)
	assert wt.running, 'no extract was started to time'
	select {
		msg := <-wt.done {
			assert msg == '', 'the timed extract failed: ${msg}'
		}
		120 * time.second {
			assert false, 'the timed extract did not end in 120 s'
		}
	}
	extract_s := sw.elapsed().seconds()
	os.rmdir_all(graphify.worktree_store(stores, dir)) or { panic(err) }
	sw.restart()
	mut c := BaseCache{}
	c.get(base, '') or { panic(err) }
	read_s := sw.elapsed().seconds()
	mut need := files
	if read_s < 2 * extract_s {
		need = int(f64(files) * 2 * extract_s / read_s) + 1
		if need > 4000 {
			need = 4000
		}
	}
	eprintln('race_base_files: extract ${extract_s:.2f} s, read of ${files} files ${read_s:.2f} s: ${need} files')
	return need
}

// A V worktree whose first extract ends while new_app reads the base graph is served
// from its own graph at once, under that graph's stamp, as the base and not as a
// project, with the extract's outcome taken.
fn test_a_v_worktree_extracted_while_the_app_starts_is_its_base() {
	fx := folder_fixture('stamp v worktree')
	cli := build_cli()
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	// the checkout's graph, as large as it must be to be read slowly
	os.cp(worktree_race_base(fx, 200), fx.cfg.graph_path) or { panic(err) }
	stores := os.join_path(fx.dir, 'stores')
	with_cli(cli, stores, fn [fx, stores] () {
		files := race_base_files(fx.cfg, fx.wt, stores, fx.cfg.graph_path, 200)
		if files > 200 {
			os.cp(worktree_race_base(fx, files), fx.cfg.graph_path) or { panic(err) }
		}
		app := new_app(fx.cfg, fx.wt, &BaseCache{}) or { panic(err) }
		store_graph := os.join_path(graphify.worktree_store(stores, fx.wt), 'graph.json')
		assert app.wt.graph == fx.cfg.graph_path
		assert app.base_path == store_graph, 'the extract was not done when new_app had read the base: make the base larger'
		assert app.wt.ready && !app.wt.running
		assert app.stamp == file_stamp(store_graph)
		assert app.project_path == '' && app.project_stamp == ''
	})
}

// A worktree of a project whose first extract ends while new_app reads the base graph
// is served as the project, over the V tree's base, under each file's own stamp; and
// a second App there, with the worktree's graph ready, keeps that base too.
fn test_a_project_worktree_extracted_while_the_app_starts_is_its_project() {
	fx := folder_fixture('stamp project worktree')
	cli := build_cli()
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	base := worktree_race_base(fx, 200)
	// the checkout's graph as a project's, over a base of another tree
	projects := os.join_path(fx.dir, 'projects')
	os.mkdir_all(projects) or { panic(err) }
	os.cp_all(os.dir(fx.cfg.graph_path), os.join_path(projects, 'main'), true) or { panic(err) }
	cfg := Config{
		graph_path:   base
		projects_dir: projects
		base_root:    os.join_path(fx.dir, 'big')
	}
	stores := os.join_path(fx.dir, 'stores')
	with_cli(cli, stores, fn [fx, cfg, stores] () {
		files := race_base_files(cfg, fx.wt, stores, cfg.graph_path, 200)
		if files > 200 {
			worktree_race_base(fx, files)
		}
		store_graph := os.join_path(graphify.worktree_store(stores, fx.wt), 'graph.json')
		mut app := new_app(cfg, fx.wt, &BaseCache{}) or { panic(err) }
		assert app.wt.graph == os.join_path(cfg.projects_dir, 'main', 'graph.json')
		assert app.wt.ready && !app.wt.running, 'the extract was not done when new_app had read the base: make the base larger'
		assert app.base_path == cfg.graph_path
		assert app.stamp == file_stamp(cfg.graph_path)
		assert app.project_path == store_graph
		assert app.project_stamp == file_stamp(store_graph)
		// the worktree's graph is there now: another App starts from it as the project
		mut again := new_app(cfg, fx.wt, &BaseCache{}) or { panic(err) }
		defer {
			again.wait_extract(30 * time.second)
		}
		assert again.base_path == cfg.graph_path
		assert again.project_path == store_graph
		assert again.project_stamp == file_stamp(store_graph)
	})
}

// A worktree of a project whose first extract is still running when new_app has read
// the base is served from the project's own graph, under that file's stamp: the
// worktree's store had no graph when new_app looked, and the extract puts one there.
fn test_a_project_worktree_still_extracting_is_served_from_the_project() {
	fx := folder_fixture('stamp project worktree running')
	cli := build_cli()
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	projects := os.join_path(fx.dir, 'projects')
	os.mkdir_all(projects) or { panic(err) }
	os.cp_all(os.dir(fx.cfg.graph_path), os.join_path(projects, 'main'), true) or { panic(err) }
	// a base of 5 files is read in about 0.03 s, and the extract takes over a second
	cfg := Config{
		graph_path:   worktree_race_base(fx, 5)
		projects_dir: projects
		base_root:    os.join_path(fx.dir, 'big')
	}
	stores := os.join_path(fx.dir, 'stores')
	with_cli(cli, stores, fn [fx, cfg, stores] () {
		mut app := new_app(cfg, fx.wt, &BaseCache{}) or { panic(err) }
		defer {
			app.wait_extract(30 * time.second)
		}
		project := os.join_path(cfg.projects_dir, 'main', 'graph.json')
		assert app.wt.graph == project
		assert !app.wt.ready && app.wt.running, 'the extract was done before new_app had read a base of 5 files'
		assert app.project_path == project
		assert app.project_stamp == file_stamp(project)
		// the extract publishes the store's graph.json before it ends, so it is looked
		// for only once the extract is done
		assert app.wait_extract(30 * time.second)
		assert os.exists(os.join_path(graphify.worktree_store(stores, fx.wt), 'graph.json'))
	})
}

// folder_fixture is a directory with a project `main` in git, with the graph of it in
// `out`, and a worktree of it, `wt`, whose `helper` is another: `from_main` and
// `from_wt` tell which of the two a body came from. `git` has a command run.
struct FolderFixture {
	dir  string
	main string
	wt   string
	cfg  Config
}

fn fixture_git(dir string, args ...string) {
	mut cmd := ['git', '-C', dir, '-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c',
		'commit.gpgsign=false', '-c', 'core.autocrlf=false']
	cmd << args
	res := os.exec(cmd)
	assert res.exit_code == 0, res.output
}

fn folder_fixture(label string) FolderFixture {
	dir := os.join_path(os.real_path(os.temp_dir()), 'gf folder ${label} ${os.getpid()}')
	os.rmdir_all(dir) or {}
	main_dir := os.join_path(dir, 'main')
	os.mkdir_all(os.join_path(main_dir, 'lib')) or { panic(err) }
	lib := os.join_path('lib', 'lib.v')
	os.write_file(os.join_path(main_dir, lib), 'module lib\n\npub fn helper() string {\n\treturn "from_main"\n}\n') or {
		panic(err)
	}
	fixture_git(main_dir, 'init', '-q')
	fixture_git(main_dir, 'add', '.')
	fixture_git(main_dir, 'commit', '-q', '-m', 'one')
	out := os.join_path(dir, 'out')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: main_dir }), out,
		graphify.ExtractReport{}) or { panic(err) }
	wt := os.join_path(main_dir, '.claude', 'wt')
	fixture_git(main_dir, 'worktree', 'add', '-q', '-b', 'b', wt)
	os.write_file(os.join_path(wt, lib), 'module lib\n\npub fn helper() string {\n\treturn "from_wt"\n}\n') or {
		panic(err)
	}
	return FolderFixture{
		dir:  dir
		main: main_dir
		wt:   wt
		cfg:  Config{
			graph_path: os.join_path(out, 'graph.json')
			base_root:  main_dir
		}
	}
}

fn body_args(folder string) string {
	return json2.encode({
		'node':   json2.Any('helper')
		'folder': json2.Any(folder)
	})
}

// with_cli builds the graphify CLI once, for the servers of these tests to extract
// with, has them keep the worktrees' stores in `stores`, and runs `f`.
fn with_cli(cli_dir string, stores string, f fn ()) {
	old_exe := os.getenv('GRAPHIFY_MCP_EXE')
	old_stores := os.getenv('GRAPHIFY_WORKTREE_STORES')
	defer {
		os.setenv('GRAPHIFY_MCP_EXE', old_exe, true)
		os.setenv('GRAPHIFY_WORKTREE_STORES', old_stores, true)
	}
	os.setenv('GRAPHIFY_MCP_EXE', os.join_path(cli_dir, 'graphify-mcp'), true)
	os.setenv('GRAPHIFY_WORKTREE_STORES', stores, true)
	f()
}

fn build_cli() string {
	dir := os.join_path(os.temp_dir(), 'gf folder cli ${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	exe := graphify.cli_beside(os.join_path(dir, 'graphify-mcp'))
	if !os.exists(exe) {
		res := os.exec([@VEXE, '-o', exe, os.join_path(@DIR, '..', 'cli')])
		assert res.exit_code == 0, res.output
	}
	return dir
}

fn testsuite_end() {
	os.rmdir_all(os.join_path(os.temp_dir(), 'gf folder cli ${os.getpid()}')) or {}
	os.rmdir_all(os.join_path(os.temp_dir(), 'gf stdio server ${os.getpid()}')) or {}
}

fn test_a_folder_is_one_full_local_path() {
	mut all_bad := ['', ' ', 'lib', '..\\lib', 'C:lib', 'C:', '\\lib', '\\\\server\\share', '\\\\?\\C:\\lib',
		'1:\\lib', 'ab\\lib', '\\\\.\\C:\\lib', '\\\\?\\UNC\\server\\share', '\\\\?\\Volume{b75e}\\x',
		'NUL']
	// each form of Microsoft's "File path formats" but the drive and root one
	if os.user_os() == 'windows' {
		all_bad << ['/lib', '//server/share', '//?/C:/lib', '/\\server\\share']
	}
	for bad in all_bad {
		folder_of(body_args(bad)) or {
			assert err.msg().contains('folder'), err.msg()
			continue
		}
		assert false, 'accepted `${bad}`'
	}
	good := if os.user_os() == 'windows' { ['C:\\lib', 'c:/lib'] } else { ['/lib'] }
	for g in good {
		assert folder_of(body_args(g)) or { panic(err) } == g
	}
	// without one, and with one that is no string
	assert folder_of('{"node":"x"}') or { panic(err) } == ''
	assert folder_of('{"folder":null}') or { panic(err) } == ''
	assert folder_of('') or { panic(err) } == ''
	mut said := ''
	folder_of('{"folder":7}') or { said = err.msg() }
	assert said.contains('not a string'), said
}

fn test_a_folder_is_covered_by_the_root_of_the_graph_that_holds_it() {
	fx := folder_fixture('cover')
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	assert covered_root(fx.cfg, fx.main) or { panic(err) } == fx.main
	assert covered_root(fx.cfg, os.join_path(fx.main, 'lib')) or { panic(err) } == fx.main
	// a worktree, and a folder in it, are one
	assert covered_root(fx.cfg, fx.wt) or { panic(err) } == fx.wt
	assert covered_root(fx.cfg, os.join_path(fx.wt, 'lib')) or { panic(err) } == fx.wt
	$if windows {
		assert covered_root(fx.cfg, fx.wt.to_upper().replace('\\', '/') + '/') or { panic(err) } == fx.wt
	}
	// a project of the store, deeper than the base, and its worktree
	projects := os.join_path(fx.dir, 'projects')
	graphify.write_bundle(graphify.build_graph(graphify.Options{
		root: os.join_path(fx.main, 'lib')
	}), os.join_path(projects, 'lib'), graphify.ExtractReport{}) or { panic(err) }
	stored := Config{
		...fx.cfg
		projects_dir: projects
	}
	assert covered_root(stored, os.join_path(fx.main, 'lib')) or { panic(err) } == os.join_path(fx.main,
		'lib')
	assert covered_root(stored, os.join_path(fx.wt, 'lib')) or { panic(err) } == os.join_path(fx.wt,
		'lib')
	assert covered_root(stored, fx.wt) or { panic(err) } == fx.wt
	// refused: in none, not there, a file, a repository of its own in the checkout,
	// a worktree git can't tell of, and any of a shared graph's server
	other := os.join_path(fx.dir, 'other')
	nested := os.join_path(fx.main, 'nested')
	broken := os.join_path(fx.main, 'broken')
	os.mkdir_all(other) or { panic(err) }
	os.mkdir_all(os.join_path(nested, 'sub')) or { panic(err) }
	os.mkdir_all(broken) or { panic(err) }
	fixture_git(nested, 'init', '-q')
	os.write_file(os.join_path(broken, '.git'), 'gitdir: /no/such/dir\n') or { panic(err) }
	for bad in [other, os.join_path(fx.dir, 'gone'), os.join_path(fx.main, 'lib', 'lib.v'), nested,
		os.join_path(nested, 'sub'), broken] {
		covered_root(fx.cfg, bad) or {
			// it says which roots there are
			assert err.msg().contains(fx.main), err.msg()
			continue
		}
		assert false, 'covered ${bad}'
	}
	// a folder git lists no more, as one left when its worktree was removed, is the
	// checkout's, and the answer says so
	left := os.join_path(fx.main, '.claude', 'left')
	os.mkdir_all(left) or { panic(err) }
	assert covered_root(fx.cfg, left) or { panic(err) } == fx.main
	// a project whose graph is not there is not one of the roots
	os.mkdir_all(os.join_path(projects, 'empty')) or { panic(err) }
	manifest := os.read_file(os.join_path(projects, 'lib', 'manifest.json')) or { panic(err) }
	os.write_file(os.join_path(projects, 'empty', 'manifest.json'), manifest) or { panic(err) }
	os.rm(os.join_path(projects, 'lib', 'graph.json')) or { panic(err) }
	assert roots_text(stored).ends_with(': ${fx.main}'), roots_text(stored)
	// each root once, whatever the order they are listed in, and none that is empty
	for name, root in {
		'a':     '/root/a'
		'b':     '/root/b'
		'c':     '/root/c'
		'again': fx.main
		'none':  ''
	} {
		os.mkdir_all(os.join_path(projects, name)) or { panic(err) }
		os.write_file(os.join_path(projects, name, 'manifest.json'), '{"root":"${root.replace('\\', '\\\\')}"}') or { panic(err) }
		os.write_file(os.join_path(projects, name, 'graph.json'), '{}') or { panic(err) }
	}
	mut listed := roots_text(stored).all_after('worktrees: ').split(', ')
	listed.sort()
	mut all_roots := ['/root/a', '/root/b', '/root/c', fx.main]
	all_roots.sort()
	assert listed == all_roots
	mut based := roots_text(Config{ projects_dir: projects }).all_after('worktrees: ').split(', ')
	based.sort()
	assert based == all_roots
	// a server whose graph says no root covers nothing
	if _ := covered_root(Config{ graph_path: fx.cfg.graph_path }, other) {
		assert false, 'covered with no root'
	}
	if _ := covered_root(Config{ ...fx.cfg, src_dir: fx.main }, fx.main) {
		assert false, 'covered by a shared graph'
	}
}

fn test_a_call_that_names_a_worktree_is_answered_from_it() {
	fx := folder_fixture('named')
	cli := build_cli()
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	with_cli(cli, os.join_path(fx.dir, 'stores'), fn [fx] () {
		mut d := &Daemon{
			cfg: fx.cfg
		}
		// the first call waits for the extract, and is never the checkout's
		text, is_error := d.call(fx.main, 'get_body', body_args(fx.wt))
		assert !is_error, text
		assert text.contains('from_wt') && !text.contains('from_main'), text
		assert text.starts_with('(folder: this is the graph of ${fx.wt})'), text
		// a folder in it is the same App, so one extract at a time writes its store
		in_it, bad := d.call(fx.main, 'get_body', body_args(os.join_path(fx.wt, 'lib')))
		assert !bad && in_it.contains('from_wt'), in_it
		assert d.apps.len == 1
		// the session's own folder is as it was
		own, _ := d.call(fx.main, 'get_body', '{"node":"helper"}')
		assert own.contains('from_main') && !own.contains('(folder:'), own
		named, _ := d.call(fx.wt, 'get_body', body_args(fx.main))
		assert named.contains('from_main') && named.contains('(folder: this is the graph of ${fx.main})'), named
		assert d.apps.len == 2
		// an edit is waited for as the first graph is
		os.write_file(os.join_path(fx.wt, 'lib', 'lib.v'), 'module lib\n\npub fn helper() string {\n\treturn "edited_wt"\n}\n') or {
			panic(err)
		}
		time.sleep(2100 * time.millisecond)
		edited, _ := d.call(fx.main, 'get_body', body_args(fx.wt))
		assert edited.contains('edited_wt') && !edited.contains('extracted again'), edited
		// a bad folder is an error of the call, and makes no App
		_, refused := d.call(fx.main, 'get_body', body_args(fx.dir))
		assert refused && d.apps.len == 2
		// each lets the others go on while it waits, and one in use is kept, with its base
		d.drop_idle()
		assert d.apps.len == 2
		for _, app in d.apps {
			assert voidptr(app.held) == voidptr(d.mu)
			assert '${app.base_path}\n' in d.bases.graphs
		}
		// and each is dropped once idle
		for _, mut app in d.apps {
			app.used_at = 0
		}
		d.drop_idle()
		assert d.apps.len == 0
	})
}

fn test_a_new_server_replaces_the_stored_graph_of_a_named_worktree() {
	// A server starts the extract of a worktree while the graph stored for it is read.
	// On Windows an extract that has that file open, as the server had it, can't
	// replace it. Readers of it, as other sessions are, go on until the extract, which
	// removes the state file first, has been started.
	fx := folder_fixture('stored')
	cli := build_cli()
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	stores := os.join_path(fx.dir, 'stores')
	with_cli(cli, stores, fn [fx, stores] () {
		lib := os.join_path(fx.wt, 'lib', 'lib.v')
		store := graphify.worktree_store(stores, fx.wt)
		// under -prealloc no read's memory is given back: 16 readers reading without a
		// pause ran a Windows runner out of memory, so fewer readers pause between reads
		mut readers_n := 16
		mut pause := time.Duration(0)
		$if prealloc {
			readers_n = 8
			pause = 10 * time.millisecond
		}
		for round in ['first', 'second', 'third', 'fourth'] {
			os.write_file(lib, 'module lib\n\npub fn helper() string {\n\treturn "${round}_wt"\n}\n') or {
				panic(err)
			}
			mut readers := []thread int{}
			if round != 'first' {
				for _ in 0 .. readers_n {
					readers << spawn read_until_extracting(store, pause)
				}
			}
			// a server of its own, with nothing read yet
			mut d := &Daemon{
				cfg: fx.cfg
			}
			text, is_error := d.call(fx.main, 'get_body', body_args(fx.wt))
			for n in readers.wait() {
				assert n > 1, round
			}
			assert !is_error, '${round}: ${text}'
			assert text.contains('${round}_wt'), '${round}: ${text}'
		}
	})
}

// read_until_extracting reads the graph in `store` again and again until an extract
// into it has begun, and returns how often; not for ever, when none does. It waits
// `pause` between reads.
fn read_until_extracting(store string, pause time.Duration) int {
	path := os.join_path(store, 'graph.json')
	state := os.join_path(store, 'worktree-state')
	started := time.now()
	mut n := 0
	for os.exists(state) && time.since(started) < 30 * time.second {
		graphify.load_graph(path) or { break }
		n++
		time.sleep(pause)
	}
	// the state file goes just before the extract is started
	gone := time.now()
	for time.since(gone) < 100 * time.millisecond {
		graphify.load_graph(path) or { break }
		n++
		time.sleep(pause)
	}
	return n
}

fn test_a_server_without_a_daemon_answers_for_a_folder() {
	fx := folder_fixture('alone')
	cli := build_cli()
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	with_cli(cli, os.join_path(fx.dir, 'stores'), fn [fx] () {
		mut s := &Session{
			cfg:  fx.cfg
			here: fx.main
		}
		text, is_error := s.answer('get_body', body_args(fx.wt))
		assert !is_error && text.contains('from_wt'), text
		own, _ := s.answer('get_body', '{"node":"helper"}')
		assert own.contains('from_main') && !own.contains('(folder:'), own
		assert s.here == fx.main && s.folders.apps.len == 1
		// the base graphs it reads are the ones the session keeps
		assert voidptr(s.folders.bases) == voidptr(s.bases)
		kept := voidptr(s.folders)
		s.answer('get_body', body_args(fx.wt))
		assert voidptr(s.folders) == kept
		// one left idle goes when the next is named
		for _, mut app in s.folders.apps {
			app.used_at = 0
		}
		main_text, _ := s.answer('get_body', body_args(fx.main))
		assert main_text.contains('from_main'), main_text
		assert s.folders.apps.keys() == [fx.main]
	})
}

fn test_a_named_worktree_without_its_own_graph_is_an_error() {
	fx := folder_fixture('nocli')
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	// no graphify to extract it with
	with_cli(os.join_path(fx.dir, 'no cli here'), os.join_path(fx.dir, 'stores'), fn [fx] () {
		mut d := &Daemon{
			cfg: fx.cfg
		}
		text, is_error := d.call(fx.main, 'get_body', body_args(fx.wt))
		assert is_error && !text.contains('from_main'), text
		assert text.contains(fx.wt), text
	})
	// an extract that failed, one that is not done, and one that could not be done again
	for ready in [false, true] {
		mut app := new_app(fx.cfg, fx.main, &BaseCache{}) or { panic(err) }
		app.wt = Worktree{
			root:     fx.main
			state:    graphify.worktree_state(fx.main)
			state_at: time.now().unix()
			ready:    ready
			failed:   'it broke'
		}
		text, is_error := app.answer_for(fx.main, 100 * time.millisecond, 'get_body', body_args(fx.main))
		assert is_error && text.contains('it broke'), text
		app.wt.failed = ''
		app.wt.running = true
		app.wt.done = chan string{cap: 1}
		slow, not_ready := app.answer_for(fx.main, 100 * time.millisecond, 'get_body', body_args(fx.main))
		assert not_ready && slow.contains('call again'), slow
	}
}

fn test_a_wait_for_a_named_folder_longer_than_the_idle_time_keeps_its_app() {
	fx := folder_fixture('longwait')
	old := os.getenv('GRAPHIFY_DAEMON_IDLE')
	defer {
		os.setenv('GRAPHIFY_DAEMON_IDLE', old, true)
		os.rmdir_all(fx.dir) or {}
	}
	os.setenv('GRAPHIFY_DAEMON_IDLE', '2', true)
	mut d := &Daemon{
		cfg: fx.cfg
	}
	key := os.real_path(fx.main)
	mut app := new_app(fx.cfg, key, &BaseCache{}) or { panic(err) }
	app.held = d.mu
	app.wt = Worktree{
		root:     fx.main
		state:    graphify.worktree_state(fx.main)
		state_at: time.now().unix()
		running:  true
		done:     chan string{cap: 1}
	}
	d.apps[key] = app
	// used_at is set once the call, which asks git before it, has the App
	app.used_at = 0
	t := spawn d.call(fx.main, 'get_body', body_args(fx.main))
	for _ in 0 .. 600 {
		d.mu.lock()
		begun := app.used_at > 0
		d.mu.unlock()
		if begun {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	time.sleep(3500 * time.millisecond)
	d.drop_idle()
	d.mu.lock()
	kept := key in d.apps
	d.mu.unlock()
	app.wt.done <- ''
	t.wait()
	assert kept
	// and it is idle again once the call is answered
	time.sleep(2500 * time.millisecond)
	d.drop_idle()
	assert d.apps.len == 0
}

fn test_a_change_made_while_a_named_worktree_is_extracted_is_waited_for() {
	fx := folder_fixture('during')
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	mut app := new_app(fx.cfg, fx.main, &BaseCache{}) or { panic(err) }
	// an extract that is done, of the worktree before its last change; the cli it
	// would extract again with is not there, so that extract fails
	app.wt = Worktree{
		graph:   fx.cfg.graph_path
		root:    fx.main
		path:    fx.cfg.graph_path
		cli:     os.join_path(fx.dir, 'no cli')
		ready:   true
		running: true
		state:   'before the change'
		done:    chan string{cap: 1}
	}
	app.wt.done <- ''
	text, is_error := app.answer_for(fx.main, 0, 'get_body', body_args(fx.main))
	assert is_error && !text.contains('from_main'), text
}

fn test_a_named_folder_has_the_notes_and_errors_of_its_graph() {
	fx := folder_fixture('notes')
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	mut app := new_app(fx.cfg, fx.main, &BaseCache{}) or { panic(err) }
	app.note = 'the note'
	app.used_at = 0
	text, is_error := app.answer_for(fx.main, 0, 'get_body', body_args(fx.main))
	assert app.used_at > 0
	assert !is_error && text.contains('(folder: ') && text.contains('(note: the note)'), text
	assert text.contains('from_main'), text
	// an error of the tool is its own, with no header
	missing, bad := app.answer_for(fx.main, 0, 'get_body', '{}')
	assert bad && !missing.contains('(folder:'), missing
	// and a session in the folder has the App of one that names it
	mut d := &Daemon{
		cfg: fx.cfg
	}
	d.call(fx.main, 'get_body', '{"node":"helper"}')
	d.call('', 'get_body', body_args(os.join_path(fx.main, 'lib')))
	assert d.apps.len == 1
}

fn test_every_tool_takes_a_folder_and_requires_none() {
	for t in tool_list() {
		s := (json2.decode[json2.Any](t.input_schema) or { panic(err) }).as_map()
		props := (s['properties'] or { panic(t.name) }).as_map()
		assert 'folder' in props, t.name
		required := (s['required'] or { panic(t.name) }).as_array().map(it.str())
		assert 'folder' !in required, t.name
		if t.name == 'shortest_path' {
			assert required == ['a', 'b']
		}
	}
}

// A session whose daemon went away, and which finds none to connect to, reads the graphs
// itself: from then on it asks no daemon, and keeps the App it made for the next calls.
fn test_a_session_whose_daemon_is_gone_reads_the_graphs_itself() {
	fx := folder_fixture('gone daemon')
	old := os.getenv('GRAPHIFY_DAEMON_DIR')
	defer {
		os.setenv('GRAPHIFY_DAEMON_DIR', old, true)
		os.rmdir_all(fx.dir) or {}
	}
	dir := daemon_files_dir('gone2')
	defer {
		os.rmdir_all(dir) or {}
	}
	os.setenv('GRAPHIFY_DAEMON_DIR', dir, true)
	cfg := fx.cfg
	socket := os.join_path(dir, daemon_name(cfg) + '.sock')
	mut listener := unix.listen_stream(socket) or { panic(err) }
	listener.set_accept_timeout(10 * time.second)
	// takes the session's first connection, stops listening, and only then drops it, so
	// that the session finds nothing listening when it looks again
	fake := spawn fn [mut listener] () bool {
		mut conn := listener.accept() or { return false }
		listener.close() or {}
		conn.close() or {}
		return true
	}()
	mut s := &Session{
		cfg:  cfg
		here: fx.main
	}
	s.remote = unix.connect_stream(socket) or { panic(err) }
	text, is_error := s.answer('get_body', '{"node":"helper"}')
	dropped := fake.wait()
	assert dropped
	assert !is_error && text.contains('from_main'), text
	assert isnil(s.remote)
	assert !isnil(s.app)
	// the next call is answered from the same App, and counts as a use of it
	kept := voidptr(s.app)
	s.app.used_at = 0
	again, bad := s.answer('get_body', '{"node":"helper"}')
	assert !bad && again.contains('from_main'), again
	assert voidptr(s.app) == kept
	assert s.app.used_at > 0
}

// build_server builds this server's own binary once, for the tests that start it as a
// client does: with its arguments, and its requests on its stdin.
fn build_server() string {
	dir := os.join_path(os.temp_dir(), 'gf stdio server ${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	exe := os.join_path(dir, 'graphify-mcp') + $if windows { '.exe' } $else { '' }
	if !os.exists(exe) {
		res := os.exec([@VEXE, '-o', exe, @DIR])
		assert res.exit_code == 0, res.output
	}
	return exe
}

const stdio_initialize = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}'
const stdio_initialized = '{"jsonrpc":"2.0","method":"notifications/initialized"}'
const stdio_tools = '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'

fn stdio_call(id int, name string, arguments string) string {
	return '{"jsonrpc":"2.0","id":${id},"method":"tools/call","params":{"name":"${name}","arguments":${arguments}}}'
}

// stdio_run starts `exe` with `args` in `cwd`, as a client does, with the daemon off and
// every folder it would write to in `scratch`; sends it `requests`, one line each, and
// closes its stdin. It returns the replies by their id, and the server's whole output.
fn stdio_run(exe string, args []string, cwd string, scratch string, requests []string) (map[int]json2.Any, string) {
	return stdio_run_with(exe, args, cwd, scratch, requests, false)
}

// stdio_run_with is stdio_run, with the daemon on when `daemon` is set.
fn stdio_run_with(exe string, args []string, cwd string, scratch string, requests []string, daemon bool) (map[int]json2.Any, string) {
	vars := {
		'GRAPHIFY_MCP_DAEMON':      if daemon { '' } else { '0' }
		'GRAPHIFY_DAEMON_DIR':      os.join_path(scratch, 'daemon')
		'GRAPHIFY_DAEMON_IDLE':     '3'
		'GRAPHIFY_WORKTREE_STORES': os.join_path(scratch, 'stores')
		'GRAPHIFY_MCP_EXE':         ''
		'GRAPHIFY_SOURCE_DIR':      ''
	}
	mut old := map[string]string{}
	for k, _ in vars {
		old[k] = os.getenv(k)
	}
	old_cwd := os.getwd()
	defer {
		os.chdir(old_cwd) or { panic(err) }
		for k, v in old {
			os.setenv(k, v, true)
		}
	}
	for k, v in vars {
		os.setenv(k, v, true)
	}
	os.mkdir_all(os.join_path(scratch, 'daemon')) or { panic(err) }
	input := os.join_path(scratch, 'requests ${time.now().unix_micro()}.txt')
	os.write_file(input, requests.join('\n') + '\n') or { panic(err) }
	os.chdir(cwd) or { panic(err) }
	// the shell opens the requests as the server's stdin, whose end tells it its client is gone
	res := $if windows {
		// a script, so that cmd reads no quotes of ours as its own
		mut cmd := '@"${exe}"'
		for a in args {
			cmd += ' "${a}"'
		}
		script := os.join_path(scratch, 'run ${time.now().unix_micro()}.cmd')
		os.write_file(script, '${cmd} < "${input}"\r\n') or { panic(err) }
		os.exec(['cmd', '/c', script])
	} $else {
		os.setenv('GRAPHIFY_TEST_INPUT', input, true)
		mut sh := ['/bin/sh', '-c', 'exec "$0" "$@" < "$GRAPHIFY_TEST_INPUT"', exe]
		sh << args
		os.exec(sh)
	}
	mut replies := map[int]json2.Any{}
	for line in res.output.split_into_lines() {
		if !line.starts_with('{') {
			continue
		}
		any := json2.decode[json2.Any](line) or { continue }
		m := any.as_map()
		// a reply to one of ours has a whole-number id, and no method
		id := (m['id'] or { json2.null }).str()
		if id.len > 0 && id.bytes().all(it.is_digit()) && 'method' !in m {
			replies[id.int()] = any
		}
	}
	return replies, res.output
}

// reply_text is the text of a tools/call reply.
fn reply_text(replies map[int]json2.Any, id int) string {
	reply := (replies[id] or { return '' }).as_map()
	result := (reply['result'] or { return '' }).as_map()
	mut text := ''
	for part in (result['content'] or { return '' }).as_array() {
		text += (part.as_map()['text'] or { json2.null }).str()
	}
	return text
}

// The server, started with a graph, a source directory and `--projects` as a client
// starts it, serves what they name, from the session's directory, with no daemon.
fn test_the_server_serves_what_its_arguments_name() {
	fx := folder_fixture('stdio')
	exe := build_server()
	defer {
		os.rmdir_all(fx.dir) or {}
	}
	// the V tree's graph, with a function of its own; the project is `main` of the fixture
	base_src := os.join_path(fx.dir, 'base')
	os.mkdir_all(base_src) or { panic(err) }
	os.write_file(os.join_path(base_src, 'b.v'), 'module b\n\npub fn base_fn() {}\n') or {
		panic(err)
	}
	base_out := os.join_path(fx.dir, 'base_out')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: base_src }), base_out,
		graphify.ExtractReport{}) or { panic(err) }
	base := os.join_path(base_out, 'graph.json')
	projects := os.join_path(fx.dir, 'projects')
	os.mkdir_all(projects) or { panic(err) }
	os.cp_all(os.dir(fx.cfg.graph_path), os.join_path(projects, 'main'), true) or { panic(err) }
	scratch := os.join_path(fx.dir, 'scratch')
	os.mkdir_all(scratch) or { panic(err) }
	node := '{"node":"helper"}'
	// with the project store, from the project's directory: the project's helper, and the
	// base's function under it; the handshake names the server
	with_project, with_out := stdio_run(exe, [base, '--projects', projects], fx.main, scratch,
		[stdio_initialize, stdio_initialized, stdio_tools, stdio_call(3, 'get_body', node),
			stdio_call(4, 'get_node', '{"node":"base_fn"}')])
	info := ((with_project[1] or { json2.null }).as_map()['result'] or { json2.null }).as_map()['serverInfo'] or {
		json2.null
	}
	assert (info.as_map()['name'] or { json2.null }).str() == 'graphify', with_out
	assert (info.as_map()['version'] or { json2.null }).str() == '0.0.1'
	listed := (((with_project[2] or { json2.null }).as_map()['result'] or { json2.null }).as_map()['tools'] or {
		json2.null
	}).as_array().map((it.as_map()['name'] or { json2.null }).str())
	assert listed == tool_list().map(it.name)
	assert reply_text(with_project, 3).contains('from_main'), reply_text(with_project, 3)
	assert reply_text(with_project, 4).contains('base_fn'), reply_text(with_project, 4)
	// without the store, the project is not there; its flag with no value after it is no
	// reason for the server not to start
	for args in [[base], [base, '--projects']] {
		alone, out := stdio_run(exe, args, fx.main, scratch, [stdio_initialize, stdio_initialized,
			stdio_call(3, 'get_body', node), stdio_call(4, 'get_node', '{"node":"base_fn"}')])
		assert reply_text(alone, 3).starts_with('no symbol matches: '), out
		assert reply_text(alone, 4).contains('base_fn'), out
	}
	// a source directory in place of the graph's root: the body is read from there
	other := os.join_path(fx.dir, 'other')
	os.mkdir_all(os.join_path(other, 'lib')) or { panic(err) }
	os.write_file(os.join_path(other, 'lib', 'lib.v'), 'module lib\n\npub fn helper() string {\n\treturn "from_other"\n}\n') or {
		panic(err)
	}
	shared, shared_out := stdio_run(exe, [fx.cfg.graph_path, other], fx.dir, scratch, [
		stdio_initialize,
		stdio_initialized,
		stdio_call(3, 'get_body', node),
	])
	assert reply_text(shared, 3).contains('from_other'), shared_out
	// a call that names a folder is answered by the server that was started with the graph
	named, named_out := stdio_run(exe, [fx.cfg.graph_path], fx.dir, scratch, [
		stdio_initialize,
		stdio_initialized,
		stdio_call(3, 'get_body', body_args(fx.main)),
	])
	assert reply_text(named, 3).starts_with('(folder: this is the graph of ${fx.main})'), named_out
	// none of them started a daemon
	assert os.ls(os.join_path(scratch, 'daemon')) or { panic(err) } == []
}

// A server that finds a daemon, or starts one, leaves the graphs to it: it reads none
// itself, and the answer comes from the daemon.
fn test_the_server_with_a_daemon_reads_no_graph_itself() {
	exe := build_server()
	dir := os.join_path(os.temp_dir(), 'gf stdio daemon ${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'src')
	os.mkdir_all(src) or { panic(err) }
	os.write_file(os.join_path(src, 'a.v'), 'module a\n\npub fn only_fn() {}\n') or { panic(err) }
	out := os.join_path(dir, 'out')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), out, graphify.ExtractReport{}) or {
		panic(err)
	}
	scratch := os.join_path(dir, 'scratch')
	os.mkdir_all(scratch) or { panic(err) }
	replies, output := stdio_run_with(exe, [os.join_path(out, 'graph.json')], dir, scratch,
		[stdio_initialize, stdio_initialized, stdio_call(3, 'get_node', '{"node":"only_fn"}')],
		true)
	// the daemon runs for a few seconds after, and its files are not to be removed under it
	daemon_dir := os.join_path(scratch, 'daemon')
	for _ in 0 .. 150 {
		files := os.ls(daemon_dir) or { []string{} }
		if !files.any(it.ends_with('.sock')) {
			break
		}
		time.sleep(200 * time.millisecond)
	}
	assert reply_text(replies, 3).contains('only_fn'), output
	assert output.contains('started the daemon at'), output
	assert !output.contains('graphify-mcp: loaded'), output
}

// A daemon that goes away again as soon as it is connected to again is given up on: the
// session reads the graphs itself, and no longer holds the connection that failed.
fn test_a_session_whose_daemon_goes_away_twice_gives_it_up() {
	fx := folder_fixture('gone twice')
	old := os.getenv('GRAPHIFY_DAEMON_DIR')
	defer {
		os.setenv('GRAPHIFY_DAEMON_DIR', old, true)
		os.rmdir_all(fx.dir) or {}
	}
	dir := daemon_files_dir('twice')
	defer {
		os.rmdir_all(dir) or {}
	}
	os.setenv('GRAPHIFY_DAEMON_DIR', dir, true)
	socket := os.join_path(dir, daemon_name(fx.cfg) + '.sock')
	mut listener := unix.listen_stream(socket) or { panic(err) }
	listener.set_accept_timeout(10 * time.second)
	// takes two connections and drops each, so that the second is what the session
	// reconnected to
	fake := spawn fn [mut listener] () bool {
		for _ in 0 .. 2 {
			mut conn := listener.accept() or { return false }
			conn.close() or {}
		}
		listener.close() or {}
		return true
	}()
	mut s := &Session{
		cfg:  fx.cfg
		here: fx.main
	}
	s.remote = unix.connect_stream(socket) or { panic(err) }
	text, is_error := s.answer('get_body', '{"node":"helper"}')
	dropped := fake.wait()
	assert dropped
	assert !is_error && text.contains('from_main'), text
	assert isnil(s.remote)
}

// A server that has a graphify beside it says when the graph it serves was extracted by
// another build of it; one given a source directory, whose graph is another machine's,
// compares nothing.
fn test_the_server_beside_a_graphify_says_when_the_graph_is_from_another_build() {
	exe := build_server()
	dir := os.join_path(os.temp_dir(), 'gf stdio build ${os.getpid()}')
	cli := graphify.cli_beside(exe)
	defer {
		os.rm(cli) or {}
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'src')
	os.mkdir_all(src) or { panic(err) }
	os.write_file(os.join_path(src, 'a.v'), 'module a\n\npub fn only_fn() {}\n') or { panic(err) }
	out := os.join_path(dir, 'out')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), out, graphify.ExtractReport{}) or {
		panic(err)
	}
	manifest_path := os.join_path(out, 'manifest.json')
	mut manifest := (json2.decode[json2.Any](os.read_file(manifest_path) or { panic(err) }) or {
		panic(err)
	}).as_map()
	manifest['binary_hash'] = json2.Any('a build that is not the one beside the server')
	os.write_file(manifest_path, json2.encode(manifest)) or { panic(err) }
	os.write_file(cli, 'not a graphify') or { panic(err) }
	scratch := os.join_path(dir, 'scratch')
	os.mkdir_all(scratch) or { panic(err) }
	graph := os.join_path(out, 'graph.json')
	call := [stdio_initialize, stdio_initialized, stdio_call(3, 'get_node', '{"node":"only_fn"}')]
	own, own_out := stdio_run(exe, [graph], dir, scratch, call)
	assert reply_text(own, 3).contains('extracted by a different graphify build than '), own_out
	shared, shared_out := stdio_run(exe, [graph, src], dir, scratch, call)
	assert reply_text(shared, 3).contains('only_fn'), shared_out
	assert !reply_text(shared, 3).contains('different graphify build'), shared_out
}

// A lookup that finds nothing while the worktree is extracted waits for the extract, and
// is answered from the graph it publishes (App.answer).
fn test_a_lookup_that_finds_nothing_waits_for_the_extract_running() {
	dir := os.join_path(os.temp_dir(), 'graphify missed worktree ${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'src')
	os.mkdir_all(os.join_path(src, 'lib')) or { panic(err) }
	lib := os.join_path(src, 'lib', 'lib.v')
	os.write_file(lib, 'module lib\n\npub fn helper() int {\n\treturn 1\n}\n') or { panic(err) }
	store := os.join_path(dir, 'store')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), store, graphify.ExtractReport{}) or {
		panic(err)
	}
	path := os.join_path(store, 'graph.json')
	mut app := new_app(Config{ graph_path: path }, dir, &BaseCache{}) or { panic(err) }
	app.wt = Worktree{
		graph:   path
		root:    src
		path:    path
		ready:   true
		running: true
		done:    chan string{cap: 1}
	}
	// the worktree gains a function while its extract runs, which publishes the graph
	os.write_file(lib, 'module lib\n\npub fn helper() int {\n\treturn 1\n}\n\npub fn added_later() int {\n\treturn 2\n}\n') or {
		panic(err)
	}
	app.wt.state = graphify.worktree_state(src)
	app.wt.state_at = 0
	done := app.wt.done
	extract := spawn fn [src, store, done] () {
		time.sleep(200 * time.millisecond)
		graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), store,
			graphify.ExtractReport{}) or { panic(err) }
		done <- ''
	}()
	text, is_error := app.answer('get_node', '{"node":"added_later"}')
	extract.wait()
	assert !is_error
	assert text.contains('fn added_later'), text
}

// ...but one that finds what it looked for does not wait, and neither does a tool error.
fn test_a_lookup_that_finds_something_does_not_wait_for_the_extract() {
	dir := os.join_path(os.temp_dir(), 'graphify found worktree ${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'src')
	os.mkdir_all(os.join_path(src, 'lib')) or { panic(err) }
	os.write_file(os.join_path(src, 'lib', 'lib.v'), 'module lib\n\npub fn helper() int {\n\treturn 1\n}\n') or {
		panic(err)
	}
	store := os.join_path(dir, 'store')
	graphify.write_bundle(graphify.build_graph(graphify.Options{ root: src }), store, graphify.ExtractReport{}) or {
		panic(err)
	}
	path := os.join_path(store, 'graph.json')
	mut app := new_app(Config{ graph_path: path }, dir, &BaseCache{}) or { panic(err) }
	// an extract that does not end: a lookup that waited for it would take 30 s
	app.wt = Worktree{
		graph:   path
		root:    src
		path:    path
		ready:   true
		running: true
		done:    chan string{cap: 1}
	}
	app.wt.state = graphify.worktree_state(src)
	app.wt.state_at = time.now().unix()
	started := time.now()
	text, is_error := app.answer('get_node', '{"node":"helper"}')
	assert !is_error && text.contains('fn helper'), text
	missing, bad := app.answer('get_node', '{}')
	assert bad, missing
	assert time.since(started) < 10 * time.second
	assert app.wt.running
}
