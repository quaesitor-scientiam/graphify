module graphify

import v.flat

// Field uses: which declarations read a field, and which change it.
//
// The body walk records each `x.name` that isn't a call, and each field a struct literal
// sets, as a `reads` or a `writes` edge from the declaration the body is in. The edge
// carries its receiver as a method call's does (receiver_of), and resolve_edges finds the
// field on the receiver's type (field_targets), through the same steps that type a call's
// receiver (infer.v). A use whose struct can't be worked out keeps the field's bare name
// and is marked `undeclared`, so that explain can say how many of them there are.
//
// A `writes` edge says the use changes the field in place: an assignment to it or to an
// element of it, `++` and `--`, `<<`, a struct literal's `name: value`, `mut x.name` handed
// to a function, a `for mut` loop over it, and a call of a method on it, or on an element of
// it, that takes its receiver as `mut`. Setting `x.a.b` changes b and reads a. A change made
// through a pointer kept from `&x.name` is not seen; taking the pointer is a read.
//
// The fields of builtin's string, array and map (`len` above all), and a channel's, are not
// recorded: nearly every function reads one, and who does answers no question worth the space.

// FieldRole is what the walk met around a selector before reaching it.
enum FieldRole {
	callee  // `x.f` in `x.f()`, which record_call records
	written // the use changes the field
}

// builtin_containers are the types whose fields' uses are not recorded.
const builtin_containers = ['string', 'array', 'map']

// record_field_uses records the field uses the node `n` is, and notes in f.field_roles what
// it says about the selectors below it, which the walk reaches after it.
fn (mut f V3File) record_field_uses(id flat.NodeId, n &flat.Node, kids []flat.NodeId, ctx V3CallCtx, mut edges []Edge, mut seen map[string]bool) {
	if n.is_mut && n.kind in [.selector, .index] {
		// `f(mut x.name)`
		f.mark_written(id)
	}
	match n.kind {
		.call {
			if kids.len == 0 {
				return
			}
			callee := f.node(kids[0])
			if callee.kind == .selector {
				f.field_roles[int(kids[0])] = .callee
				ck := f.kids(kids[0])
				if ck.len == 1 {
					f.note_method(ck[0], callee.value_text())
				}
			}
			for k in kids[1..] {
				// `f(name: value)` sets a field of f's last parameter, whose type this file
				// doesn't say
				c := f.node(k)
				if c.kind == .field_init && c.value_text() != '' {
					f.add_field_use(.writes, c.value_text(), '', '', '', f.placed_line(c), ctx, mut
						edges, mut seen)
				}
			}
		}
		.assign, .selector_assign, .index_assign {
			// several targets and values alternate, `a, b = 1, 2` as a, 1, b, 2, and the
			// targets with no value of their own come last, `a, b = f()` as a, f(), b
			targets := if n.kind == .assign && n.value_text().int() > 1 {
				n.value_text().int()
			} else {
				1
			}
			values := kids.len - targets
			for i in 0 .. targets {
				at := if i < values { 2 * i } else { values + i }
				if at < kids.len {
					f.mark_written(kids[at])
				}
			}
		}
		.postfix {
			if kids.len > 0 && n.op in [.inc, .dec] {
				f.mark_written(kids[0])
			}
		}
		.expr_stmt {
			// `x.name << v` as a statement appends; as a value it is a shift
			if kids.len == 1 && f.node(kids[0]).kind == .infix
				&& f.node(kids[0]).op == .left_shift {
				f.mark_written(f.kids(kids[0])[0])
			}
		}
		.for_in_stmt {
			// `for mut v in x.name`, which the parser marks on the loop, not on v
			if kids.len >= 3 && n.op == .amp {
				f.mark_written(kids[2])
			}
		}
		.struct_init, .assoc {
			if n.value_text() == '' {
				return
			}
			recipe := 't:' + f.type_text(n.value_text())
			for i, k in kids {
				if f.node(k).kind != .field_init {
					continue
				}
				// `Point{1, 2}` sets the fields in the order they are declared in
				mut name := f.node(k).value_text()
				if name == '' {
					name = nth_field + i.str()
				}
				line := f.literal_field_line(n, k) or { continue }
				f.add_field_use(.writes, name, '', recipe, '', line, ctx, mut edges, mut seen)
			}
		}
		.selector {
			mut kind := EdgeKind.reads
			if role := f.field_roles[int(id)] {
				if role == .callee {
					return
				}
				kind = .writes
			}
			if !f.may_name_field(n, kids, ctx) {
				return
			}
			rt, recipe := f.receiver_of(kids[0], ctx)
			f.add_field_use(kind, n.value_text(), rt, recipe, f.field_methods[int(id)] or { '' },
				f.placed_line(n), ctx, mut edges, mut seen)
		}
		else {}
	}
}

