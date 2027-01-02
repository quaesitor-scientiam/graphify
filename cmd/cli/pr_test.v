module main

import os
import graphify

// A stand-in for gh: it answers the three questions `graphify pr` asks, from the
// environment, and fails on any other.
const fake_gh = "import os

fn main() {
	line := os.args[1..].join(' ')
	if os.getenv('FAKE_GH_FAILS') != '' {
		eprintln(os.getenv('FAKE_GH_FAILS'))
		exit(1)
	}
	if line.starts_with('pr view ') {
		println(os.getenv('FAKE_GH_PAGE'))
	} else if line.starts_with('api --hostname example.test --paginate repos/o/n/pulls/7/commits') {
		println(os.getenv('FAKE_GH_LIST'))
	} else if line == 'api --hostname example.test repos/o/n/pulls/7 --jq .commits' {
		println(os.getenv('FAKE_GH_COUNT'))
	} else {
		eprintln('fake gh: ' + line)
		exit(1)
	}
}
"

fn cli_must(cmd []string) string {
	res := os.exec(cmd)
	assert res.exit_code == 0, '${cmd}: ${res.output}'
	return res.output.trim_space()
}

fn cli_git(dir string, args ...string) string {
	mut cmd := ['git', '-C', dir, '-c', 'user.name=t', '-c', 'user.email=t@t.invalid', '-c',
		'commit.gpgsign=false']
	cmd << args
	return cli_must(cmd)
}

fn cli_commit(dir string, text string) string {
	os.write_file(os.join_path(dir, 'a.v'), text) or { panic(err) }
	cli_git(dir, 'add', '.')
	cli_git(dir, 'commit', '-q', '-m', 'a')
	return cli_git(dir, 'rev-parse', 'HEAD')
}

fn test_the_command_reports_a_pull_request_takes_a_lock_and_removes_what_it_made() {
	raw := os.join_path(os.temp_dir(), 'graphify_pr_cli_${os.getpid()}')
	os.rmdir_all(raw) or {}
	os.mkdir_all(raw)!
	tmp := os.real_path(raw)
	old_dir := os.getwd()
	defer {
		os.chdir(old_dir) or {}
		os.rmdir_all(tmp) or {}
	}
	exe := $if windows { '.exe' } $else { '' }
	cli := os.join_path(tmp, 'graphify${exe}')
	cli_must([@VEXE, '-o', cli, os.join_path(@VMODROOT, 'cmd', 'cli')])
	gh_source := os.join_path(tmp, 'gh.v')
	os.write_file(gh_source, fake_gh)!
	bin := os.join_path(tmp, 'bin')
	os.mkdir_all(bin)!
	cli_must([@VEXE, '-o', os.join_path(bin, 'gh${exe}'), gh_source])

	origin := os.join_path(tmp, 'origin')
	clone := os.join_path(tmp, 'clone')
	os.mkdir_all(origin)!
	cli_git(origin, 'init', '-q', '-b', 'main')
	before := 'module m\n\nfn p() {}\n\nfn user() {\n\tp()\n}\n\nfn top() {\n\tuser()\n}\n'
	fork := cli_commit(origin, before)
	cli_git(origin, 'checkout', '-q', '-b', 'topic')
	after := before.replace('fn p() {}', 'fn p() {\n\tprintln(1)\n}') + '\nfn q() {}\n'
	head := cli_commit(origin, after)
	cli_git(origin, 'update-ref', 'refs/pull/7/head', head)
	cli_git(origin, 'checkout', '-q', 'main')
	cli_git(tmp, 'clone', '-q', origin, clone)

	os.setenv('PATH', bin + os.path_delimiter + os.getenv('PATH'), true)
	os.setenv('XDG_CACHE_HOME', os.join_path(tmp, 'cache'), true)
	os.unsetenv('GRAPHIFY_WORKTREE_STORES')
	os.setenv('FAKE_GH_PAGE', 'https://example.test/o/n/pull/7', true)
	os.setenv('FAKE_GH_LIST', head, true)
	os.setenv('FAKE_GH_COUNT', '1', true)
	store := os.join_path(tmp, 'store')
	cli_must([cli, 'extract', clone, '--out', os.join_path(store, 'm'), '--no-library'])
	os.chdir(clone)!
	run := [cli, 'pr', '7', '--store', store]
	remove := [cli, 'pr', '7', '--remove', '--store', store]

	report := cli_must(run).replace('\r\n', '\n')
	assert report.contains('note: extracting'), report
	assert report.contains('pull request 7: ${fork[..10]}..${head[..10]}'), report
	assert report.contains('added (1)\n  m.q '), report
	assert report.contains('changed (1)\n  m.p ') && report.contains('called by m.user'), report
	assert !report.contains('removed ('), report
	// `top` calls `user`, which calls the changed `p`: affected, two steps away
	assert report.contains('also affected m.top ') && report.contains('m.p <-calls- m.user <-calls- m.top'), report
	// one step reaches the callers only, and says there is more
	shallow := cli_must([cli, 'pr', '7', '--depth', '1', '--store', store]).replace('\r\n', '\n')
	assert shallow.contains('called by m.user') && !shallow.contains('also affected'), shallow
	assert shallow.contains('more than 1 step away are not followed'), shallow
	for bad in ['0', '00', 'x', '-1', '+1', '1.5', '1e3', '1234567890'] {
		res := os.exec([cli, 'pr', '7', '--depth', bad, '--store', store])
		assert res.exit_code != 0 && res.output.contains('--depth needs a whole number'), res.output
	}
	project := graphify.worktree_store(os.join_path(os.cache_dir(), 'graphify', 'pr'), clone)
	head_folder := os.join_path(project, '7', 'head')
	assert os.read_file(os.join_path(head_folder, 'a.v'))!.contains('fn q()')
	// a graph that is still good is not extracted again
	assert !cli_must(run).contains('note: extracting')

	lock_file := os.join_path(os.cache_dir(), 'graphify', 'pr.lock')
	mut held := graphify.pr_lock(lock_file, project, 7)!
	for cmd in [run, remove] {
		res := os.exec(cmd)
		assert res.exit_code != 0 && res.output.contains('another run is working'), res.output
	}
	assert os.exists(os.join_path(project, '7', 'head', 'a.v'))
	held.release()

	// the lock of another request is not in the way
	mut other := graphify.pr_lock(lock_file, project, 8)!
	cli_must(remove)
	other.release()
	assert !os.exists(project)

	// the list is not the request's when its length is not the count GitHub gives
	for count in ['300', '0'] {
		os.setenv('FAKE_GH_COUNT', count, true)
		res := os.exec(run)
		assert res.exit_code != 0 && res.output.contains('lists at most 250'), res.output
	}
	for page in ['nonsense', 'https://example.test/o/n/issues/7',
		'https://example.test/o/n/pull/7/files'] {
		os.setenv('FAKE_GH_PAGE', page, true)
		res := os.exec(run)
		assert res.exit_code != 0 && res.output.contains('gh gave no page'), res.output
	}
	os.setenv('FAKE_GH_FAILS', 'not signed in', true)
	res := os.exec(run)
	assert res.exit_code != 0 && res.output.contains('pr: gh pr: not signed in'), res.output
}
