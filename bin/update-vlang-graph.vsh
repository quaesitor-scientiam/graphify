#!/usr/bin/env -S v -raw-vsh-tmp-prefix tmp

// Pulls graphify and the target repo, rebuilds graphify when it is out of
// date, and re-extracts each graph that is out of date. Wired into a daily scheduler
// (Windows Task Scheduler / macOS launchd / Linux cron); can also be run by
// hand.
//
//   v run bin/update-vlang-graph.vsh                    # pull both; extract what is out of date
//   v run bin/update-vlang-graph.vsh -NoPull            # pull neither (after your own `v up`)
//   v run bin/update-vlang-graph.vsh -Force             # re-extract every graph, out of date or not
//   v run bin/update-vlang-graph.vsh -Commit <sha>      # move up to that commit, not the newest
//   v run bin/update-vlang-graph.vsh -NoBuild           # never rebuild graphify
//   v run bin/update-vlang-graph.vsh -PrintStamp        # print the build stamp and stop
//   v run bin/update-vlang-graph.vsh -PrintKey          # print the parse cache's key and stop
//
// The graph depends on graphify's own code and on the V parser it was compiled
// with (the vlib of the `v` on PATH), so a binary built before either changed
// extracts a different graph. The script records what each build saw in
// bin/.build-stamp (graphify's commit and uncommitted changes, and the git
// tree of each vlib/v directory graphify compiles in, found with
// `v -print-v-files`) and rebuilds bin/graphify (and graphify-mcp and
// graphify-hook, when present) whenever that no longer matches. A change to
// the rest of vlib, such as os or strings, doesn't rebuild.
//
// Extraction runs bin/graphify-extract, the CLI built with -prealloc, about twice
// as fast at about 1.6 times the peak memory, with the same graph. bin/graphify keeps
// the GC, as a command that holds a graph and works on it would otherwise only grow:
// `export html` takes 17 GB on the V repo, and hands its own `extract` over to the
// extractor. When this build fails, and when bin/graphify is not the build the extractor
// was made with, as after a rebuild by hand or a restore, bin/graphify extracts.
//
// -Commit makes two machines extract exactly the same source: it fast-forwards
// the repo to that commit and never moves it back or off its branch.
//
// A graph is out of date when it doesn't exist yet, or its manifest.json says it was
// extracted from another commit of its repo or by another graphify build than
// the one that extracts, or, for a project, read its vlib at another commit of the target
// repo, or a module under VMODULES at another commit of its clone (graph_out_of_date).
// Uncommitted edits aren't seen: -Force re-extracts every graph.
//
// The config's `projects` are extracted after the target repo, each into the store
// beside it, so the MCP server can layer each on it (`--projects`, FUTURE_WORK.md
// §11). A project is never pulled: it is someone's checkout.
//
// graphify's own checkout is fast-forwarded too, so a merged change reaches
// every machine on its next run; it is left alone when it has local changes
// or isn't on a branch, and a failed pull only logs a warning. A prebuilt
// bin/update-vlang-graph(.exe) beside it, which the Windows task runs, is
// rebuilt with the rest.
//
// One run goes at a time: a run holds a lock in the store (update.lock), and one
// that starts while it is held, such as the scheduled task while a run by hand is
// building, logs that and stops. A lock over an hour old was left by a run that
// died, and is taken over (acquire_lock).

import os
import time
import crypto.sha256
import x.json2

struct Config {
	vlang_repo string
	store      string
	projects   []string
}

// GraphManifest is the part of a graph's manifest.json that says whether it is out
// of date (graph_out_of_date).
struct GraphManifest {
	root          string
	source_commit string
	binary_hash   string
	library       []GraphLibrary
}

struct GraphLibrary {
	label   string
	root    string
	commit  string
	modules []GraphModule
}

struct GraphModule {
	name   string
	commit string
}

struct Options {
mut:
	no_pull     bool
	no_build    bool
	print_stamp bool
	force       bool
	commit      string
}

const stamp_name = '.build-stamp'

// the -prealloc CLI that extracts, beside bin/graphify, and the file beside it naming
// the CLI it was built with (graphify.extractor_of)
const extractor_name = $if windows { 'graphify-extract.exe' } $else { 'graphify-extract' }
const extractor_pair_suffix = '.cli-hash'

// the lock a run holds while it pulls, builds and extracts: a directory in the
// store, which only one process can create (acquire_lock)
const lock_name = 'update.lock'

// how old a lock is, in seconds, when it is taken for one left by a run that
// died; a whole run takes about 10 minutes
const lock_stale_after = i64(3600)

fn log_line(log_path string, msg string) {
	line := '${time.now().format_ss()}  ${msg}'
	println(line)
	mut f := os.open_append(log_path) or { return }
	f.writeln(line) or {}
	f.close()
}

fn log_output(log_path string, out string) {
	for line in out.split_into_lines() {
		if line.trim_space() != '' {
			log_line(log_path, line)
		}
	}
}

// compiler_names are the processes count_compilers counts: V and the C compilers and
// linkers it runs, by file name without `.exe`.
const compiler_names = ['v', 'cc', 'cc1', 'clang', 'gcc', 'cl', 'tcc', 'ld', 'link']