// nth_field starts the name a raw use has for a field a literal sets without naming it, by
// its place, `#1`, until its struct is known (named_field).
const nth_field = '#'

// elem_of starts the name of a method called on an element of a field, once for each index:
// `x.name[i].m()` calls `[]m` on x.name.
const elem_of = '[]'

// note_method notes the method called on the field that the expression `id` is, or is an
// element of. Whether it changes the field is known once it is resolved (changes_receiver). A
// slice of the field, `x.name[1..]`, is another value.
fn (mut f V3File) note_method(id flat.NodeId, method string) {
	mut cur := id
	mut name := method
	for {
		n := f.node(cur)
		if n.kind == .selector {
			f.field_methods[int(cur)] = name
			return
		}
		kids := f.kids(cur)
		if n.kind == .index && kids.len > 0 && n.value_text() != 'range' {
			name = elem_of + name
		} else if n.kind != .paren || kids.len == 0 {
			return
		}
		cur = kids[0]
	}
}

// literal_field_line is the line that the struct literal `lit` names its field `id` on, or, for
// one set without a name, the line its value starts on. The parser places the field where its
// value ends, so the name is looked for before the value. none for a field whose name isn't
// written, of a literal the parser makes up, `$embed_file('x')`.
fn (f &V3File) literal_field_line(lit &flat.Node, id flat.NodeId) ?int {
	name := f.node(id).value_text()
	mut value := f.node(id).pos.offset
	kids := f.kids(id)
	if kids.len > 0 && f.node(kids[0]).pos.offset > lit.pos.offset {
		value = f.node(kids[0]).pos.offset
	}
	if name == '' || lit.pos.offset <= 0 {
		return if value > 0 { f.line_of(value) } else { f.body_line }
	}
	for i := int_min(int(value), f.src.len) - name.len; i > int(lit.pos.offset); i-- {
		if f.src[i] != name[0] || f.src[i..i + name.len] != name {
			continue
		}
		mut after := i + name.len
		for after < f.src.len && f.src[after].is_space() {
			after++
		}
		if after < f.src.len && f.src[after] == `:` {
			return f.line_of(i32(i))
		}
	}
	return none
}

// mark_written notes that the field the expression `id` is, or is an element of, is changed:
// name for `x.name`, `x.name[i]` and `(x.name)`. Any other expression has no such field.
fn (mut f V3File) mark_written(id flat.NodeId) {
	mut cur := id
	for int(cur) >= 0 {
		n := f.node(cur)
		if n.kind == .selector {
			f.field_roles[int(cur)] = .written
			return
		}
		kids := f.kids(cur)
		if n.kind !in [.index, .paren] || kids.len == 0 {
			return
		}
		cur = kids[0]
	}
}

// may_name_field reports whether the selector `n` can be a field of a value. It is none when
// what is before the dot is a module (`os.args`) or has a capital, as a type (`Color.red`,
// `os.Signal.int`), a type parameter (`T.name`) and another language's prefix (`C.errno`)
// have and a value can't, unless it is an embedded struct (`u.Base.id`); nor when what is
// after the dot is a comptime name or an embedded struct's.
fn (f &V3File) may_name_field(n &flat.Node, kids []flat.NodeId, ctx V3CallCtx) bool {
	name := n.value_text()
	if kids.len != 1 || name == '' || name == '$' || name[0].is_capital() {
		return false
	}
	base := f.node(kids[0])
	if base.kind !in [.ident, .selector] {
		return true
	}
	v := base.value_text()
	if v == '' {
		return false
	}
	if base.kind == .ident {
		// a constant or a global may have its module's name too, which resolve_field_use tells
		return f.names_value(v, ctx) || v == f.mod_id.all_after_last('.')
	}
	if !v[0].is_capital() {
		return true
	}
	// an embedded struct of a value, `u.Base`, and not a type of a module, `os.Signal`
	owner := f.kids(kids[0])
	return owner.len == 1
		&& (f.node(owner[0]).kind != .ident || f.names_value(f.node(owner[0]).value_text(), ctx))
}

// names_value reports whether the word `name` is a value, and not a type, an import or the
// file's own module (`main.Color.red`). A local may have a module's name, `for doc in docs`
// beside `import document as doc`.
fn (f &V3File) names_value(name string, ctx V3CallCtx) bool {
	return name in ctx.vars || (name !in ['', 'main', f.mod_id.all_after_last('.')]
		&& name !in f.imports && !name[0].is_capital())
}

