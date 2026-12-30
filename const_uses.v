module graphify

import v.flat

// Uses of constants. The walk can't know which names are constants, since another file may
// declare one, so it records a candidate for each name it meets that could be one: a `references`
// edge to `const_use` and the name, qualified by its module's path when the source names it
// through an import or with the file's own module. resolve_edges turns a candidate into an edge to the constant it can
// see, and drops every other.
const const_use = 'const\x00'

// record_const_use records the candidate the node `n` is, if it is one: a name that is no
// local, or `mod.name` through an import or with the file's own module. A call's callee is
// none (the call is the edge), nor is a name a `:=` declares.
fn (mut f V3File) record_const_use(id flat.NodeId, n &flat.Node, kids []flat.NodeId, ctx V3CallCtx, mut edges []Edge) {
	match n.kind {
		.call {
			if kids.len > 0 {
				f.not_uses[int(kids[0])] = true
				// `handlers[0]()` calls what `handlers` holds
				callee := f.node(kids[0])
				ck := f.kids(kids[0])
				if callee.kind == .index && ck.len > 0 {
					f.not_uses[int(ck[0])] = true
				}
			}
		}
		.decl_assign {
			// targets and values alternate; with several targets for one value, mark
			// them all, as such a value is an expression or a block, never a bare name
			step := if kids.len == 2 * decl_count(n.value_text()) { 2 } else { 1 }
			for i := 0; i < kids.len; i += step {
				f.not_uses[int(kids[i])] = true
			}
		}
		.ident {
			name := n.value_text()
			if name.contains('[') {
				// `match x { [size]int {} }`, a type the parser keeps as a name
				f.add_size_uses(ctx.from, name, f.body_line, mut edges)
			} else if int(id) !in f.not_uses && name !in ctx.vars {
				f.add_const_use(ctx.from, f.imported_name(name), f.body_line, mut edges)
			}
		}
		.selector {
			if kids.len != 1 || f.node(kids[0]).kind != .ident {
				return
			}
			base := f.node(kids[0]).value_text()
			path := f.module_named(base) or { return }
			if base in ctx.vars {
				return
			}
			// the base is a module, whatever constant has its name
			f.not_uses[int(kids[0])] = true
			if int(id) !in f.not_uses {
				f.add_const_use(ctx.from, path + '.' + n.value_text(), f.body_line, mut edges)
			}
		}
		.array_literal {
			// `[size]int[1, 2]`, whose type only this node keeps
			f.add_size_uses(ctx.from, n.typ_text(), f.body_line, mut edges)
		}
		else {}
	}
}

// module_named is the path of the module `base` names in this file: an import's, or the
// file's own named in full, `a.size` in module `a`, by its module clause: a file's id is its
// folder's, which may be named unlike the module, `main` among them.
fn (f &V3File) module_named(base string) ?string {
	if path := f.imports[base] {
		return path
	}
	if base == f.declared {
		return f.mod_id
	}
	return none
}

// imported_name is `name` with its module's path when a selective import brings it in. V
// rejects such an import of a constant, so in code V accepts the name is a function's or a
// type's: qualified, it is looked up in that module, not among the constants of the file's
// module and builtin's.
fn (f &V3File) imported_name(name string) string {
	if path := f.selected[name] {
		return path + '.' + name
	}
	return name
}

// add_const_use records that `from` names what may be the constant `name` on `line`.
fn (f &V3File) add_const_use(from string, name string, line int, mut edges []Edge) {
	if name == '' || name == '_' {
		return
	}
	edges << Edge{
		from:  from
		to:    const_use + name
		kind:  .references
		file:  f.rel
		lines: [line]
	}
}

// add_size_uses records a candidate for each name in the size of a fixed array written in
// the type `t`, which the parser keeps as text: `[size]int`, `map[string][m.size + 1]u8`.
// The fields of an anonymous struct are read too.
fn (f &V3File) add_size_uses(from string, t string, line int, mut edges []Edge) {
	if aid := f.anon[base_name(t)] {
		for k in f.kids(aid) {
			f.add_size_uses(from, f.node(k).typ_text(), line, mut edges)
		}
		return
	}
	if !t.contains('[') {
		return
	}
	for name in size_names(t) {
		f.add_const_use(from, f.size_name(name), line, mut edges)
	}
}

// size_name is the name `name`, written in an array's size, with its module's path. A
// dotted name whose first part names no module is none, as in an expression.
fn (f &V3File) size_name(name string) string {
	if !name.contains('.') {
		return f.imported_name(name)
	}
	path := f.module_named(name.all_before('.')) or { return '' }
	return path + '.' + name.all_after('.')
}