// RunningProcess is one process of list_processes: its id, its parent's, and its file
// name, lower case on Windows and without `.exe`.
struct RunningProcess {
	pid  int
	ppid int
	name string
}

// tlhelp32.h, or for TCC, which lacks it, what this script uses of it
$if windows {
	#include "@VMODROOT/bin/process_list_windows.h"
}

@[typedef]
struct C.PROCESSENTRY32W {
mut:
	dwSize              u32
	th32ProcessID       u32
	th32ParentProcessID u32
	szExeFile           [260]u16
}

fn C.CreateToolhelp32Snapshot(flags u32, pid u32) voidptr
fn C.Process32FirstW(snapshot voidptr, entry &C.PROCESSENTRY32W) bool
fn C.Process32NextW(snapshot voidptr, entry &C.PROCESSENTRY32W) bool

// list_processes lists the processes running, or none when they can't be read.
// Windows' own snapshot, not `tasklist`, which gives no parent; `ps` elsewhere.
fn list_processes() []RunningProcess {
	mut procs := []RunningProcess{}
	$if windows {
		snapshot := C.CreateToolhelp32Snapshot(u32(C.TH32CS_SNAPPROCESS), 0)
		if snapshot == voidptr(-1) {
			return procs
		}
		mut entry := C.PROCESSENTRY32W{}
		entry.dwSize = u32(sizeof(C.PROCESSENTRY32W))
		mut more := C.Process32FirstW(snapshot, &entry)
		for more {
			exe := unsafe { string_from_wide(&entry.szExeFile[0]) }
			procs << RunningProcess{
				pid:  int(entry.th32ProcessID)
				ppid: int(entry.th32ParentProcessID)
				name: exe.to_lower().trim_string_right('.exe')
			}
			more = C.Process32NextW(snapshot, &entry)
		}
		C.CloseHandle(snapshot)
	} $else {
		res := os.exec(['ps', '-A', '-o', 'pid=,ppid=,comm='])
		if res.exit_code != 0 {
			return procs
		}
		for line in res.output.split_into_lines() {
			// 1234 1 /usr/bin/cc
			fields := line.fields()
			if fields.len < 3 || !fields[0].bytes().all(it.is_digit())
				|| !fields[1].bytes().all(it.is_digit()) {
				continue
			}
			procs << RunningProcess{
				pid:  fields[0].int()
				ppid: fields[1].int()
				name: os.file_name(fields[2..].join(' '))
			}
		}
	}
	return procs
}

// count_compilers names the compilers in `procs` besides this run's own, counted by name
// ('v 3, clang 2'), 'none', or '' when there is no process list. Not counted: this
// process (`self`), the processes it was started from, and every child of one of those
// that is a `v`: under a `v run` of this script, the `v`s that run it. Windows keeps a
// parent's id after the parent ends, so a newer process given that id is taken for an
// ancestor, and left out of the count, as are its children if it is a `v`.
fn count_compilers(procs []RunningProcess, self int) string {
	if procs.len == 0 {
		return ''
	}
	mut by_pid := map[int]RunningProcess{}
	for p in procs {
		by_pid[p.pid] = p
	}
	// self and its ancestors; a pid reused by a newer process can make a loop
	mut own := map[int]bool{}
	mut v_ancestors := map[int]bool{}
	mut at := self
	for at !in own {
		own[at] = true
		p := by_pid[at] or { break }
		if p.name == 'v' && at != self {
			v_ancestors[at] = true
		}
		at = p.ppid
	}
	mut counts := map[string]int{}
	mut order := []string{}
	for p in procs {
		if p.name !in compiler_names || p.pid in own || p.ppid in v_ancestors {
			continue
		}
		if p.name !in counts {
			order << p.name
		}
		counts[p.name]++
	}
	if order.len == 0 {
		return 'none'
	}
	return order.map('${it} ${counts[it]}').join(', ')
}

// log_load logs the compilers running before a step whose time the log gives: a
// rebuild or an extract that takes twice its usual time beside them was sharing the
// machine.
fn log_load(log_path string) {
	busy := count_compilers(list_processes(), os.getpid())
	if busy != '' {
		log_line(log_path, 'other compilers running: ${busy}')
	}
}

fn fail(log_path string, msg string) {
	log_line(log_path, 'ERROR: ${msg}')
	log_line(log_path, '--- done ---')
	// the lock is beside the log, in the store
	release_lock(os.join_path(os.dir(log_path), lock_name))
	exit(1)
}