// add_field_use adds one use of the field `name`, on the receiver receiver_of gives, or its
// line to the edge that an equal use in the declaration made. `method` is the method called
// on the field, if one is.
fn (f &V3File) add_field_use(kind EdgeKind, name string, rt string, recipe string, method string, line int, ctx V3CallCtx, mut edges []Edge, mut seen map[string]bool) {
	build := ctx.site_build()
	key := 'use\x00${int(kind)}\x00${name}\x00${rt}\x00${recipe}\x00${method}'
	if key in seen {
		for i := edges.len - 1; i >= 0 && edges[i].from == ctx.from; i-- {
			e := edges[i]
			if e.kind == kind && e.to == name && e.recv_type == rt && e.recv_recipe == recipe
				&& e.arg_sites == method {
				edges[i] = Edge{
					...e
					lines: add_line(e.lines, line)
					build: either_build(e.build, build)
				}
				return
			}
		}
	}
	seen[key] = true
	edges << Edge{
		from:        ctx.from
		to:          name
		kind:        kind
		recv_type:   rt
		recv_recipe: recipe
		arg_sites:   method
		file:        f.rel
		lines:       [line]
		build:       build
	}
}

// resolve_field_use is the edges a raw field use stands for: one to each field it may be of
// (field_targets), one that keeps the bare name, `undeclared`, when its struct isn't known,
// and none when it is no use to record.
fn (mut inf Infer) resolve_field_use(e Edge) []Edge {
	mut receivers := []InferredType{}
	if t := inf.receiver(e) {
		receivers << t
	}
	// a field the narrowed type lacks is the declared type's
	if t := inf.fallback_receiver(e) {
		receivers << t
	}
	for t in receivers {
		if inf.is_builtin_container(t, e.file) {
			return []
		}
		name := inf.named_field(t, e.to, e.file) or { return [] }
		targets := inf.field_targets(t, name, e.file, 0)
		if targets.len > 0 {
			return targets.map(Edge{
				from:       e.from
				to:         it.field_id
				kind:       if e.kind == .writes || inf.changes_receiver(it, e) {
					EdgeKind.writes
				} else {
					.reads
				}
				// its struct is worked out from a type, as an inferred call's is
				provenance: .inferred
				file:       e.file
				lines:      e.lines
				build:      e.build
			})
		}
		// `f.show` without a call is the method as a value
		if _ := inf.method_on(t, e.to, e.file, 0) {
			return []
		}
	}
	// a field with no name to count it under, or the module's own `mod.name`, no field at all
	mod := (inf.scope_of[e.file] or { FileScope{} }).mod.all_after_last('.')
	if e.to.starts_with(nth_field) || e.recv_recipe == 'g:' + mod {
		return []
	}
	return [
		Edge{
			from:       e.from
			to:         e.to
			kind:       e.kind
			provenance: .undeclared
			file:       e.file
			lines:      e.lines
			build:      e.build
		},
	]
}

// named_field is the name of the field a raw use is of: its own, or for one a literal of the
// type `t` sets by its place, that of the field declared there. none when that isn't known: a
// struct that embeds another takes a value for that one too, and its place isn't recorded.
fn (inf &Infer) named_field(t InferredType, name string, file string) ?string {
	if !name.starts_with(nth_field) {
		return name
	}
	u := inf.unalias(t, file)
	named := strip_generic_args(bare_type(u.text))
	if !is_named_type(named) {
		return none
	}
	qual := if named.contains('.') { named.all_before_last('.') } else { '' }
	decl := inf.named_decl(named.all_after_last('.'), qual, u, file)?
	if decl.id in inf.embeds_of {
		return none
	}
	names := inf.fields_of[decl.id] or { return none }
	return names[name[nth_field.len..].int()] or { return none }
}

// is_builtin_container reports whether `t` is a string, an array, a map or a channel, or an
// alias of one.
fn (inf &Infer) is_builtin_container(t InferredType, file string) bool {
	text := bare_type(inf.unalias(t, file).text)
	return text in builtin_containers || text.starts_with('[') || text.starts_with('map[')
		|| text.starts_with('chan ')
}