// size_names lists the names, dotted ones whole, inside the brackets of the type `t` that
// size an array: those of `map[K]V` and of a generic's arguments, `Box[T]`, follow a name,
// and name types.
fn size_names(t string) []string {
	mut names := []string{}
	// one entry per open bracket: whether it sizes an array
	mut open := []bool{}
	mut i := 0
	for i < t.len {
		c := t[i]
		if c == `[` {
			named := i > 0 && (t[i - 1].is_alnum() || t[i - 1] == `_`)
			open << !named || joined_param(t, i)
		} else if c == `]` {
			if open.len > 0 {
				open.pop()
			}
		} else if c.is_letter() || c == `_` {
			mut j := i
			for j < t.len && (t[j].is_alnum() || t[j] == `_` || t[j] == `.`) {
				j++
			}
			// `0x10` is a number, not the name `x10`
			if open.len > 0 && open.last() && !t[i - 1].is_alnum() {
				names << t[i..j]
			}
			i = j
			continue
		}
		i++
	}
	return names
}

// joined_param says whether the `[` at `at` of the type `t` opens the size of a fixed array
// parameter of a function type, which V3 writes after the parameter's name, `x[size] int`:
// only then does a space follow the closing `]`.
fn joined_param(t string, at int) bool {
	mut depth := 0
	for i in at .. t.len {
		if t[i] == `[` {
			depth++
		} else if t[i] == `]` {
			depth--
			if depth == 0 {
				return i + 1 < t.len && t[i + 1] == ` `
			}
		}
	}
	return false
}

// ConstCands is the constants a candidate can be.
struct ConstCands {
mut:
	by_name map[string][]TypeCand
	// shared holds the ids that several programs declare each their own constant under,
	// which an edge to the id would confuse
	shared map[string]bool
	// mains holds the files of standalone programs (main_unit_files)
	mains map[string]bool
	// globals holds `<module id> <name>` of each global, and declared the module name each
	// file states: a global named like the module takes the way through that name
	globals  map[string]bool
	declared map[string]string
}

fn const_cands(symbols []Symbol, mains map[string]bool, roots []string) ConstCands {
	mut cc := ConstCands{
		mains: mains
	}
	// id -> the first file that declares it as part of a program of its own
	mut program_of := map[string]string{}
	for s in symbols {
		if s.kind == .global {
			cc.globals[s.parent + ' ' + s.name] = true
		} else if s.kind == .mod_ {
			cc.declared[s.file] = s.signature.all_after('module ')
		}
		if s.kind != .constant {
			continue
		}
		cc.by_name[s.name] << TypeCand{
			id:   s.id
			mod:  s.parent
			file: s.file
			copy: copy_of(s.file, roots)
		}
		if s.file in mains || is_test_file(s.file) {
			if first := program_of[s.id] {
				if first != s.file {
					cc.shared[s.id] = true
				}
			} else {
				program_of[s.id] = s.file
			}
		}
	}
	return cc
}

// find is the constant the candidate `name` is when used at `site`, or none when the site
// sees no constant of the name, or several. A qualified name is its import's module's; a
// bare one, or one qualified by the site's own module, is that module's, and a bare one
// else builtin's. One qualified by the site's own module is none where a global of that
// module has the module's name. It is `inferred` when constants of the name are several.
fn (cc &ConstCands) find(name string, site DeclSite) ?CallResolution {
	named := cc.by_name[name.all_after_last('.')] or { return none }
	cands := named.filter(it.in_copy_of(site) && !test_private(it.file, site.file))
	mut seen := []TypeCand{}
	qual := if name.contains('.') { name.all_before_last('.') } else { '' }
	// `registry.value` in module `registry` is the field of a global `registry`, if it has one
	if qual == site.mod && site.mod + ' ' + cc.declared[site.file] in cc.globals {
		return none
	}
	if qual != '' && qual != site.mod {
		seen = exact_types(cands.filter(import_reaches(it.mod, qual) && it.file !in cc.mains),
			qual)
	} else {
		seen = cands.filter(it.mod == site.mod
			&& site.sees_in_module(it.file, it.file in cc.mains))
		if seen.len == 0 && qual == '' {
			seen = cands.filter(import_reaches(it.mod, 'builtin') && it.file !in cc.mains)
		}
	}
	id := only_type_id(seen)?
	if id in cc.shared {
		return none
	}
	return CallResolution{
		id:       id
		inferred: named.any(it.id != id)
	}
}