// acquire_lock takes the lock `lock_dir` for this run: true when it holds it, false
// when another run does, which it logs. Without it, the scheduled task that starts
// while a run by hand is building builds and extracts the same again. A lock older
// than lock_stale_after was left by a run that died, and is taken over. When no lock
// can be made at all, the run goes on without one.
fn acquire_lock(log_path string, lock_dir string) bool {
	if take_lock(lock_dir) {
		return true
	}
	if !os.is_dir(lock_dir) {
		log_line(log_path, 'WARNING: cannot create ${lock_dir}; running without a lock')
		return true
	}
	who := (os.read_file(os.join_path(lock_dir, 'owner')) or { 'an unknown run' }).trim_space()
	since := os.file_last_mod_unix(lock_dir)
	age := time.now().unix() - since
	if age < lock_stale_after {
		log_line(log_path, 'another update is running (${who}, since ${time.unix(since).local().format_ss()}); not starting a second one. If none is, delete ${lock_dir}.')
		return false
	}
	// move it aside, which only one run can do, and take its place
	aside := '${lock_dir}.stale-${time.now().unix_milli()}'
	os.rename(lock_dir, aside) or {
		log_line(log_path, 'another update took over a stale lock first; not starting a second one')
		return false
	}
	// another run may have taken it over between the look and the move, and what
	// moved is that run's new lock: put it back
	if os.file_last_mod_unix(aside) != since {
		os.rename(aside, lock_dir) or {}
		log_line(log_path, 'another update took over a stale lock first; not starting a second one')
		return false
	}
	os.rmdir_all(aside) or {}
	log_line(log_path, 'taking over a lock left ${age / 60} min ago (${who})')
	if !take_lock(lock_dir) {
		log_line(log_path, 'another update took the lock first; not starting a second one')
		return false
	}
	return true
}

// take_lock creates the lock `lock_dir`, noting this run in it (lock_owner): false
// when it can't, most often because another run holds it. A lock it can't note its
// owner in goes again, as release_lock couldn't tell it was this run's.
fn take_lock(lock_dir string) bool {
	os.mkdir(lock_dir) or { return false }
	os.write_file(os.join_path(lock_dir, 'owner'), lock_owner()) or {
		os.rmdir_all(lock_dir) or {}
		return false
	}
	return true
}

// release_lock removes the lock `lock_dir` if this run holds it: a run that went on
// past lock_stale_after may have lost it to another.
fn release_lock(lock_dir string) {
	if (os.read_file(os.join_path(lock_dir, 'owner')) or { '' }) == lock_owner() {
		os.rmdir_all(lock_dir) or {}
	}
}

// lock_owner names this run in the lock it holds.
fn lock_owner() string {
	return 'pid ${os.getpid()}'
}

fn parse_args(args []string) !Options {
	mut o := Options{}
	mut i := 0
	for i < args.len {
		match args[i] {
			'-NoPull' {
				o.no_pull = true
			}
			'-NoBuild' {
				o.no_build = true
			}
			'-Force' {
				o.force = true
			}
			'-PrintStamp' {
				o.print_stamp = true
			}
			'-Commit' {
				if i + 1 >= args.len {
					return error('-Commit needs a commit')
				}
				o.commit = args[i + 1]
				i++
			}
			else {
				return error('unknown argument `${args[i]}`')
			}
		}
		i++
	}
	if o.no_pull && o.commit != '' {
		return error('-NoPull and -Commit contradict each other')
	}
	return o
}

fn git(repo string, args ...string) os.Result {
	mut cmd := ['git', '-C', repo]
	cmd << args
	return os.exec(cmd)
}

fn head_of(repo string) string {
	return git(repo, 'rev-parse', 'HEAD').output.trim_space()
}

// pull_graphify fast-forwards graphify's own checkout. It doesn't touch one
// with uncommitted changes or a detached HEAD, which someone is working in,
// and a failure is a warning: the run goes on with the code it has.
fn pull_graphify(log_path string, root string) {
	if git(root, 'symbolic-ref', '-q', 'HEAD').exit_code != 0 {
		log_line(log_path, 'graphify: not on a branch; not pulling it')
		return
	}
	if git(root, 'status', '--porcelain', '--untracked-files=no').output.trim_space() != '' {
		log_line(log_path, 'graphify: local changes; not pulling it')
		return
	}
	before := head_of(root)
	pull := git(root, 'pull', '--ff-only', '--quiet')
	if pull.exit_code != 0 {
		log_line(log_path, 'WARNING: graphify pull failed: ${pull.output.trim_space()}')
		return
	}
	after := head_of(root)
	if after != before {
		log_line(log_path, 'graphify: updated ${before#[..10]} -> ${after#[..10]}.')
	}
}

// move_to_commit fast-forwards `repo` to `commit`, fetching first. It refuses
// to move back or sideways, which would need a reset or a detached HEAD.
fn move_to_commit(repo string, commit string) !string {
	fetch := git(repo, 'fetch')
	if fetch.exit_code != 0 {
		return error('git fetch failed: ${fetch.output.trim_space()}')
	}
	full := git(repo, 'rev-parse', '--verify', '${commit}^{commit}')
	if full.exit_code != 0 {
		return error('no commit `${commit}` in ${repo}, even after fetching')
	}
	target := full.output.trim_space()
	if head_of(repo) == target {
		return 'Already at ${target[..10]}.'
	}
	if git(repo, 'merge-base', '--is-ancestor', target, 'HEAD').exit_code == 0 {
		return error('${repo} is already past ${target[..10]}; not moving it back')
	}
	merge := git(repo, 'merge', '--ff-only', target)
	if merge.exit_code != 0 {
		return error('cannot fast-forward to ${target[..10]}: ${merge.output.trim_space()}')
	}
	return 'Fast-forwarded to ${target[..10]}.'
}