// field_targets is the field `name` of the type `t`, as field_of finds it. A field that every
// variant of a sum type has is that field of each variant, since the value may hold any of them.
fn (inf &Infer) field_targets(t InferredType, name string, file string, depth int) []InferredType {
	ft := inf.field_of(t, name, file, 0) or { return [] }
	if depth < embed_depth {
		u := inf.unalias(t, file)
		named := strip_generic_args(bare_type(u.text))
		qual := if named.contains('.') { named.all_before_last('.') } else { '' }
		if is_named_type(named) {
			if decl := inf.named_decl(named.all_after_last('.'), qual, u, file) {
				mut out := []InferredType{}
				for v in inf.sum_variants[decl.id] or { []string{} } {
					for vt in inf.field_targets(InferredType{
						text: v
						mod:  decl.mod
						file: decl.file
					}, name, file, depth + 1) {
						if !out.any(it.field_id == vt.field_id) {
							out << vt
						}
					}
				}
				if out.len > 0 {
					return out
				}
			}
		}
	}
	return if ft.field_id == '' { [] } else { [ft] }
}

// changes_receiver reports whether the method that `e` says is called on the field, of type
// `t`, or on an element of it (elem_of), takes its receiver as `mut`.
fn (inf &Infer) changes_receiver(t InferredType, e Edge) bool {
	if e.arg_sites == '' {
		return false
	}
	mut on := t
	mut method := e.arg_sites
	for method.starts_with(elem_of) {
		on = inf.unalias(on, e.file)
		on.text = elem_type(bare_type(on.text)) or { return false }
		method = method[elem_of.len..]
	}
	id := inf.method_on(on, method, e.file, 0) or { return false }
	return (inf.sig_of[id] or { '' }).all_after('fn ').starts_with('(mut ')
}

// keeps_use reports whether the index keeps the field use `e`: one from a declaration the
// graph has, to a field it has or to a bare name.
fn (idx &Index) keeps_use(e Edge) bool {
	return idx.has(e.from) && (e.provenance == .undeclared || idx.has(e.to) || e.to in idx.lib_by_id)
}

// field_use_counts is the report's line on the field uses among `edges`, none without any.
fn field_use_counts(edges []Edge) []string {
	uses := edges.filter(it.is_field_use())
	if uses.len == 0 {
		return []
	}
	unplaced := uses.count(it.provenance == .undeclared)
	return ['- reads and writes: ${uses.len - unplaced} placed on a field, ${unplaced} not placed (the struct could not be worked out)']
}

// explain_uses is the lines explain adds for the field `s`: who reads it, who changes it, and
// how many uses of a field of its name could be of it or of another. With `uncertain`, those
// are listed too. A graph with no field uses, one extracted before they were recorded, adds
// none: saying nobody uses the field would be a guess. Nor is it said of one that is `called`,
// through the function it holds.
fn (g Graph) explain_uses(idx Index, s Symbol, uncertain bool, called bool) []string {
	uses := idx.uses
	mut under_uses := []Edge{}
	if !isnil(idx.under) {
		under_uses = idx.under.uses.filter(idx.from_under(it.from))
	}
	if uses.len == 0 && under_uses.len == 0 {
		return []
	}
	if s.file.contains('builtin/') && s.parent.all_after_last('.') in builtin_containers {
		return ['used by       : not recorded for a string, an array or a map']
	}
	// a merged graph's ids and names start with the label of the graph they come from
	label_len := if s.id.contains('::') { s.id.all_before_last('::').len + 2 } else { 0 }
	bare := s.id[..label_len] + s.name
	mut read_by := CallList{}
	mut changed_by := CallList{}
	mut unknown := CallList{}
	for i, list in [uses, under_uses] {
		for e in list {
			if e.provenance == .undeclared {
				// the V tree under a project can't use a field of the project's
				if e.to == bare && (i == 0 || idx.from_under(s.id)) {
					unknown.add(label(idx, e.from), e.lines, e.build)
				}
			} else if e.to == s.id {
				if e.kind == .writes {
					changed_by.add(label(idx, e.from), e.lines, e.build)
				} else {
					read_by.add(label(idx, e.from), e.lines, e.build)
				}
			}
		}
	}
	mut out := []string{}
	if changed_by.labels.len > 0 {
		out << 'changed by    : ${capped(changed_by.items())}'
	}
	if read_by.labels.len > 0 {
		out << 'read by       : ${capped(read_by.items())}'
	}
	if out.len == 0 && !called {
		out << 'used by       : nothing found'
	}
	if unknown.labels.len > 0 {
		mut n := 0
		for l in unknown.labels {
			n += unknown.lines[l].len
		}
		more := if n == 1 { '1 more use' } else { '${n} more uses' }
		items := unknown.items()
		where := if !uncertain {
			''
		} else if items.len > 10 {
			': ' + items[..10].join(', ') + ' (+${items.len - 10} more)'
		} else {
			': ' + items.join(', ')
		}
		out << 'not placed    : ${more} of a `.${s.name}` whose struct could not be worked out${where}'
	}
	return out
}