// find_v is the V compiler to build graphify with: the `v` on PATH, or else
// the one that compiled this script (launchd's PATH lacks /usr/local/bin).
fn find_v() string {
	return os.find_abs_path_of_executable('v') or { @VEXE }
}

// set_vroot gives the extracts the V tree to read vlib and VMODULES against, as
// VROOT. An extract otherwise looks for the `v` on PATH, which a scheduled run's
// PATH may lack (launchd's lacks /usr/local/bin) or may hold outside a V tree, and
// without one it extracts no library at all, saying nothing. A VROOT already set
// is kept; otherwise it is the tree of the `v` on PATH, else of the `v` that runs
// this script (VEXE, which `v run` sets), else of the one that compiled it. A tree
// in V's cache is passed over: a script V3 can't compile is compiled by its
// v1-fallback (~/.cache/v/v1-fallback/0.5.2), whose vlib is V 0.5.2's.
fn set_vroot(log_path string) {
	if os.getenv('VROOT') == '' {
		for v in [os.find_abs_path_of_executable('v') or { '' }, os.getenv('VEXE'), @VEXE] {
			if v == '' {
				continue
			}
			tree := os.dir(os.real_path(v))
			if tree.replace('\\', '/').contains('/v1-fallback/') {
				continue
			}
			if os.is_dir(os.join_path(tree, 'vlib', 'builtin')) {
				os.setenv('VROOT', tree, true)
				break
			}
		}
	}
	vroot := os.getenv('VROOT')
	if vroot == '' {
		log_line(log_path, 'no V tree found: extracting without vlib and VMODULES')
		return
	}
	mut vmodules := os.getenv('VMODULES')
	if vmodules == '' {
		vmodules = os.join_path(os.home_dir(), '.vmodules')
	}
	if !os.is_dir(vmodules) {
		vmodules = '(none)'
	}
	log_line(log_path, 'libraries: vlib from ${vroot}, VMODULES ${vmodules}')
}

// build_stamp names what a graphify build depends on: graphify's commit (plus its
// uncommitted changes), the compiler that builds it, `v version`, and the vlib and
// thirdparty (libgc) it compiles in, as their git trees (plus their uncommitted
// changes). A new compiler counts even when vlib/v's parser, all the graph is read
// through, is the same: vlang/v#30996 changed only the C backend, and graphify-mcp
// went on losing live strings to the GC until it was rebuilt. A rebuild after each
// `v up` is about a minute on top of the re-extract the moved vlib asks for anyway.
fn build_stamp(graphify_root string, v_exe string) !string {
	v_root := os.dir(os.real_path(v_exe))
	mut lines := []string{}
	lines << 'graphify ${head_of(graphify_root)}'
	diff := git(graphify_root, 'diff', 'HEAD', '--', '*.v', 'cmd', 'v.mod')
	if diff.output.trim_space() != '' {
		lines << 'graphify-diff ${sha256.hexhash(diff.output)}'
	}
	lines << 'compiler ${os.exec([v_exe, 'version']).output.trim_space()}'
	for dir in ['vlib', 'thirdparty'] {
		tree := git(v_root, 'rev-parse', 'HEAD:${dir}')
		if tree.exit_code == 0 {
			lines << '${dir} ${tree.output.trim_space()}'
		} else {
			// `v` isn't a git checkout
			lines << '${dir} ${os.join_path(v_root, dir)}'
		}
	}
	v_diff := git(v_root, 'diff', 'HEAD', '--', 'vlib', 'thirdparty')
	if v_diff.exit_code == 0 && v_diff.output.trim_space() != '' {
		lines << 'v-diff ${sha256.hexhash(v_diff.output)}'
	}
	return lines.join('\n')
}

// key_source_exts are the files beside a compiled-in V file that a build can compile in
// too, through `#include` or `#flag`, and parse_key takes in: vlib/builtin holds C files
// and headers such as core_windows.c and prealloc_atomics.h.
const key_source_exts = ['.c', '.h', '.m', '.S']

// parse_key names what decides what a file extracts to: the content of every V file
// compiled into the CLI (`v -print-v-files cmd/cli`, run in graphify's checkout), and of
// every C file and header in the directories they are in (key_source_exts), each by its
// path in graphify's checkout or in the V tree, and thirdparty (libgc), as build_stamp
// names it. The CLI and its extractor are built with it (`-d graphify_cache_key`), and
// key their parse cache on it instead of their own hash (graphify.parse_key), so a
// rebuild for a new compiler alone, which build_stamp takes in, keeps the cache. The
// compiler itself is not in it: a change to how V compiles these files that changes what
// the binary extracts goes unseen until one of them changes. The extractor's -prealloc
// compiles in the same files. '' when a file can't be listed or read, or is in neither
// tree: the builds then key the cache on their hash, as one built by hand does.
fn parse_key(graphify_root string, v_exe string) string {
	v_root := os.real_path(os.dir(os.real_path(v_exe)))
	own_root := os.real_path(graphify_root)
	// as compile_one builds it, from graphify's checkout: V finds `import graphify` in the
	// working directory, so from another one it would list another checkout's files
	cwd := os.getwd()
	os.chdir(own_root) or { return '' }
	listed := os.exec([v_exe, '-print-v-files', 'cmd/cli'])
	os.chdir(cwd) or {}
	if listed.exit_code != 0 {
		return ''
	}
	mut paths := []string{}
	mut dirs := map[string]bool{}
	for line in listed.output.split_into_lines() {
		if line.trim_space() == '' {
			continue
		}
		path := os.real_path(line.trim_space())
		paths << path
		dirs[os.dir(path)] = true
	}
	if paths.len == 0 {
		return ''
	}
	for dir, _ in dirs {
		for name in os.ls(dir) or { return '' } {
			path := os.join_path(dir, name)
			if os.file_ext(name) in key_source_exts && os.is_file(path) {
				paths << path
			}
		}
	}
	mut lines := []string{}
	for path in paths {
		content := os.read_file(path) or { return '' }
		mut rel := ''
		for prefix in [own_root, v_root] {
			if path.starts_with(prefix + os.path_separator) {
				tree := if prefix == own_root { 'graphify' } else { 'v' }
				rel = '${tree}:' + path[prefix.len + 1..].replace('\\', '/')
				break
			}
		}
		if rel == '' {
			return ''
		}
		lines << '${rel} ${sha256.hexhash(content)}'
	}
	lines.sort()
	third := git(v_root, 'rev-parse', 'HEAD:thirdparty')
	lines << if third.exit_code == 0 {
		'thirdparty ${third.output.trim_space()}'
	} else {
		'thirdparty ${os.join_path(v_root, 'thirdparty')}'
	}
	third_diff := git(v_root, 'diff', 'HEAD', '--', 'thirdparty')
	if third_diff.exit_code == 0 && third_diff.output.trim_space() != '' {
		lines << 'thirdparty-diff ${sha256.hexhash(third_diff.output)}'
	}
	return sha256.hexhash(lines.join('\n'))
}

// Build is one binary to build: where it goes, whether with -prod, and V's arguments.
// `prod` (-prod: optimised, link-time) is for the CLI and the MCP server. The CLI
// takes 2 min to build where a plain build takes 8 s, but it is what extracts and
// answers queries: a plain CLI extracts vlang in about 80 s against 25-50 s, and
// answers 4x slower. The MCP server takes 29 s against 3 s, and starts in 1.2 s
// against 7 s and answers 3-6x faster (get_node 5 ms against 16 ms, query_graph 70 ms
// against 330 ms; macOS, V 4b1f3e2, whose plain builds use TCC). The hook takes 36 s
// and 6 s, and answers about as fast either way (a call 0.04 s against 0.03 s).
struct Build {
	out  string
	prod bool
	args []string
}

// Compiled is how compiling a Build went: the compiler's output, and how long it took.
struct Compiled {
	ok     bool
	output string
	secs   f64
}

// new_binary is where a Build of `out` is compiled to, beside it (install_one).
fn new_binary(out string) string {
	return out + '.new' + $if windows { '.exe' } $else { '' }
}

// compile_one compiles one binary to new_binary(b.out), leaving the one in use alone.
// rebuild_if_stale runs one per binary at once, each in a thread of its own.
// Not os.exec: on Windows each compiler inherits the others' output pipes, so
// os.exec returns only once every compile running beside it has ended too (a
// 1 s command beside a 6 s one took 6.4 s), and each would log the longest one's time.
// Asking whether the compiler is still running, and reading only what is waiting in
// its pipes, times each one on its own, and a compiler that writes more than a pipe
// holds still ends.
fn compile_one(v_exe string, b Build) Compiled {
	sw := time.new_stopwatch()
	tmp := new_binary(b.out)
	mut args := ['-o', tmp]
	if b.prod {
		args.insert(0, '-prod')
	}
	args << b.args
	// On Windows a program os.Process can't start ends this whole run (exit 1, the lock
	// held for an hour), where os.exec only failed the build. A `v` gone since build_stamp
	// ran it fails the build here; one still there that can't start, as when `v up`
	// replaces it at that moment, still ends the run.
	if !os.is_file(v_exe) {
		return Compiled{
			ok:     false
			output: 'cannot run ${v_exe}: it is gone'
		}
	}
	mut p := os.new_process(v_exe)
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	mut out := []string{}
	for p.is_alive() {
		read_waiting(mut p, mut out)
		time.sleep(100 * time.millisecond)
	}
	secs := sw.elapsed().seconds()
	read_waiting(mut p, mut out)
	p.wait()
	ok := p.code == 0 && p.err == ''
	if p.err != '' {
		out << p.err
	}
	p.close()
	if !ok {
		discard_new(b.out)
	}
	return Compiled{
		ok:     ok
		output: out.join('')
		secs:   secs
	}
}

// discard_new removes a binary compile_one built for `out` that is not installed, and
// the `.manifest` the Windows linker leaves beside it.
fn discard_new(out string) {
	tmp := new_binary(out)
	os.rm(tmp) or {}
	os.rm(tmp + '.manifest') or {}
}

// read_waiting reads what a child has written so far, without waiting for more.
fn read_waiting(mut p os.Process, mut out []string) {
	for p.is_pending(.stdout) {
		out << p.stdout_read()
	}
	for p.is_pending(.stderr) {
		out << p.stderr_read()
	}
}

// install_one swaps the binary compile_one built for `out` in, so a running copy (the
// MCP server, on Windows) never blocks the build.
fn install_one(out string) ! {
	tmp := new_binary(out)
	if os.exists(out) {
		// Windows lets a running program be renamed but not deleted, so a
		// copy set aside by an earlier build may still be in use: take a name
		// that is free, and clear away every copy no longer running
		remove_old_copies(out)
		mut old := out + '.old'
		if os.exists(old) {
			old = '${out}.old-${time.now().unix_milli()}'
		}
		os.rename(out, old) or {
			discard_new(out)
			return error('cannot replace ${out}: ${err}')
		}
		os.rm(old) or {}
	}
	os.rename(tmp, out)!
	// The Windows linker leaves a `<name>.manifest` beside each exe it writes; the
	// manifest is already embedded in the exe, so the sidecar is only litter.
	os.rm(tmp + '.manifest') or {}
	os.rm(out + '.manifest') or {}
}

// remove_old_copies deletes the copies of `out` that earlier builds set
// aside, `<out>.old` and `<out>.old-<time>`; one still running stays.
fn remove_old_copies(out string) {
	bin_dir := os.dir(out)
	prefix := os.file_name(out) + '.old'
	for name in os.ls(bin_dir) or { return } {
		if name == prefix || name.starts_with(prefix + '-') {
			os.rm(os.join_path(bin_dir, name)) or {}
		}
	}
}

// remove_build_leftovers deletes the `.<name>.v3cc.*` directories that V's
// compiler leaves beside a binary it built (each holds a ~2 MB C file). Only
// ones older than an hour go, so a build still running keeps its own.
fn remove_build_leftovers(bin_dir string) {
	cutoff := time.now().unix() - 3600
	for name in os.ls(bin_dir) or { return } {
		path := os.join_path(bin_dir, name)
		if name.starts_with('.') && name.contains('.v3cc.') && os.is_dir(path)
			&& os.file_last_mod_unix(path) < cutoff {
			os.rmdir_all(path) or {}
		}
	}
}

// extractor_path is where the extractor is built for the CLI `exe`: beside it.
fn extractor_path(exe string) string {
	return os.join_path(os.dir(exe), extractor_name)
}

// extract_binary is the binary that extracts, as graphify.extract_handover picks it:
// the extractor, when it was built with the CLI `exe`, unless GRAPHIFY_NO_EXTRACTOR
// says to extract with the CLI, as when an extract runs out of memory under -prealloc.
fn extract_binary(exe string) string {
	if os.getenv('GRAPHIFY_NO_EXTRACTOR') != '' {
		return exe
	}
	extractor := extractor_path(exe)
	paired := os.read_file(extractor + extractor_pair_suffix) or { return exe }
	cli_hash := sha256.hexhash(os.read_file(exe) or { return exe })
	return if os.exists(extractor) && paired.trim_space() == cli_hash { extractor } else { exe }
}

// rebuild_if_stale rebuilds graphify's binaries when bin/.build-stamp no
// longer matches, and reports whether it did.
fn rebuild_if_stale(log_path string, root string, exe string) !bool {
	v_exe := find_v()
	stamp := build_stamp(root, v_exe)!
	stamp_path := os.join_path(root, 'bin', stamp_name)
	old := os.read_file(stamp_path) or { '' }
	extractor := extractor_path(exe)
	if old == stamp && os.exists(exe) && os.exists(extractor) {
		return false
	}
	log_line(log_path, 'graphify is out of date; rebuilding...')
	log_load(log_path)
	os.chdir(root)!
	ext := $if windows { '.exe' } $else { '' }
	// what the CLI and the extractor key their parse cache on (parse_key)
	key := parse_key(root, v_exe)
	key_args := if key != '' { ['-d', 'graphify_cache_key=${key}'] } else { []string{} }
	if key == '' {
		log_line(log_path, 'WARNING: cannot name what graphify is built from; its parse cache is keyed on the binary')
	}
	mut cli_args := key_args.clone()
	cli_args << 'cmd/cli'
	mut extractor_args := ['-prealloc']
	extractor_args << key_args
	extractor_args << 'cmd/cli'
	// the CLI first, then the extractor: install order below
	mut builds := [Build{exe, true, cli_args}, Build{extractor, true, extractor_args}]
	mcp := os.join_path(root, 'bin', 'graphify-mcp' + ext)
	if os.exists(mcp) {
		builds << Build{mcp, true, ['cmd/mcp_server']}
	}
	hook := os.join_path(root, 'bin', 'graphify-hook' + ext)
	if os.exists(hook) {
		builds << Build{hook, false, ['build', 'cmd/hooks/graphify_hook.vsh']}
	}
	// this script, prebuilt for the Windows task; it is running, which the
	// swap in install_one allows
	updater := os.join_path(root, 'bin', 'update-vlang-graph' + ext)
	if os.exists(updater) {
		builds << Build{updater, false, ['build', 'bin/update-vlang-graph.vsh']}
	}
	// They don't depend on each other, so they compile at once: the three -prod
	// builds take 18-32 s each on their own (Windows, idle). Nothing is installed until all are done.
	sw := time.new_stopwatch()
	mut threads := []thread Compiled{}
	for b in builds {
		threads << spawn compile_one(v_exe, b)
	}
	compiled := threads.wait()
	log_line(log_path, 'compiled ${builds.len} binaries at once in ${sw.elapsed().seconds():.1f}s')
	for i, b in builds {
		c := compiled[i]
		failed := if c.ok { '' } else { ', failed' }
		log_line(log_path, '  ${os.file_name(b.out)}: ${c.secs:.1f}s${failed}')
		if !c.ok {
			log_output(log_path, c.output)
		}
	}
	// the CLI is what extracts; without it there is nothing to run, and nothing
	// else is installed, so the binaries stay one build
	if !compiled[0].ok {
		for b in builds {
			discard_new(b.out)
		}
		return error('building ${os.file_name(exe)} failed')
	}
	install_one(exe) or {
		for b in builds {
			discard_new(b.out)
		}
		return err
	}
	// the others only serve the graph: a failure is logged, the extract goes
	// ahead, and the stamp stays old so the next run tries them again
	mut all_built := true
	pair := extractor + extractor_pair_suffix
	// the CLI just installed
	cli_hash := sha256.hexhash(os.read_file(exe)!)
	// an extractor of older code must not extract: until this build, bin/graphify does
	os.rm(pair) or {}
	for i, b in builds {
		if i == 0 {
			continue
		}
		if !compiled[i].ok {
			log_line(log_path, 'WARNING: building ${os.file_name(b.out)} failed')
			all_built = false
			if b.out == extractor {
				os.rm(extractor) or {}
			}
			continue
		}
		install_one(b.out) or {
			log_line(log_path, 'WARNING: ${err}')
			all_built = false
			if b.out == extractor {
				os.rm(extractor) or {}
			}
			continue
		}
		if b.out == extractor {
			os.write_file(pair, cli_hash)!
		}
	}
	if all_built {
		os.write_file(stamp_path, stamp)!
		log_line(log_path, 'rebuilt graphify')
	} else {
		log_line(log_path, 'rebuilt graphify, except as warned; the next run tries again')
	}
	return true
}

fn main() {
	root := @VMODROOT
	// before the config, which the key doesn't read: a test runs it on a copy of the
	// checkout that has none
	if '-PrintKey' in os.args[1..] {
		println(parse_key(root, find_v()))
		return
	}
	config_path := os.join_path(root, 'graphify.config.json')
	if !os.exists(config_path) {
		eprintln('Missing config: ${config_path}\nCopy graphify.config.json.example to graphify.config.json and edit it for your setup.')
		exit(1)
	}
	config_content := os.read_file(config_path) or {
		eprintln('Could not read config: ${err}')
		exit(1)
	}
	config := json2.decode[Config](config_content) or {
		eprintln('Could not parse config: ${err}')
		exit(1)
	}
	opts := parse_args(os.args[1..]) or {
		eprintln('${err}')
		exit(1)
	}
	if opts.print_stamp {
		println(build_stamp(root, find_v()) or {
			eprintln('${err}')
			exit(1)
		})
		return
	}

	vlang := config.vlang_repo
	store := config.store
	exe_name := $if windows { 'graphify.exe' } $else { 'graphify' }
	graphify_exe := os.join_path(root, 'bin', exe_name)
	log_path := os.join_path(store, 'update.log')

	// a first run has no store yet, for its log or its lock
	os.mkdir_all(store) or {}
	log_line(log_path, '--- vlang graph update start ---')
	lock_dir := os.join_path(store, lock_name)
	if !acquire_lock(log_path, lock_dir) {
		log_line(log_path, '--- done ---')
		return
	}
	remove_build_leftovers(os.join_path(root, 'bin'))

	// graphify first: a change to it must be built before it extracts
	if !opts.no_pull {
		pull_graphify(log_path, root)
	}

	// pull first: the pull can bring V parser changes the rebuild must see
	if opts.commit != '' {
		log_line(log_path, 'moving to ${opts.commit}...')
		before := head_of(vlang)
		msg := move_to_commit(vlang, opts.commit) or {
			fail(log_path, err.msg())
			return
		}
		log_line(log_path, msg)
	} else if !opts.no_pull {
		log_line(log_path, 'git pull...')
		before := head_of(vlang)
		pull := git(vlang, 'pull', '--ff-only', '--quiet')
		if pull.exit_code != 0 {
			log_output(log_path, pull.output)
			fail(log_path, 'git pull failed')
		}
		after := head_of(vlang)
		if after == before {
			log_line(log_path, 'Already up to date.')
		} else {
			n := git(vlang, 'rev-list', '--count', '${before}..${after}').output.trim_space()
			log_line(log_path, 'Updated ${before#[..10]} -> ${after#[..10]} (${n} commits).')
		}
	}

	if !opts.no_build {
		rebuild_if_stale(log_path, root, graphify_exe) or {
			fail(log_path, err.msg())
			return
		}
	}

	set_vroot(log_path)

	extract_exe := extract_binary(graphify_exe)
	// a pull or a rebuild shows as a graph out of date
	exe_hash := sha256.hexhash(os.read_file(extract_exe) or { '' })
	vlang_head := head_of(vlang)
	vlang_graph := store_project_dir(store, vlang)
	why := if opts.force { 'forced' } else { graph_out_of_date(vlang_graph, vlang_head, exe_hash, '') }
	if why == '' {
		log_line(log_path, 'The graph is up to date. Skipping extract.')
	} else {
		log_line(log_path, 'extracting graph (${why})...')
		log_load(log_path)
		start := time.now()
		result := os.exec([extract_exe, 'extract', vlang, '--store', store])
		log_output(log_path, result.output)
		if result.exit_code != 0 {
			fail(log_path, 'extract failed')
		}
		elapsed_s := int(time.now().unix() - start.unix())
		log_line(log_path, 'done in ${elapsed_s}s')
	}
	mut failed := []string{}
	for project in config.projects {
		extract_project(log_path, extract_exe, project, store, exe_hash, vlang_head, opts.force) or {
			log_line(log_path, 'ERROR: ${err}')
			failed << project
		}
	}
	if failed.len > 0 {
		fail(log_path, 'project extract failed: ${failed.join(', ')}')
	}
	log_line(log_path, '--- done ---')
	release_lock(lock_dir)
}

// extract_project extracts one project into the store, as `extract --store` names
// it, when its graph is out of date (graph_out_of_date) or `force` is set.
fn extract_project(log_path string, exe string, project string, store string, exe_hash string, vlang_head string, force bool) ! {
	if !os.is_dir(project) {
		return error('${project}: no such directory')
	}
	out := store_project_dir(store, project)
	why := if force {
		'forced'
	} else {
		graph_out_of_date(out, head_of(project), exe_hash, vlang_head)
	}
	if why == '' {
		log_line(log_path, '${project}: up to date')
		return
	}
	log_line(log_path, 'extracting ${project} (${why})...')
	log_load(log_path)
	result := os.exec([exe, 'extract', project, '--store', store])
	log_output(log_path, result.output)
	if result.exit_code != 0 {
		return error('${project}: extract failed')
	}
}

// store_project_dir is the directory `extract --store` writes the graph of the
// project at `root` to, as graphify.store_project_dir picks it: the one whose
// manifest names that root, else one named after it, with `-2` and so on after it
// when another project of that name has it.
fn store_project_dir(store string, root string) string {
	real := os.real_path(root)
	for name in os.ls(store) or { []string{} } {
		text := os.read_file(os.join_path(store, name, 'manifest.json')) or { continue }
		m := json2.decode[GraphManifest](text) or { continue }
		if m.root != '' && os.real_path(m.root) == real {
			return os.join_path(store, name)
		}
	}
	stem := os.base(real)
	mut out := os.join_path(store, stem)
	for n := 2; os.exists(os.join_path(out, 'manifest.json')); n++ {
		out = os.join_path(store, '${stem}-${n}')
	}
	return out
}

// graph_out_of_date says why the graph in `dir` is out of date, or '' when it isn't:
// it doesn't exist, or its manifest says it was extracted from another commit than
// `head`, by another graphify than the one hashing to `exe_hash`, or, given
// `vlib_head`, from a vlib at another commit than that, or from a module under
// VMODULES at another commit than its clone is at now. A commit that can't be told
// ('', not a git checkout) is not compared.
fn graph_out_of_date(dir string, head string, exe_hash string, vlib_head string) string {
	if !os.exists(os.join_path(dir, 'graph.json')) {
		return 'no graph yet'
	}
	m := json2.decode[GraphManifest](os.read_file(os.join_path(dir, 'manifest.json')) or {
		''
	}) or { return 'no manifest' }
	if head != '' && m.source_commit != head {
		return 'its commit moved'
	}
	if exe_hash != '' && m.binary_hash != exe_hash {
		return 'graphify was rebuilt'
	}
	// extracted when no V tree was found (set_vroot), and one is now. The target
	// repo's own graph records no libraries (its vlib is itself), so only a
	// project's, which passes its vlib_head, can lack them.
	if vlib_head != '' && m.library.len == 0 && os.getenv('VROOT') != '' {
		return 'it was extracted without its libraries'
	}
	if vlib_head != '' {
		for l in m.library {
			if l.label == 'vlib' && l.commit != '' && l.commit != vlib_head {
				return 'vlib moved'
			}
		}
	}
	for l in m.library {
		for mod in l.modules {
			if mod.commit != '' && mod.commit != head_of(os.join_path(l.root, mod.name)) {
				return '${mod.name} moved'
			}
		}
	}
	return ''
}
