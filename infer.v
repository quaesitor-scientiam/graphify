module graphify

// Receiver type inference: resolve_edges' way of telling which `contains` a
// call `x.contains()` means when the code doesn't write x's type. At
// extraction, each such call records a recipe for x's type (see recipe in
// backend_v.v), such as "the return type of os.read_file, then the type of
// that type's field `name`". With the whole graph built, Infer follows the
// recipe through the signatures and field types the graph records, and picks
// the method of that name on the type it arrives at.
//
// It works only from declarations, never from the checker, so it stops where
// V would need inference of its own, such as a generic, and leaves the call
// to resolve_callee's usual narrowing. A const or global is followed through
// the recipe of its value. A call of a function-typed field resolves to the
// field, and one of a method V provides itself is marked `undeclared`.

// Infer holds what following a recipe needs to look up, built once per graph
// by resolve_edges.
struct Infer {
	by_name      map[string][]CallCand
	const_calls  map[string][]CallCand // constants and globals by name: the fallback for a call (see infer_call)
	fn_values    map[string][]CallCand // those known to hold a function itself (see infer_call)
	by_type_name map[string][]TypeCand
	site_of      map[string]DeclSite
	imports_of   map[string][]string
	scope_of     map[string]FileScope
	sig_of       map[string]string // fn/method id -> its signature
	name_of      map[string]string // fn/method id -> its name
	field_type   map[string]string // '<struct id>\x00<field>' -> its type
	alias_of     map[string]string // alias id -> the type it names (not a sum type)
	sum_variants map[string][]string // sum type id -> its variants, as written
	embeds_of    map[string][]Edge // struct or interface id -> its raw `embeds` edges
	field_id     map[string]string // '<struct id>\x00<field>' -> the field's symbol id
	fields_of    map[string][]string // struct id -> its field names, in order
	consts       map[string][]Symbol // name -> the consts and globals with a recipe
	enum_ids     map[string]bool     // ids of enums
	dynamic_ids  map[string]bool     // ids of sum types and interfaces
	generics_of  map[string][]string // free function id -> its type parameters
	tparams_of   map[string][]string // method id -> its own type parameters
	iface_ids    map[string]bool     // ids of interfaces
	iface_fns    map[string][]string // interface id -> the names of the methods it declares
	// type aliases by name, for a bare call that converts to one (alias_conversion)
	alias_by_name map[string][]TypeCand
	// what host_decls picks a C call's declarations from, so that the call's type is read from
	// the declarations its edge reaches (c_call_return): the C functions and C type aliases by
	// name, what each module imports and each import path's modules import, and each C
	// binding's signatures by '<id>\x00<file>'
	c_callees   map[string][]TypeCand
	mod_imports map[string][]string
	import_next map[string][]string
	c_sigs      map[string][]string
mut:
	memo map[string]InferredType
	// call_args are the argument recipes of each call site of a generic function, by the caller,
	// the caller's file, the callee name and the callee's offset (call_site_args, arg_result).
	// resolve_edges sets them once comptime steps are settled, as they read those recipes
	call_args map[string]string
}

// InferredType is a type as written in a declaration: `text` read in the
// scope of module `mod` and file `file`, where an unqualified name is that
// module's (or builtin's) and a qualified one names an import by its path.
struct InferredType {
mut:
	text string
	mod  string
	file string
	// field_id is the field's symbol id when the type is a field's (field_of)
	field_id string
}

// const_depth bounds following one const's recipe into another's.
const const_depth = 4

// arg_depth bounds following a generic call's argument into the call that made it (arg_result):
// generated code can chain thousands of them, each adding to the stack, and an argument with no
// type is followed once per parameter of T. Past it a result is what the callee declares.
const arg_depth = 8

// array_same_type are the array methods whose result has the receiver's type;
// builtin declares most of them as returning plain `array`, or not at all.
const array_same_type = ['clone', 'filter', 'reverse', 'sorted', 'sorted_with_compare', 'slice']

// string_array_methods are the methods V declares on a `[]string` and on no other array, so
// a call of one on an array whose element type isn't known is the `[]string` method. `str()`
// is not one: V generates it for every array, whatever its elements.
const string_array_methods = ['join']

// array_elem_methods are the array methods that return one element, which
// builtin declares as returning `voidptr`.
const array_elem_methods = ['first', 'last', 'pop', 'pop_left']

// array_builtins are array methods the compiler provides; builtin declares
// some of them, and a call of one it doesn't declare is `undeclared`.
const array_builtins = ['filter', 'map', 'any', 'all', 'count', 'sort', 'sorted', 'sort_with_compare',
	'sorted_with_compare', 'contains', 'index', 'last_index', 'wait', 'first', 'last', 'pop',
	'reverse', 'clone', 'to_fixed_size']

// flag_enum_methods are the methods V provides for a `@[flag]` enum, as
// cgen's is_flag_enum_method lists them.
const flag_enum_methods = ['has', 'all', 'set', 'clear', 'toggle', 'set_all', 'clear_all',
	'is_empty']

// embed_depth bounds following embedded types, which could name each other.
const embed_depth = 4

// infer_call resolves a call edge: a module-qualified callee by its prefix,
// and a method call by its receiver's type, given or inferred, falling back to
// resolve_callee's narrowing.
fn (mut inf Infer) infer_call(e Edge) ?CallResolution {
	// a call on any field of a type is a call on each of them, which no one resolution
	// names: expand_type_param_calls links it (see field_any_ids). One on a type
	// parameter waits for the parameter's instances; one that no field of a known type
	// answers is resolved as a call on an unknown receiver, as before the step existed
	if e.is_method && has_field_any(e.recv_recipe) {
		if inf.field_any_on_tparam(e, inf.caller_tparams(e.from)) {
			return none
		}
		if field_any_ids(e, Symbol{}, []string{}, map[string][]InferredType{}, mut inf).len > 0 {
			return none
		}
		return inf.infer_call(Edge{
			...e
			recv_recipe: ''
		})
	}
	if e.to.contains('.') {
		if r := resolve_qualified_callee(e, inf.by_name, inf.site_of, inf.scope_of) {
			return r
		}
		return resolve_qualified_callee(e, inf.const_calls, inf.site_of, inf.scope_of)
	}
	if e.is_method {
		if t := inf.receiver(e) {
			mut found := inf.method_on(t, e.to, e.file, 0) or { '' }
			// a method the narrowed type lacks is the declared type's, but for `str()`: V writes
			// that for the narrowed type, even when the sum type declares its own
			if found == '' && e.to != 'str' {
				if alt := inf.fallback_receiver(e) {
					found = inf.method_on(alt, e.to, e.file, 0) or { '' }
				}
			}
			if found == '' {
				// a method of a JS binding type, `p.promise.then()` on a `JS.Promise`, is the one
				// declared on that type, the binding's own or a V wrapper of it. Without one, the
				// call is into the JS host, as `JS.parseInt` is, before any name match, which
				// would link it to a `then` of some other type
				if host := js_host_type(t.text) {
					if id := inf.same_type_method(host, e.to, e.file) {
						cands := inf.by_name[e.to] or { []CallCand{} }
						return CallResolution{
							id:       id
							inferred: (only_id(cands) or { '' }) != id
						}
					}
					return CallResolution{
						id: '${host}.${e.to}'
					}
				}
				// before any name match: `b.cb()` on a function-typed field is
				// no call of some function that happens to be named `cb`
				if field := inf.no_method(t, e.to, e.file) {
					if field != '' {
						// it calls whatever the field holds; the field is
						// the declaration there is
						return CallResolution{
							id:       field
							inferred: true
						}
					}
					return CallResolution{
						undeclared: true
					}
				}
			}
			if found != '' {
				if e.recv_type != '' {
					// keep resolve_callee's provenance when it agrees
					if r := resolve_callee(e, inf.by_name, inf.site_of, inf.imports_of) {
						if r.id == found {
							return r
						}
					}
					return CallResolution{
						id:       found
						inferred: true
					}
				}
				cands := inf.by_name[e.to] or { []CallCand{} }
				return CallResolution{
					id:       found
					inferred: (only_id(cands) or { '' }) != found
				}
			}
		}
	}
	if !e.is_method {
		if id := inf.own_fn_value(e) {
			return CallResolution{
				id:       id
				inferred: true
			}
		}
	}
	if r := resolve_callee(e, inf.by_name, inf.site_of, inf.imports_of) {
		return r
	}
	// a constant or global holding a function is called as one (`const f = g`, then
	// `f()`), and a method call is never one. A function of the name that resolve_callee
	// could not pick (a platform copy, say) is the callee, not the constant, so only a
	// name with none is a constant's or global's
	if e.is_method || e.to in inf.by_name {
		return none
	}
	return resolve_const_callee(e, inf.const_calls, inf.site_of, inf.imports_of, inf.scope_of)
}

// lowered_slice is the id of the method V lowers the slice syntax of `e` to, `e` being the
// call record_lowered made: `array.slice` for an array, a fixed array or an alias of one, and
// `string.substr` for a string. none when the receiver's type is not known to be one of them:
// a slice of any other type calls no method that the type declares under that name, and a
// receiver of no known type calls none at all.
fn (mut inf Infer) lowered_slice(e Edge) ?string {
	t := inf.receiver(e)?
	u := inf.unalias(t, e.file)
	text := bare_type(u.text)
	name := if text == 'string' {
		'substr'
	} else if text.starts_with('[') {
		'slice'
	} else {
		return none
	}
	return inf.method_on(u, name, e.file, 0)
}

// function_in_scope reports whether a plain call may be a function the caller can see: one of
// builtin or of its own module, as far as it sees it, one of a `module main` or `module builtin` file
// of its directory, unless the caller is a test built alone, or in a method, a method of its receiver. The `module main` files may be
// one program though the directory has a second `fn main`, in a test or for another platform, and
// counting one the caller doesn't see only leaves the call as the lookup makes it. A type or a
// value holding a function takes a call only from what the caller can't see (a function of the
// name in an unrelated module), which is all that keeps `token(0)` from such a function. Where the
// caller may see both, V's order depends on more than a declaration says (a generic function, the
// file's @[translated], the build), and the call stays what resolve_callee makes it.
fn (inf &Infer) function_in_scope(e Edge) bool {
	caller := caller_site(e, inf.site_of) or { return false }
	for c in inf.by_name[e.to] or { []CallCand{} } {
		if c.is_method || test_private(c.file, caller.file) {
			continue
		}
		if import_reaches(c.mod, 'builtin') {
			return true
		}
		decl := inf.scope_of[c.file] or { FileScope{} }
		if c.mod == caller.mod && (caller.sees_in_module(c.file, decl.is_main)
			|| ((decl.is_main || decl.declared == 'builtin') && !caller.built_alone())) {
			return true
		}
	}
	return implicit_receiver_call(e, inf.by_name) != none
}

// type_conversion is the type a bare call that nothing else answers converts to: one of the
// caller's own module (own_type_conversion), when it can see no function of the name, or an alias
// it can see (alias_conversion).
fn (inf &Infer) type_conversion(e Edge) ?string {
	if !inf.function_in_scope(e) {
		if id := own_type_conversion(e, inf.by_type_name, inf.site_of, inf.scope_of) {
			return id
		}
	}
	return alias_conversion(e, inf.alias_by_name, inf.site_of, inf.imports_of)
}

// own_fn_value is the constant or global of the caller's own module, holding a function, that a
// plain call reaches when it can see no function of the name (function_in_scope). A value is known
// to hold one by a literal or a written `fn` type, and the module is what the caller sees of it
// (sees_fn_value).
fn (inf &Infer) own_fn_value(e Edge) ?string {
	cands := inf.fn_values[e.to] or { return none }
	if inf.function_in_scope(e) {
		return none
	}
	caller := caller_site(e, inf.site_of)?
	return only_id(cands.filter(inf.sees_fn_value(it.file, it.mod, caller)))
}

// sees_fn_value reports whether a caller's plain call can reach a value holding a function that
// is declared in `file` of module `mod` (see own_fn_value).
fn (inf &Infer) sees_fn_value(file string, mod string, caller DeclSite) bool {
	return file == caller.file || (mod == caller.mod && !is_platform_file(file)
		&& !test_private(file, caller.file)
		&& caller.sees_in_module(file, (inf.scope_of[file] or { FileScope{} }).is_main))
}

// held_fn_result is the result of calling the value `held` (own_fn_value), read from the
// declaration the caller sees: a const's id is shared by every file of a directory, each with its
// own value, and V refuses two that one build compiles together.
fn (inf &Infer) held_fn_result(call Edge, held string) ?InferredType {
	caller := caller_site(call, inf.site_of)?
	decls := (inf.consts[call.to] or { []Symbol{} }).filter(it.id == held
		&& it.recipe.starts_with('t:') && inf.sees_fn_value(it.file, it.parent, caller))
	if decls.len == 0 {
		return none
	}
	c := decls[0]
	return InferredType{
		text: fn_return(c.recipe[2..])?
		mod:  c.parent
		file: c.file
	}
}

// conversion is the type of the caller's own module (own_type_conversion) that a plain call
// converts to before any other reading of it, where it can see no function of the name
// (function_in_scope) and no constant holding one.
fn (inf &Infer) conversion(e Edge) ?string {
	id := own_type_conversion(e, inf.by_type_name, inf.site_of, inf.scope_of)?
	if inf.function_in_scope(e) || inf.own_fn_value(e) != none {
		return none
	}
	return id
}

// qualified_conversion is the type a call through a module converts to: `zbrgen._zbr_ty_Value(v)`
// of a type named without a capital (lowercase_type), which V's parser reads as a call where no
// `@[generated]` declaration of the file names it. A capitalized one is a cast already. none where
// a function of the name resolves.
fn (inf &Infer) qualified_conversion(e Edge) ?TypeCand {
	if e.is_method || !e.to.contains('.') {
		return none
	}
	if _ := resolve_qualified_callee(e, inf.by_name, inf.site_of, inf.scope_of) {
		return none
	}
	return inf.lowercase_type(e.to, e.file)
}

// resolve_const_callee resolves a call of a name no function has to the one constant or
// global of that name the caller can see (see infer_call). Unlike resolve_callee, which takes a name
// that is unique in the whole graph, it needs visibility, so a constant of an unrelated,
// unimported module is never the callee. A constant in the caller's own file is visible
// even in a standalone `main` program, where visible_from grants no module visibility.
fn resolve_const_callee(e Edge, const_calls map[string][]CallCand, site_of map[string]DeclSite, imports_of map[string][]string, scope_of map[string]FileScope) ?CallResolution {
	cands := const_calls[e.to] or { return none }
	caller := caller_site(e, site_of) or { return none }
	imports := imports_of[caller.file] or { []string{} }
	mut visible := []CallCand{}
	for c in cands {
		// a test sees a `module main` file of its directory too, as resolve_callee
		// takes it (sees_in_module), told by the const's own file
		if (c.file == caller.file || visible_from(c.mod, caller, imports)
			|| (c.mod == caller.mod && caller.sees_in_module(c.file, (scope_of[c.file] or { FileScope{} }).is_main)))
			&& !test_private(c.file, caller.file) {
			visible << c
		}
	}
	id := only_id(visible) or { return none }
	return CallResolution{
		id:       id
		inferred: true
	}
}

// named_fn_type is the type of a bare name that is no variable, const or enum
// member but the function a call of that name from e's file would reach: a
// function, written `fn ()`, with its parameters and result left out (see
// fn_value_type for one whose result is known). none when no one function is
// reached.
fn (inf &Infer) named_fn_type(name string, e Edge) ?InferredType {
	if name.contains('.') {
		return none
	}
	call := Edge{
		from: e.from
		to:   name
		kind: .calls
		file: e.file
	}
	r := resolve_callee(call, inf.by_name, inf.site_of, inf.imports_of)?
	if r.id == '' {
		return none
	}
	scope := inf.scope_of[e.file] or { FileScope{} }
	return InferredType{
		text: 'fn ()'
		mod:  scope.mod
		file: e.file
	}
}

// receiver is the type of a method call's receiver: as the parser wrote it
// (recv_type, an id-like `<module>.<Type>` or an import-qualified type), or
// as its recipe works out.
fn (mut inf Infer) receiver(e Edge) ?InferredType {
	if e.recv_type != '' {
		scope := inf.scope_of[e.file] or { FileScope{} }
		qual := e.recv_type.all_before_last('.')
		if qual == scope.mod {
			return InferredType{
				text: e.recv_type.all_after_last('.')
				mod:  scope.mod
				file: e.file
			}
		}
		return InferredType{
			text: e.recv_type
			mod:  scope.mod
			file: e.file
		}
	}
	if e.recv_recipe != '' {
		return inf.follow(e)
	}
	return none
}

// is_builtin_free reports whether a `free()` on `t` can only be V's builtin: an array or
// map, or a named type this graph declares itself, not through an alias, a generic
// parameter or a C type, whose methods method_on might have missed.
fn (inf &Infer) is_builtin_free(t InferredType, file string) bool {
	text := bare_type(t.text)
	if text.starts_with('[') || text.starts_with('map[') {
		return true
	}
	if !is_named_type(text) {
		return false
	}
	named := strip_generic_args(text)
	short := named.all_after_last('.')
	qual := if named.contains('.') { named.all_before_last('.') } else { '' }
	if is_generic_param(short) {
		return false
	}
	decl := inf.find_type(short, qual, t, file) or { return false }
	return decl.id !in inf.alias_of
}

// no_method explains a call of `name` on `t` that matched no method: the id
// of the function-typed field it calls, or '' for a method V provides without
// declaring it (`thread.wait()`, a compiler-provided array method). none
// leaves the call to name matching. Call it only once method_on found none.
fn (inf &Infer) no_method(t InferredType, name string, file string) ?string {
	text := bare_type(t.text)
	if name == 'wait' && (text.starts_with('thread') || text.starts_with('[]thread')) {
		return ''
	}
	// `str()` on a primitive the builtin doesn't declare one for (`u128`), or on a
	// thread, which V writes as `thread(int)`
	if name == 'str' && (text in primitive_types || is_thread_type(text) || text.starts_with('chan ')) {
		return ''
	}
	if text.starts_with('[') && (name in array_builtins || name == 'str') {
		return ''
	}
	if text.starts_with('map[') && name == 'str' {
		return ''
	}
	// V writes `str()` for an anonymous struct or union. anon_type makes up its name, and a
	// literal whose members V types later, `union {}` or `union { text: text }`, has the word
	// `union` from the parser, which no type can be named
	if name == 'str' && (text.starts_with('_VAnonStruct') || text.starts_with('_VAnonUnion')
		|| text == 'union') {
		return ''
	}
	if is_named_type(text) {
		named := strip_generic_args(text)
		short := named.all_after_last('.')
		qual := if named.contains('.') { named.all_before_last('.') } else { '' }
		if decl := inf.named_decl(short, qual, t, file) {
			// V writes `str()` for any type that doesn't, the methods of a
			// `@[flag]` enum, and `type_name()` of a sum type or interface
			if name == 'str' || (decl.id in inf.enum_ids && name in flag_enum_methods)
				|| (decl.id in inf.dynamic_ids && name in ['type_name', 'type_idx']) {
				if _ := inf.field_of(t, name, file, 0) {
				} else {
					return ''
				}
			}
		}
	}
	// `free()` that no method of the type declares is V's builtin free, which frees any
	// value it is given (fn.v's free handling), unless the type has a field of that name
	if name == 'free' && inf.is_builtin_free(t, file)
		&& (inf.field_of(t, name, file, 0) or { InferredType{} }).field_id == '' {
		return ''
	}
	ft := inf.field_of(t, name, file, 0)?
	if ft.field_id == '' {
		return none
	}
	// a field holding functions in an array or map is called through an index,
	// `h.list[i](x)`, which the call names by the field
	if holds_fns(ft.text) {
		return ft.field_id
	}
	ftext := bare_type(ft.text)
	// a field whose type is a named function type, `cb Callback`
	if is_named_type(ftext) && ftext !in primitive_types && ftext != 'char' {
		named := strip_generic_args(ftext)
		qual := if named.contains('.') { named.all_before_last('.') } else { '' }
		decl := inf.find_type(named.all_after_last('.'), qual, ft, file)?
		if target := inf.alias_of[decl.id] {
			if target.starts_with('fn ') || target.starts_with('fn(') {
				return ft.field_id
			}
		}
	}
	// a field named `str` that holds no function, `str string`, is no call: V still writes the
	// method, and `x.str()` calls that
	return if name == 'str' { '' } else { none }
}

// holds_fns reports whether a value of type `t` is a function or holds functions in
// an array, fixed array or map (`?[]fn (int)`), as no_method reads a field's type.
fn holds_fns(t string) bool {
	e := container_elem(bare_type(t))
	return e.starts_with('fn ') || e.starts_with('fn(')
}

// container_elem is the element type of an array, fixed array or map type, through
// any nesting (`fn (int)` for `map[string][]fn (int)`), or `t` itself when it is none.
fn container_elem(t string) string {
	mut s := t
	for {
		if s.starts_with('[]') {
			s = s[2..]
		} else if s.starts_with('[') || s.starts_with('map[') {
			// `[3]T` or `map[K]V`: past the bracket that closes the size or key
			mut depth := 0
			mut end := -1
			for i, c in s {
				if c == `[` {
					depth++
				} else if c == `]` {
					depth--
					if depth == 0 {
						end = i
						break
					}
				}
			}
			if end < 0 {
				return s
			}
			s = s[end + 1..]
		} else {
			return s
		}
	}
	return s
}

// embedded is the declarations of the types `decl` embeds.
fn (inf &Infer) embedded(decl TypeCand) []TypeCand {
	mut out := []TypeCand{}
	for e in inf.embeds_of[decl.id] or { return out } {
		res := resolve_type_ref(e, inf.by_type_name, inf.site_of, inf.imports_of) or { continue }
		for c in inf.by_type_name[e.to.all_after_last('.')] or { continue } {
			if c.id == res.id {
				out << c
				break
			}
		}
	}
	return out
}

// as_type is the type a declaration declares, in its own scope.
fn (c TypeCand) as_type() InferredType {
	return InferredType{
		text: c.id.all_before('@').all_after_last('.')
		mod:  c.mod
		file: c.file
	}
}

// follow evaluates the edge's recipe, or none where a step can't be taken.
fn (mut inf Infer) follow(e Edge) ?InferredType {
	// the narrowed type comes first; the declared one is for fallback_receiver
	primary := e.recv_recipe.all_before(recipe_alt)
	key := '${e.file}\x00${e.from}\x00${primary}'
	if t := inf.memo[key] {
		return if t.text == '' { none } else { t }
	}
	t := inf.follow_steps(Edge{ ...e, recv_recipe: primary }, 0) or { InferredType{} }
	inf.memo[key] = t
	return if t.text == '' { none } else { t }
}

// fallback_receiver is the declared type of a receiver the walk narrowed by a
// type check, for a method its narrowed type doesn't have, or none.
fn (mut inf Infer) fallback_receiver(e Edge) ?InferredType {
	idx := e.recv_recipe.index(recipe_alt) or { return none }
	return inf.follow(Edge{ ...e, recv_recipe: e.recv_recipe[idx + 1..] })
}

// unalias is `t` with the alias it names replaced by the type the alias names,
// read in the alias's own scope, following a chain of aliases: `Sources` of
// `type Sources = [2]Source` is `[2]Source`. A sum type is no alias here.
fn (inf &Infer) unalias(t InferredType, file string) InferredType {
	mut cur := t
	for _ in 0 .. embed_depth {
		text := bare_type(cur.text)
		if !is_named_type(text) {
			break
		}
		named := strip_generic_args(text)
		short := named.all_after_last('.')
		qual := if named.contains('.') { named.all_before_last('.') } else { '' }
		decl := inf.find_type(short, qual, cur, file) or { break }
		target := inf.alias_of[decl.id] or { break }
		if bare_type(target) == text {
			break
		}
		cur = InferredType{
			text: target
			mod:  decl.mod
			file: decl.file
		}
	}
	return cur
}

fn (inf &Infer) follow_steps(e Edge, depth int) ?InferredType {
	steps := e.recv_recipe.split(recipe_sep)
	mut t := InferredType{}
	start := steps[0]
	if start.starts_with('t:') {
		scope := inf.scope_of[e.file] or { FileScope{} }
		t = InferredType{
			text: start[2..]
			mod:  scope.mod
			file: e.file
		}
	} else if start.starts_with('ct:') {
		t = inf.comptime_type(start[3..], e.file)?
	} else if start.starts_with('agf:') {
		t = inf.aggregate_field(start[4..], e.file)?
	} else if start.starts_with('g:') {
		// `_zbr_ty_Point.new(4)` of a type named without a capital, which the walk took for a
		// method of a value: the static's result, as `c:` of a capitalized one reads it
		if steps.len > 1 && steps[1].starts_with('m:') && inf.lowercase_type(start[2..], e.file) != none {
			mut call := 'c:${start[2..]}__static__${steps[1][2..]}'
			for step in steps[2..] {
				call += recipe_sep + step
			}
			return inf.follow_steps(Edge{
				...e
				recv_recipe: call
			}, depth)
		}
		if c := inf.find_const(start[2..], e.file) {
			if depth >= const_depth {
				return none
			}
			// the const's own recipe, in the scope of the file declaring it
			t = inf.follow_steps(Edge{
				from:        c.id
				file:        c.file
				recv_recipe: c.recipe
			}, depth + 1)?
		} else if et := inf.enum_type(start[2..], e.file) {
			// `Colour.red` names a member of the enum Colour, a value of its type
			t = et
		} else {
			// a function named as a value, `fa := [a, b, c]`, is a function: with its
			// result when it has one (fn_value_type), else as `fn ()`, which is all
			// that what V provides on an array of them (`fa.index(b)`) needs
			t = inf.fn_value_type(e, start) or { inf.named_fn_type(start[2..], e)? }
		}
	} else if start.starts_with('c:') {
		t = inf.call_result(e, start[2..], steps, depth) or {
			// a spawned call whose result isn't known is a thread of an unknown result
			if 'th' !in steps {
				return none
			}
			InferredType{}
		}
	} else if start.starts_with('lc:') {
		t = inf.lambda_param(e, start[3..], steps, depth)?
	} else {
		return none
	}
	rest := steps[1..]
	for si, step in rest {
		if step.starts_with('p:') || step.starts_with('mapto:') || step.starts_with('mapit:')
			|| step.starts_with('mapf:') || step.starts_with('at:') || step.starts_with('lp:') {
			continue
		}
		if step.starts_with('lm:') {
			t = inf.method_lambda_param(t, step[3..], e.file)?
			continue
		}
		if step == 'th' {
			t = spawned_thread(t)
			continue
		}
		// indexing a pointer, `p[i]` in unsafe code, reads what it points to
		pointer := t.text.starts_with('&')
		t.text = bare_type(t.text)
		if t.text == '' {
			return none
		}
		if step.starts_with('m:') {
			name := step[2..]
			if name == 'wait' && t.text.starts_with('thread ') {
				// a thread's wait() is the result of the function it runs
				t = InferredType{
					text: t.text[7..]
					mod:  t.mod
					file: t.file
				}
				continue
			}
			// a method the alias itself, or the type it names, has comes first; an alias
			// of an array or map (`type Sources = [2]Source`) otherwise has its methods
			if (inf.method_on(t, name, e.file, 0) or { '' }) == '' {
				t = inf.unalias(t, e.file)
			}
			// `xs.map(it.trim_left(' '))`: the array of what that method returns for each element
			if name == 'map' && t.text.starts_with('[') && si + 1 < rest.len
				&& rest[si + 1].starts_with('mapit:') {
				elem := elem_type(t.text)?
				found := inf.method_on(InferredType{ text: elem, mod: t.mod, file: t.file }, rest[si + 1][6..], e.file, 0)?
				ret := inf.returns(found)?
				t = InferredType{
					text: '[]' + ret.text
					mod:  ret.mod
					file: ret.file
				}
				continue
			}
			// `xs.map(it.name)`: the array of that field of each element. A field that can't be
			// read (an element typed T) leaves an array of an element not known, as below
			if name == 'map' && t.text.starts_with('[') && si + 1 < rest.len
				&& rest[si + 1].starts_with('mapf:') {
				if field := inf.fields_of_elem(t, rest[si + 1][5..], e.file) {
					t = InferredType{
						text: '[]' + field.text
						mod:  field.mod
						file: field.file
					}
					continue
				}
			}
			if name == 'map' && t.text.starts_with('[') && si + 1 < rest.len
				&& rest[si + 1].starts_with('mapto:') {
				t.text = '[]' + rest[si + 1][6..]
				continue
			}
			if t.text.starts_with('[') && name in array_same_type {
				continue
			}
			if t.text.starts_with('[') && name in array_elem_methods {
				t.text = elem_type(t.text)?
				continue
			}
			if t.text.starts_with('map[') && name == 'clone' {
				continue
			}
			if t.text.starts_with('map[') && name in ['keys', 'values'] {
				k, v := map_parts(t.text)?
				t.text = '[]' + if name == 'keys' { k } else { v }
				continue
			}
			// builtin's map, from a literal whose entries state no type: an array of an element
			// not known, not the untyped `array` builtin declares, whose first() is a voidptr
			if t.text == 'map' && name in ['keys', 'values'] {
				t.text = '[]'
				continue
			}
			if found := inf.method_on(t, name, e.file, 0) {
				mut ret := inf.returns(found)?
				// builtin's untyped `array` result, which hides the element type: `xs.map(...)`
				// with no stated result has one the graph doesn't know (`[]`), and `xs.repeat(n)`
				// has xs's own
				if t.text.starts_with('[') && ret.text == 'array' {
					if name == 'map' {
						ret.text = '[]'
					} else if name == 'repeat' {
						ret.text = t.text
					}
				}
				// the same untyped result for one of those methods on an alias of an array or map,
				// `clone()` on `type Schema = map[string]Any`: the value is the alias's own
				if (ret.text == 'array' && name in array_same_type) || (ret.text == 'map' && name == 'clone') {
					u := inf.unalias(t, e.file)
					if u.text.starts_with(if ret.text == 'map' { 'map[' } else { '[' }) {
						ret = InferredType{
							text: t.text
							mod:  t.mod
							file: t.file
						}
					}
				}
				// `Queue[int].pop()` returns the `T` of `Queue[T]`, here `int`
				owner := found.all_before_last('.').all_after_last('.').all_before('[')
				ret.text = owner_args(ret.text, t, owner, inf.generics_of[found] or { []string{} })
				// `x.reflect[User]()` returns the `T` of `reflect[T]`, here `User`: the
				// `p:` steps right after this one are the type arguments, in order
				mut targs := []string{}
				for j := si + 1; j < rest.len; j++ {
					if !rest[j].starts_with('p:') {
						break
					}
					targs << rest[j][2..]
				}
				caller_mod := (inf.scope_of[e.file] or { FileScope{} }).mod
				for i, param in inf.tparams_of[found] or { []string{} } {
					if i < targs.len && targs[i] != '' {
						ret.text = subst_word(ret.text, param, qualify_type_names(targs[i],
							caller_mod))
					}
				}
				t = ret
			} else if ft := inf.called_field(t, name, e.file) {
				// `p.factory()` calls a function-typed field, and has the function's result
				t = ft
			} else {
				// V writes `str()` for a type that declares none, and it returns a string
				if name != 'str' || (inf.no_method(t, name, e.file) or { 'none' }) != '' {
					return none
				}
				t = InferredType{
					text: 'string'
					mod:  'builtin'
				}
			}
		} else if step.starts_with('f:') {
			// a selector on an enum names one of its members, a value of that type
			if inf.is_enum(t, e.file) {
				continue
			}
			t = inf.field_of(t, step[2..], e.file, 0)?
		} else if step == '[]' {
			// an alias of an array, `type Sources = [2]Source`, has its element type
			t = inf.unalias(t, e.file)
			t.text = elem_type(t.text) or {
				if !pointer || !is_named_type(t.text) {
					return none
				}
				t.text
			}
		} else if step == 'sl' {
			// a slice of a fixed array, `digest[..]`, is a dynamic array of its elements; any
			// other slice has the type of what it slices
			u := inf.unalias(t, e.file)
			if u.text.starts_with('[') && !u.text.starts_with('[]') {
				t = u
				t.text = '[]' + elem_type(u.text)?
			}
		} else if step == 'R' {
			// the return type of a function type, `fn (int) Doc`
			t.text = fn_return(t.text)?
		} else if step == 'us' {
			// `x >>> n` is unsigned, as wide as x
			t.text = unsigned_of(t.text)?
		} else if step == 'k' {
			t = inf.unalias(t, e.file)
			if t.text.starts_with('map[') {
				k, _ := map_parts(t.text)?
				t.text = k
			} else if t.text == 'map' {
				// builtin's map, for a literal whose entries state no type: its key has no type here
				return none
			} else {
				t.text = 'int'
			}
		} else if step == 'a' {
			t.text = '[]' + t.text
		} else if step.starts_with('mapof:') {
			// a map from the key type the step names to this value type
			t.text = 'map[' + step[6..] + ']' + t.text
		} else if step.starts_with('#') {
			t.text = tuple_part(t.text, step[1..].int())?
		} else {
			return none
		}
	}
	t.text = bare_type(t.text)
	if t.text == '' {
		return none
	}
	return t
}

// aggregate_field is the type of a field read off a variable matched by a branch of several types,
// `spec` being the field and those types, joined by `|`: that of each type's field, when they all
// have the one type (same_receiver_type). V lets them differ, and then no one type is known.
fn (inf &Infer) aggregate_field(spec string, file string) ?InferredType {
	parts := spec.split('|')
	if parts.len < 3 {
		return none
	}
	scope := inf.scope_of[file] or { FileScope{} }
	mut found := InferredType{}
	for i, typ in parts[1..] {
		ft := inf.field_of(InferredType{ text: typ, mod: scope.mod, file: file }, parts[0], file, 0)?
		if i == 0 {
			found = ft
		} else if !inf.same_receiver_type(ft, found) {
			return none
		}
	}
	return found
}

// same_receiver_type reports whether two fields, each read where it is declared, have one type as a
// receiver, so past `&` and `?`, which a call looks through: as same_type decides it, or, where
// that can't tell across modules, the same text naming only builtin types, `map[string]int`.
fn (inf &Infer) same_receiver_type(a InferredType, b InferredType) bool {
	bare := bare_type(a.text)
	other := bare_type(b.text)
	same := inf.same_type(InferredType{ ...a, text: bare }, other, b.file) or {
		return bare == other
			&& bare.split_any('[]&?,() ').all(it == '' || it == 'map' || it in primitive_types)
	}
	return same
}

// fields_of_elem is the type of the fields `path` (`name.first`) read off one element of the
// array `t`, or none when one can't be read.
fn (inf &Infer) fields_of_elem(t InferredType, path string, file string) ?InferredType {
	mut cur := InferredType{
		text: elem_type(t.text)?
		mod:  t.mod
		file: t.file
	}
	for name in path.split('.') {
		cur = inf.field_of(cur, name, file, 0)?
	}
	return cur
}

// alias_static is the static method a call through an alias reaches: the first type along the
// aliases that declares it, each read in the scope of the alias before it. `MyAlias.new()` after
// `type MyAlias = MyStruct` is `MyStruct.new`, as compiled programs print, and through `type Aaa =
// Bbb` and `type Bbb = Ccc` it is `Bbb.new` when Bbb has one. none for a call the type it names
// answers itself, which the lookup links, and for any other call. The compilers differ on a chain:
// V3 looks one alias deep and refuses a static it doesn't find there, and `-old-compiler` skips to
// the last type. The first that declares it is V3's answer wherever V3 builds the call.
fn (inf &Infer) alias_static(e Edge) ?string {
	if !e.to.contains('__static__') {
		return none
	}
	file := if e.file != '' { e.file } else { (inf.site_of[e.from] or { return none }).file }
	start := InferredType{
		text: e.to.all_before('__static__')
		mod:  (inf.scope_of[file] or { FileScope{} }).mod
		file: file
	}
	id, depth := inf.static_along(start, e.to.all_after('__static__'), file)?
	return if depth == 0 { none } else { id }
}

// static_along is the static method `method` of the type `start` names, read from `file`, and
// how many aliases were followed to reach it: the type's own (0), or the first type along its
// aliases that declares one, each read in the scope of the alias before it. none when the type
// isn't found, or no type along the aliases declares the method.
fn (inf &Infer) static_along(start InferredType, method string, file string) ?(string, int) {
	mut cur := start
	for i in 0 .. embed_depth {
		text := bare_type(cur.text)
		short := text.all_after_last('.')
		qual := if text.contains('.') { text.all_before_last('.') } else { '' }
		decl := inf.find_type(short, qual, cur, file)?
		own := (inf.by_name['${short}__static__${method}'] or { []CallCand{} }).filter(it.mod == decl.mod
			&& !test_private(it.file, file))
		if own.len > 0 {
			return only_id(own)?, i
		}
		target := inf.alias_of[decl.id] or { return none }
		cur = InferredType{
			text: target
			mod:  decl.mod
			file: decl.file
		}
	}
	return none
}

// type_static is the static method `method` a call on the type `t` reaches, its own or
// through its aliases (see static_along). none when no type along them declares it.
fn (inf &Infer) type_static(t InferredType, method string, file string) ?string {
	id, _ := inf.static_along(t, method, file)?
	return id
}

// call_result is the return type of the call `to` made from e's file, its
// generic arguments (the `p:` steps of `steps`) put in place of its parameters.
fn (inf &Infer) call_result(e Edge, to string, steps []string, depth int) ?InferredType {
	// V generates `T.from(x)` and `T.from_string(s)` for every enum T, and they return
	// T (a result, which the recipe's `or` already drops), so the value is the enum; so
	// does a `@[flag]` enum's `T.zero()`
	if to.ends_with('__static__from') || to.ends_with('__static__from_string')
		|| to.ends_with('__static__zero') {
		typ := to.all_before('__static__')
		scope := inf.scope_of[e.file] or { FileScope{} }
		enum_t := InferredType{
			text: typ
			mod:  scope.mod
			file: e.file
		}
		if inf.is_enum(enum_t, e.file) {
			return enum_t
		}
	}
	call := Edge{
		from: e.from
		to:   to
		kind: .calls
		file: e.file
	}
	if id := inf.alias_static(call) {
		return inf.returns(id)
	}
	// what resolve_edges takes the call to be where the caller sees no function of the name:
	// `x := token(0)` is a token, and `y := f(1)` has the result of the function `f` holds
	if !to.contains('.') {
		if conv := inf.conversion(call) {
			for c in inf.by_type_name[to] or { []TypeCand{} } {
				if c.id == conv {
					return c.as_type()
				}
			}
			return none
		}
		if held := inf.own_fn_value(call) {
			return inf.held_fn_result(call, held)
		}
	}
	mut t := InferredType{}
	mut id := ''
	if call.to.contains('.') {
		if conv := inf.qualified_conversion(call) {
			return conv.as_type()
		}
		if res := resolve_qualified_callee(call, inf.by_name, inf.site_of, inf.scope_of) {
			id = res.id
			// one id that ordinary modules' declarations of a C name share: the call has what its
			// nearest ones return, as its edge reaches them, not the first declaration's type
			t = if id.starts_with('C.') && call.to == id {
				inf.c_call_return(call)?
			} else {
				inf.returns(id)?
			}
		} else if call.to.starts_with('C.') && call.to.count('.') == 1 {
			// a C binding whose declarations a `module main` file or two test files split into
			// several ids (disambiguate_ids) names no one function, but V's call has the type they
			// all return when that type is one name every declaration reads alike (agreed_return)
			mut ids := []string{}
			for c in inf.by_name[call.to] or { []CallCand{} } {
				if c.id !in ids {
					ids << c.id
				}
			}
			t = inf.agreed_return(ids)?
			id = ids[0]
		} else {
			return none
		}
	} else if res := resolve_callee(call, inf.by_name, inf.site_of, inf.imports_of) {
		id = res.id
		t = inf.returns(id)?
	} else if variants := platform_variants(call, inf.by_name, inf.site_of) {
		// one function declared once per platform: its variants must all return
		// the same type, which is then the call's type
		ids := variants.map(it.id)
		t = inf.same_return(ids)?
		id = ids[0]
	} else {
		// a function V's bare builtin directories declare once per OS, when resolve_edges
		// links the call to its copies (bare_builtin_call), and not to the receiver's own
		// method or an alias the call converts to. The copies must return the same type,
		// read in core builtin, the module their files declare: a type each directory
		// declares for itself (`VlibcErrno`) names no one declaration there, so it stays
		// untyped rather than becoming one OS's copy.
		ids := bare_builtin_call(call, inf.by_name, inf.site_of)
		if ids.len == 0 || implicit_receiver_call(call, inf.by_name) != none
			|| alias_conversion(call, inf.alias_by_name, inf.site_of, inf.imports_of) != none {
			return none
		}
		shared := inf.same_return(ids)?
		t = InferredType{
			text: shared.text
			mod:  shared.mod.all_before_last('.')
		}
		id = ids[0]
	}
	if bound := inf.arg_result(e, to, id, steps, t.text.trim_left('!?'), depth) {
		return bound
	}
	// the type arguments of a generic call (`p:` steps) stand for the
	// callee's type parameters, in order, in its return type
	mut targs := []string{}
	for step in steps[1..] {
		if !step.starts_with('p:') {
			break
		}
		targs << step[2..]
	}
	// a type argument is written in the caller's module, the result read in the callee's:
	// `json.decode[[]Envelope](s)` returns mcp's `[]Envelope`, not json2's
	caller_mod := (inf.scope_of[e.file] or { FileScope{} }).mod
	params := inf.generics_of[id] or { []string{} }
	for i, param in params {
		if i < targs.len && targs[i] != '' {
			t.text = subst_word(t.text, param, qualify_type_names(targs[i], caller_mod))
		}
	}
	return t
}

// arg_result is the type a generic call's result has when the result is a type parameter that
// its arguments give: `rand.element(xs)` with `xs []Command` is a `Command`. The arguments are the
// call's own (call_args, the site its `at:` step names), read in the scope of the call. Only a
// result a declaration binds has that step (bound_recipe), right after the `c:` start, so these
// aren't typed here: `id(x).run()`, `id(id(x))`, `if c { id(x) } else { id(x) }`, a call with
// explicit type arguments, and a method's own type parameter. Neither is a result around a type
// parameter, such as `[]T`, or a parameter of any other form, such as `fn () T`.
fn (inf &Infer) arg_result(e Edge, to string, id string, steps []string, ret string, depth int) ?InferredType {
	if depth >= arg_depth || steps.len < 2 || !steps[1].starts_with('at:')
		|| ret !in (inf.generics_of[id] or { []string{} }) {
		return none
	}
	args := inf.call_args[e.from + '\x00' + e.file + '\x00' + to + '\x00' + steps[1][3..]] or {
		return none
	}
	ptypes := param_types(inf.sig_of[id] or { return none })
	if ptypes.len == 0 {
		return none
	}
	caller_params := inf.caller_tparams(e.from)
	mut number := InferredType{}
	for j, raw in args.split('\x0b') {
		// the arguments past the last parameter are all for its `...T`, each one a T, unless it
		// spreads an array of them, `...xs` (spread_step)
		param := if j < ptypes.len { ptypes[j] } else { ptypes.last() }
		spread := raw.ends_with(recipe_sep + spread_step)
		recipe := if spread { raw[..raw.len - recipe_sep.len - spread_step.len] } else { raw }
		one := !spread && (param == ret || param == '...' + ret)
		if recipe == '' || (!one && param != '[]' + ret && !(spread && param == '...' + ret)) {
			continue
		}
		// a variadic parameter's own values, `...args` passed on, are an array of them (bare_type)
		arg := inf.follow_steps(Edge{ from: e.from, file: e.file, recv_recipe: recipe }, depth + 1) or {
			continue
		}
		// a call's result that stayed a type parameter is the callee's, even one the caller has a
		// parameter of the same name as
		if recipe.starts_with('c:') && arg.text.all_after_last(']') in caller_params {
			continue
		}
		if one {
			// an untyped number gives T only if nothing else does, a float before an int (V:
			// `mix(0, b)` with `b u8` is a u8, `mix(1, 2.5)` an f64)
			if recipe in ['t:int', 't:f64'] {
				if number.text == '' || recipe == 't:f64' {
					number = arg
				}
				continue
			}
			return arg
		}
		if arg.text.starts_with('[]') {
			return InferredType{
				text: arg.text[2..]
				mod:  arg.mod
				file: arg.file
			}
		}
	}
	if number.text == '' {
		return none
	}
	return number
}

// lambda_param is the type of a parameter of a lambda passed to the function `to`, the recipe
// `lc:to`, `at:` the call site, any `p:` type arguments written, then `lp:j:k` (and the path the
// lambda takes from the parameter, which follow_steps walks on): parameter k of the
// function type of the function's parameter j, as V's checker types a lambda from the type the
// call expects. A type parameter of the function is the type argument written for it, or else
// the one the call's other arguments give it (arg_result); a type written with one inside it
// (`[]T`) is not followed. none when the callee isn't known or parameter j is no function type.
fn (inf &Infer) lambda_param(e Edge, to string, steps []string, depth int) ?InferredType {
	// the steps after `lp:` are the path the lambda takes from its parameter, `x.name`
	at := steps.index(steps.filter(it.starts_with('lp:'))[0] or { return none })
	if at < 2 || !steps[1].starts_with('at:') {
		return none
	}
	jk := steps[at][3..].split(':')
	if jk.len != 2 {
		return none
	}
	j := jk[0].int()
	k := jk[1].int()
	call := Edge{
		from: e.from
		to:   to
		kind: .calls
		file: e.file
	}
	id := if to.contains('.') {
		(resolve_qualified_callee(call, inf.by_name, inf.site_of, inf.scope_of)?).id
	} else {
		(resolve_callee(call, inf.by_name, inf.site_of, inf.imports_of)?).id
	}
	pt := lambda_param_text(inf.sig_of[id] or { return none }, j, k)?
	tps := inf.generics_of[id] or { []string{} }
	if pt in tps {
		targs := steps[2..at].filter(it.starts_with('p:')).map(it[2..])
		i := tps.index(pt)
		if i < targs.len && targs[i] != '' {
			caller_mod := (inf.scope_of[e.file] or { FileScope{} }).mod
			return InferredType{
				text: qualify_type_names(targs[i], caller_mod)
				mod:  caller_mod
				file: e.file
			}
		}
		return inf.arg_result(e, to, id, steps, pt, depth)
	}
	if tps.any(subst_word(pt, it, '') != pt) {
		return none
	}
	site := inf.decl_site(id, inf.name_of[id] or { return none })?
	return InferredType{
		text: pt
		mod:  site.mod
		file: site.file
	}
}

// method_lambda_param is lambda_param for a lambda passed to a method of `t`, the step `lm:name:j:k`:
// parameter k of the function type of the method's parameter j. With no method of the name on the
// type or the type its alias names, an array's lambda_elem_methods take its element, as V's
// builtin does: `xs.map(|x| ...)`, while a type's own `map` takes what its declaration says. A type
// the method's or its receiver's type parameters name is not followed: none.
fn (inf &Infer) method_lambda_param(t InferredType, step string, file string) ?InferredType {
	parts := step.split(':')
	if parts.len != 3 {
		return none
	}
	mut recv := InferredType{
		...t
		text: bare_type(t.text)
	}
	// an array's lambda_elem_methods are builtin's, whose lambda takes an element (builtin declares
	// `map` and the rest on `array`, of voidptr). An alias of an array has them too, unless it
	// declares its own: method_on finds the array's through the alias, so the alias's own is the
	// one that differs from what the array it names has
	if !recv.text.starts_with('[') && parts[0] in lambda_elem_methods {
		named := inf.unalias(recv, file)
		if named.text.starts_with('[') {
			own := inf.method_on(recv, parts[0], file, 0) or { '' }
			if own == '' || own == (inf.method_on(named, parts[0], file, 0) or { '' }) {
				recv = named
			}
		}
	}
	if recv.text.starts_with('[') && parts[0] in lambda_elem_methods {
		return InferredType{
			...recv
			text: elem_type(recv.text)?
		}
	}
	id := inf.method_on(recv, parts[0], file, 0)?
	sig := inf.sig_of[id] or { return none }
	// the parameters past the receiver, `fn (b Box) each(f fn (Item))`
	pt := lambda_param_text(sig.all_after(') '), parts[1].int(), parts[2].int())?
	if is_generic_param(strip_generic_args(bare_type(pt)).all_after_last('.'))
		|| split_type_args(pt).any(is_generic_param(it)) {
		return none
	}
	site := inf.decl_site(id, inf.name_of[id] or { return none })?
	return InferredType{
		text: pt
		mod:  site.mod
		file: site.file
	}
}

// lambda_param_text is the type text of parameter k of the function type of parameter j of the
// signature `sig`, `T` of `f fn (T) string` for j 0 and k 0. none when there is no such parameter
// or it isn't of function type.
fn lambda_param_text(sig string, j int, k int) ?string {
	ptypes := param_types(sig)
	if j < 0 || j >= ptypes.len || !ptypes[j].starts_with('fn') {
		return none
	}
	inner := param_types(ptypes[j])
	if k < 0 || k >= inner.len || inner[k] == '' {
		return none
	}
	return inner[k]
}

// call_site_args maps each call site of an edge's arg_sites to its argument recipes, by the
// offset its `at:` site names. A site's `ta:` site, if it has one, comes between the two.
fn call_site_args(arg_sites string) map[string]string {
	mut out := map[string]string{}
	mut at := ''
	for site in arg_sites.split(arg_site_end) {
		if site.starts_with('at:') {
			at = site[3..]
			continue
		}
		if at == '' || site.starts_with('ta:') {
			continue
		}
		out[at] = site
		at = ''
	}
	return out
}

// spawned_thread is the type of the thread a spawned call starts, given the
// call's result t: `thread T`, or bare `thread` when T isn't a plain type name
// (a result, an option, a generic parameter) or isn't known.
fn spawned_thread(t InferredType) InferredType {
	plain := t.text != '' && !t.text.starts_with('thread')
		&& (is_named_type(t.text) || t.text.starts_with('['))
		&& !is_generic_param(t.text.trim_left('[]'))
	if !plain {
		return InferredType{
			text: 'thread'
			mod:  t.mod
			file: t.file
		}
	}
	return InferredType{
		text: 'thread ' + t.text
		mod:  t.mod
		file: t.file
	}
}

// is_thread_type reports whether a type is a thread: bare, or with the result it
// yields (`thread int`).
fn is_thread_type(t string) bool {
	return t == 'thread' || t.starts_with('thread ')
}

// unsigned_counterparts pairs each integer type with the unsigned type `x >>> n`
// has for an x of that type, the one of the same width (V's
// unsigned_shift_result_type). `int` is left out: its width is the platform's,
// and a literal operand has no type to name.
const unsigned_counterparts = {
	'i8':    'u8'
	'i16':   'u16'
	'i32':   'u32'
	'rune':  'u32'
	'i64':   'u64'
	'i128':  'u128'
	'isize': 'usize'
	'u8':    'u8'
	'u16':   'u16'
	'u32':   'u32'
	'u64':   'u64'
	'u128':  'u128'
	'usize': 'usize'
}

// unsigned_of is the unsigned type `x >>> n` has for an operand of type t.
fn unsigned_of(t string) ?string {
	return unsigned_counterparts[t] or { return none }
}

// comptime_recipe is `recipe` with each comptime-narrowed type parameter settled. A `$if T is X`
// block sees T as X (retype_recipe keeps both as `ctp:T:X`), and that is `ct:X` when X is a
// concrete type. When X is an interface, V compiles the block for each instance that implements
// it and the value keeps the instance's type, so the step is the parameter itself, `t:T`, which
// the instances resolve (see expand_type_param_calls)
fn (inf &Infer) comptime_recipe(recipe string, file string) string {
	mut alts := []string{}
	for alt in recipe.split(recipe_alt) {
		mut steps := []string{}
		for step in alt.split(recipe_sep) {
			if step.starts_with('ctp:') {
				parts := step[4..].split(':')
				if parts.len == 2 && inf.names_interface(parts[1], file) {
					steps << 't:' + parts[0]
				} else if parts.len == 2 {
					steps << 'ct:' + parts[1]
				} else {
					steps << step
				}
			} else {
				steps << step
			}
		}
		alts << steps.join(recipe_sep)
	}
	return alts.join(recipe_alt)
}

// declared_file is the file that declares the type `short` in module `mod`, when only one
// does, or `fallback`. An instance's own file is the one of the call that made it, which
// may be another file than the declaration, a test-only one, say
fn (inf &Infer) declared_file(short string, mod string, fallback string) string {
	mut files := []string{}
	for c in inf.by_type_name[short] or { []TypeCand{} } {
		if c.mod == mod && c.file !in files {
			files << c.file
		}
	}
	return if files.len == 1 { files[0] } else { fallback }
}

// comptime_sites is `sites` (arg_sites) with comptime_recipe applied to each argument's recipe.
// An `at:` site names a call's offset and a `ta:` site its explicit type arguments; neither has a
// narrowed step
fn (inf &Infer) comptime_sites(sites string, file string) string {
	mut out := []string{}
	for site in sites.split(arg_site_end) {
		if site.starts_with('ta:') || site.starts_with('at:') {
			out << site
			continue
		}
		mut args := []string{}
		for arg in site.split('\x0b') {
			args << inf.comptime_recipe(arg, file)
		}
		out << args.join('\x0b')
	}
	return out.join(arg_site_end)
}

// names_interface reports whether `t`, with its `&` and `[]` taken off, names an interface
fn (inf &Infer) names_interface(t string, file string) bool {
	scope := inf.scope_of[file] or { FileScope{} }
	mut base := t
	for {
		if base.starts_with('&') {
			base = base[1..]
		} else if base.starts_with('[]') {
			base = base[2..]
		} else {
			break
		}
	}
	if base in primitive_types {
		return false
	}
	short := base.all_after_last('.')
	qual := if base.contains('.') { base.all_before_last('.') } else { '' }
	decl := inf.find_type(short, qual, InferredType{ mod: scope.mod, file: file }, file) or {
		return false
	}
	return decl.id in inf.iface_ids
}

// comptime_type is the type a `$if T is X` block takes T to be, `name` read in
// `file`, where X may be wrapped as `&X` or `[]X`. Not when X is an interface:
// V's `T is Iface` holds for any T implementing it, so the block's T is not the
// interface, and nothing here says which type T is.
fn (inf &Infer) comptime_type(name string, file string) ?InferredType {
	scope := inf.scope_of[file] or { FileScope{} }
	mut base := name
	for {
		if base.starts_with('&') {
			base = base[1..]
		} else if base.starts_with('[]') {
			base = base[2..]
		} else {
			break
		}
	}
	if base !in primitive_types {
		short := base.all_after_last('.')
		qual := if base.contains('.') { base.all_before_last('.') } else { '' }
		decl := inf.find_type(short, qual, InferredType{ mod: scope.mod, file: file }, file)?
		if decl.id in inf.iface_ids {
			return none
		}
	}
	return InferredType{
		text: name
		mod:  scope.mod
		file: file
	}
}

// find_const is the const or global that `name` names from `file`: one of
// its module's (in a standalone program, of its own file, unless its `main`
// module is one program), of builtin, or of a `module builtin` file of its directory;
// with a module path, `os.args`, one of that module's.
fn (inf &Infer) find_const(name string, file string) ?Symbol {
	short := name.all_after_last('.')
	qual := if name.contains('.') { name.all_before_last('.') } else { '' }
	cands := inf.consts[short] or { return none }
	scope := inf.scope_of[file] or { FileScope{} }
	mut own := []Symbol{}
	mut reachable := []Symbol{}
	for c in cands {
		if test_private(c.file, file) {
			continue
		}
		// a standalone program's own file, or any file of a `main` module that is one
		// program, or a `module main` file in a test's directory with no `fn main`, as
		// call resolution takes it (sees_in_module). A const's id is shared by every
		// file of the directory declaring it, so whether it is in a `module main` file
		// is read from its own file; solo and no_main hold for the whole directory, so
		// any of its sites tells them
		csite := inf.site_of[c.id] or { DeclSite{} }
		caller := DeclSite{
			mod:              scope.mod
			file:             file
			is_main:          scope.is_main
			solo:             csite.solo
			no_main:          csite.no_main
			module_unwritten: scope.module_unwritten
		}
		if qual == '' && c.parent == scope.mod && (c.file == file
			|| caller.sees_in_module(c.file, (inf.scope_of[c.file] or { FileScope{} }).is_main)) {
			own << c
		}
		// builtin's, and that of a `module builtin` file of the caller's own directory, which V
		// compiles in, with or without a `fn main` beside it
		if (qual != '' && import_reaches(c.parent, qual))
			|| (qual == '' && (import_reaches(c.parent, 'builtin') || (c.parent == scope.mod
				&& (inf.scope_of[c.file] or { FileScope{} }).declared == 'builtin'))) {
			reachable << c
		}
	}
	for tier in [own, reachable] {
		if tier.len > 0 && tier.all(it.id == tier[0].id) {
			return tier[0]
		}
	}
	return none
}

// split_type_args are the arguments in a generic type's brackets, `Queue[[]string]`
// -> [[]string]: a nested bracket stays with the argument it is in. Empty for a
// type without brackets, and for an array or map, whose bracket isn't a
// generic one.
fn split_type_args(t string) []string {
	mut text := t.trim_space().trim_left('&')
	if text.starts_with('[') || text.starts_with('map[') || text.starts_with('chan ') {
		return []string{}
	}
	open := text.index('[') or { return []string{} }
	close := text.last_index(']') or { return []string{} }
	if close <= open + 1 {
		return []string{}
	}
	inner := text[open + 1..close]
	mut out := []string{}
	mut depth := 0
	mut cur := ''
	for i in 0 .. inner.len {
		c := inner[i]
		if c == `[` {
			depth++
		} else if c == `]` {
			depth--
		}
		if c == `,` && depth == 0 {
			out << cur.trim_space()
			cur = ''
			continue
		}
		cur += inner[i..i + 1]
	}
	out << cur.trim_space()
	return out
}

// qualify_type_names names the unqualified types in a type text as declared in
// module `mod`, so that a type argument taken from one module still means the
// same type where it is substituted into another module's declaration: `[]Config`
// in `main` becomes `[]main.Config`. A name already qualified stays as written, and so
// does a type parameter, `T`.
fn qualify_type_names(t string, mod string) string {
	if mod == '' {
		return t
	}
	mut out := ''
	mut i := 0
	for i < t.len {
		if t[i].is_letter() || t[i] == `_` {
			mut j := i
			for j < t.len && (t[j].is_letter() || t[j].is_digit() || t[j] == `_` || t[j] == `.`) {
				j++
			}
			word := t[i..j]
			if word[0].is_capital() && !word.contains('.') && !is_generic_param(word) {
				out += '${mod}.${word}'
			} else {
				out += word
			}
			i = j
			continue
		}
		out += t[i..i + 1]
		i++
	}
	return out
}

// owner_args substitutes the type arguments a generic receiver was written with
// (`Queue[int]`) for the type parameters its declaration names (`Queue[T]`), in
// the text a member of it returns or holds, `T` in `!T` or `[]T`. It does
// nothing unless `owner`, the type that declares the member, is the receiver's
// own type and the counts agree.
fn owner_args(text string, recv InferredType, owner string, params []string) string {
	args := split_type_args(recv.text)
	if params.len == 0 || params.len != args.len || owner != bare_name(recv.text) {
		return text
	}
	mut out := text
	for i, param in params {
		out = subst_word(out, param, qualify_type_names(args[i], recv.mod))
	}
	return out
}

// bare_name is the last name of a type text, without its module, `Queue` for
// `datatypes.Queue[int]` and `&Queue[T]`.
fn bare_name(t string) string {
	return strip_generic_args(bare_type(t)).all_after_last('.')
}

// subst_word replaces each `word` in a type text that stands alone, not as
// part of a longer name (`T` in `[]T` or `!T`, not in `Tree` or `x.T`).
fn subst_word(text string, word string, repl string) string {
	mut out := ''
	mut i := 0
	for i < text.len {
		end := i + word.len
		if end <= text.len && text[i..end] == word {
			before := if i > 0 { text[i - 1] } else { u8(` `) }
			after := if end < text.len { text[end] } else { u8(` `) }
			if !is_name_byte(before) && before != `.` && !is_name_byte(after) && after != `.` {
				out += repl
				i = end
				continue
			}
		}
		out += text[i..i + 1]
		i++
	}
	return out
}

fn is_name_byte(c u8) bool {
	return c.is_letter() || c.is_digit() || c == `_`
}

// returns is the return type of the function or method with id `id`, in the
// scope it is declared in.
// fn_return is the return type of a function type written as text, `fn () Doc`, what follows its
// parameter list, which can itself be a function, `fn () fn () Doc`, or several, `fn () (int, Doc)`.
// none when it returns nothing.
fn fn_return(t string) ?string {
	open := t.index('(') or { return none }
	mut depth := 0
	for i in open .. t.len {
		if t[i] == `(` {
			depth++
		} else if t[i] == `)` {
			depth--
			if depth == 0 {
				ret := t[i + 1..].trim_space()
				return if ret == '' { none } else { ret }
			}
		}
	}
	return none
}

// caller_tparams are the type parameters the declaration `id` can name: a generic function's,
// or a method's receiver type parameters and its own.
fn (inf &Infer) caller_tparams(id string) []string {
	mut out := (inf.generics_of[id] or { []string{} }).clone()
	out << inf.tparams_of[id] or { []string{} }
	return out
}

// same_return is the return type shared by every id, or none when they differ.
fn (inf &Infer) same_return(ids []string) ?InferredType {
	first := inf.returns(ids[0])?
	for id in ids[1..] {
		if inf.returns(id)?.text != first.text {
			return none
		}
	}
	return first
}

// agreed_return is the type every declaration in `ids` returns: each has a return type, all spell
// it alike, the spelling is a single type name (is_single_type_name, after bare_type), and each
// declaration's file reads it as the same declared type, or none of them as a declared type. A
// spelling that is no single type name (an array, a map, a function type, a type with type
// arguments) never agrees across ids: the names inside it are read by each declaration's file,
// and one module is no guarantee they are the same (each program of a `module main` folder
// declares its own). none for no ids, or on any difference; one id is its own return type.
fn (inf &Infer) agreed_return(ids []string) ?InferredType {
	mut types := []InferredType{}
	for id in ids {
		types << inf.returns(id)?
	}
	return inf.agreed(types)
}

// agreed is the type every one of `types` is, by agreed_return's rule: all spelled alike, the
// spelling a single type name when there are several, and each read in its own file as the same
// declared type, or none of them as a declared type. none for no types, or on any difference.
fn (inf &Infer) agreed(types []InferredType) ?InferredType {
	if types.len == 0 {
		return none
	}
	first := types[0]
	first_decl := inf.declared_type_id(first)
	for r in types[1..] {
		if r.text != first.text || inf.declared_type_id(r) != first_decl {
			return none
		}
		if !is_single_type_name(bare_type(r.text)) {
			return none
		}
	}
	return first
}

// c_call_return is the type the call `call` of a C function, `C.name(...)`, has: what the
// declarations its edge reaches return (host_decls, the nearest ones), each read in its own file,
// when they agree (agreed). none when they disagree, when the program reaches none, or when one of
// them is no function (a C type alias) or returns nothing.
fn (inf &Infer) c_call_return(call Edge) ?InferredType {
	d := host_decls(call, inf.c_callees, inf.site_of, inf.imports_of, inf.mod_imports,
		inf.import_next)?
	mut types := []InferredType{}
	for c in d.decls {
		sigs := inf.c_sigs[c.id + '\x00' + c.file] or { return none }
		for sig in sigs {
			ret := return_type(sig, call.to)
			if ret == '' {
				return none
			}
			types << InferredType{
				text: ret
				mod:  c.mod
				file: c.file
			}
		}
	}
	return inf.agreed(types)
}

// is_single_type_name reports whether a type text is one name and nothing around it (`Foo`,
// `os.File`, `voidptr`): no array, map, channel, function type or type arguments, whose names
// each module reads for itself.
fn is_single_type_name(text string) bool {
	return is_named_type(text) && text.bytes().all(is_name_byte(it) || it == `.`)
}

// declared_type_id is the id of the declaration the module of `t` reads its type as, '' when it
// is no single named type or names no declaration there.
fn (inf &Infer) declared_type_id(t InferredType) string {
	text := bare_type(t.text)
	if !is_single_type_name(text) {
		return ''
	}
	named := text
	qual := if named.contains('.') { named.all_before_last('.') } else { '' }
	d := inf.named_decl(named.all_after_last('.'), qual, t, t.file) or { return '' }
	return d.id
}

fn (inf &Infer) returns(id string) ?InferredType {
	sig := inf.sig_of[id] or { return none }
	mut name := inf.name_of[id] or { return none }
	// a C binding's signature spells its name `C.name`, and it is indexed that way too
	if id.starts_with('C.') {
		name = 'C.' + name
	}
	ret := return_type(sig, name)
	if ret == '' {
		return none
	}
	site := inf.decl_site(id, name)?
	return InferredType{
		text: ret
		mod:  site.mod
		file: site.file
	}
}

fn (inf &Infer) decl_site(id string, name string) ?CallCand {
	for c in inf.by_name[name] or { return none } {
		if c.id == id {
			return c
		}
	}
	return none
}

// method_on is the id of the method `name` on type `t`, called from `file`.
// It looks where V would: for an array, a method declared on that array type
// (`[]string.join`) and then on `array`; for a named type, the declaration
// that its qualifier, or its module and builtin, make visible.
fn (inf &Infer) method_on(t InferredType, name string, file string, depth int) ?string {
	text := bare_type(t.text)
	cands := inf.by_name[name] or { return none }
	// an array whose element type isn't known: `join` is the `[]string` method, and no other
	// array has one (see string_array_methods)
	if text == '[]' && name in string_array_methods {
		if id := inf.only_array_method(cands, name) {
			return id
		}
	}
	if text.starts_with('[') {
		if text.starts_with('[]') {
			if id := inf.pick_method(cands, name, text, '', t, file) {
				return id
			}
			if id := inf.owner_method(cands, name, text, t) {
				return id
			}
		}
		return inf.pick_method(cands, name, 'array', '', InferredType{ mod: 'builtin' }, file)
	}
	if text.starts_with('map[') {
		if id := inf.owner_method(cands, name, text, t) {
			return id
		}
		return inf.pick_method(cands, name, 'map', '', InferredType{ mod: 'builtin' }, file)
	}
	if text.starts_with('chan ') {
		return inf.pick_method(cands, name, 'chan', '', InferredType{ mod: 'builtin' }, file)
	}
	if !is_named_type(text) {
		return none
	}
	named := strip_generic_args(text)
	short := named.all_after_last('.')
	qual := if named.contains('.') { named.all_before_last('.') } else { '' }
	if is_generic_param(short) {
		return none
	}
	if id := inf.pick_method(cands, name, short, qual, t, file) {
		return id
	}
	// a method a module declares on a C struct, `fn (mut p C.sg_pipeline) free()`, has the owner
	// `C.sg_pipeline`: found in t's file, then its module, then, as a C struct is one name for
	// the whole program (c_struct), the one module that declares it
	if qual == 'C' {
		if id := inf.pick_method(cands, name, 'C.' + short, '', t, file) {
			return id
		}
		mut ids := []string{}
		for c in cands {
			if c.is_method && !test_private(c.file, file)
				&& c.id.all_before('@') == '${c.mod}.C.${short}.${name}' && c.id !in ids {
				ids << c.id
			}
		}
		if ids.len == 1 {
			return ids[0]
		}
	}
	if depth >= embed_depth {
		return none
	}
	decl := inf.find_type(short, qual, t, file) or { return none }
	// a method on the type an alias names, `type Bytes = []u8`
	if target := inf.alias_of[decl.id] {
		if bare_type(target) == text {
			return none
		}
		return inf.method_on(InferredType{ text: target, mod: decl.mod, file: decl.file },
			name, file, depth + 1)
	}
	// a method of an embedded struct or interface
	mut found := []string{}
	for emb in inf.embedded(decl) {
		if id := inf.method_on(emb.as_type(), name, file, depth + 1) {
			if id !in found {
				found << id
			}
		}
	}
	return if found.len == 1 { found[0] } else { none }
}

// only_array_method is the one method `name` that builtin declares on an array of some
// element type, or none when builtin declares it on several.
fn (inf &Infer) only_array_method(cands []CallCand, name string) ?string {
	mut ids := []string{}
	for c in cands {
		if !c.is_method || !import_reaches(c.mod, 'builtin') {
			continue
		}
		id := c.id.all_before('@')
		if !id.starts_with(c.mod + '.') || !id.ends_with('.' + name) {
			continue
		}
		decl_owner := id[c.mod.len + 1..id.len - name.len - 1]
		if decl_owner.starts_with('[]') && id !in ids {
			ids << id
		}
	}
	if ids.len == 1 {
		return ids[0]
	}
	return none
}

// pick_method keeps the methods declared on `owner` and narrows them the way
// resolve_by_receiver_type does: the type's own file, its module, then a module
// its qualifier names, or builtin. Where a tier holds several methods of one generic
// type, each for other type arguments, the receiver's own arguments pick one
// (instance_method).
fn (inf &Infer) pick_method(cands []CallCand, name string, owner string, qual string, t InferredType, file string) ?string {
	mut same_file := []CallCand{}
	mut own_mod := []CallCand{}
	mut reachable := []CallCand{}
	for c in cands {
		if !c.is_method || test_private(c.file, file) {
			continue
		}
		// the id is `<module>.<owner>.<name>`, where a generic owner keeps its
		// parameters, `Set[T]`
		id := c.id.all_before('@')
		if !id.starts_with(c.mod + '.') || !id.ends_with('.' + name) {
			continue
		}
		decl_owner := id[c.mod.len + 1..id.len - name.len - 1]
		if decl_owner != owner && (owner.starts_with('[') || strip_generic_args(decl_owner) != owner) {
			continue
		}
		if qual == '' && c.file == t.file {
			same_file << c
		}
		if qual == '' && c.mod == t.mod {
			own_mod << c
		}
		if import_reaches(c.mod, 'builtin') || (qual != '' && import_reaches(c.mod, qual)) {
			reachable << c
		}
	}
	for tier in [same_file, own_mod, if qual != '' { exact_calls(reachable, qual) } else { reachable }] {
		if id := only_id(tier) {
			return id
		}
		if id := instance_method(tier, name, bare_type(t.text)) {
			return id
		}
	}
	return none
}

// instance_method is the one of several methods `name` declared on one generic type for different
// instantiations, `fn (e Expect[[]int]) m()` and `fn (e Expect[[]T]) m()`, that a receiver of type
// `text` (`Expect[[]string]`) calls, as V picks it: the one declared for text's own type arguments,
// else the one whose pattern they fit (fits_pattern). The methods are all of one type, as pick_method keeps
// them. none when text has no type arguments or no one method is left: `Expect[T]` and `Expect[[]T]`
// both fit `Expect[[]int]`, a program neither of V's compilers builds.
fn instance_method(cands []CallCand, name string, text string) ?string {
	args := split_type_args(text).map(it.replace(' ', ''))
	if args.len == 0 || cands.len < 2 {
		return none
	}
	mut exact := []CallCand{}
	mut fitting := []CallCand{}
	for c in cands {
		id := c.id.all_before('@')
		dargs := split_type_args(id[c.mod.len + 1..id.len - name.len - 1]).map(it.replace(' ', ''))
		if dargs == args {
			exact << c
		}
		if all_fit(dargs, args) {
			fitting << c
		}
	}
	if id := only_id(exact) {
		return id
	}
	return if exact.len == 0 { only_id(fitting) } else { none }
}

// fits_pattern reports whether the type `typ` is an instance of the receiver pattern `pat`, each type
// parameter of which (`T`, `K`) stands for any type: `[]string` fits `[]T`, `map[string]int` fits
// `map[K]V`, `Box[int]` fits `Box[T]`, `[]int` fits `T` but not `map[K]V`. A parameter is free each
// time, as V builds no receiver that names one twice (`Two[T, T]`: unknown method). A named type is
// compared by its name, as a caller qualifies it (`toml.Any`) and the declaration does not. Any other
// form, `&T` among them, fits only itself.
fn fits_pattern(pat string, typ string) bool {
	if is_generic_param(pat) {
		return true
	}
	if pat.starts_with('map[') {
		pk, pv := map_parts(pat) or { return false }
		tk, tv := map_parts(typ) or { return false }
		return typ.starts_with('map[') && fits_pattern(pk, tk) && fits_pattern(pv, tv)
	}
	if pat.starts_with('[') {
		// `[]T` and `[3]T`: the same brackets, then an element that fits
		end := pat.index(']') or { return false }
		return typ.starts_with(pat[..end + 1]) && fits_pattern(pat[end + 1..], typ[end + 1..])
	}
	if strip_generic_args(pat).all_after_last('.') != strip_generic_args(typ).all_after_last('.') {
		return false
	}
	return all_fit(split_type_args(pat), split_type_args(typ))
}

// all_fit reports whether each type of `types` fits the pattern at its place in `pats` (fits_pattern).
fn all_fit(pats []string, types []string) bool {
	if pats.len != types.len {
		return false
	}
	for i, p in pats {
		if !fits_pattern(p, types[i]) {
			return false
		}
	}
	return true
}

// owner_method is the method `name` declared on the array or map type `text` names,
// found by the module each type of it comes from (owner_name): a module's `[]Any`
// method is the method of `[]toml.Any` in a file that imports toml. It is the same
// type whether or not the file imports the module, so visibility doesn't narrow it.
fn (inf &Infer) owner_method(cands []CallCand, name string, text string, t InferredType) ?string {
	sc := inf.scope_of[t.file] or { FileScope{} }
	imports := inf.imports_of[t.file] or { []string{} }
	mut ids := []string{}
	for c in cands {
		if !c.is_method || test_private(c.file, t.file) {
			continue
		}
		// the declaring module must be one the file can name: its own, builtin, or imported
		// (a JS-backend declaration is none of these in a C build)
		if c.mod != sc.mod && !import_reaches(c.mod, 'builtin') && !imports.any(import_reaches(c.mod, it)) {
			continue
		}
		id := c.id.all_before('@')
		if !id.starts_with(c.mod + '.') || !id.ends_with('.' + name) {
			continue
		}
		decl_owner := id[c.mod.len + 1..id.len - name.len - 1]
		if owner_matches(decl_owner, c.mod, text, sc) && id !in ids {
			ids << id
		}
	}
	if ids.len == 1 {
		return ids[0]
	}
	return none
}

// type_tokens splits a type text into its names and its punctuation: `map[string]toml.Any`
// is `map`, `[`, `string`, `]` and `toml.Any`.
fn type_tokens(t string) []string {
	mut out := []string{}
	mut i := 0
	for i < t.len {
		mut j := i + 1
		if t[i].is_letter() || t[i].is_digit() || t[i] == `_` || t[i] == `.` {
			for j < t.len && (t[j].is_letter() || t[j].is_digit() || t[j] == `_` || t[j] == `.`) {
				j++
			}
		}
		out << t[i..j]
		i = j
	}
	return out
}

// owner_matches reports whether `decl_owner`, the owner a method declares in module
// `decl_mod` (`[]Any`), is the array or map type `text` (`[]toml.Any`) as a file with
// scope `sc` writes it: each name is the declared one, written from the module it is
// declared in or named through an import that reaches that module (import_reaches).
fn owner_matches(decl_owner string, decl_mod string, text string, sc FileScope) bool {
	decl := type_tokens(decl_owner)
	written := type_tokens(text)
	if decl.len != written.len {
		return false
	}
	for i, d in decl {
		w := written[i]
		if d == w {
			if d[0].is_capital() && decl_mod != sc.mod {
				return false
			}
			continue
		}
		if w.contains('.') && !d.contains('.') && w.all_after_last('.') == d {
			path := sc.prefixes[w.all_before_last('.')] or { w.all_before_last('.') }
			if import_reaches(decl_mod, path) {
				continue
			}
		}
		return false
	}
	return true
}

// find_type is the declaration of the type named `short`, qualified by `qual`,
// as seen from `t`'s scope. Only a C declaration is a type qualified by `C`, and
// it is none of a name without that qualifier, as in resolve_type_ref: the alias
// `type Counter = C.Counter` is `Counter`, not the C struct beside it.
fn (inf &Infer) find_type(short string, qual string, t InferredType, file string) ?TypeCand {
	cands := inf.by_type_name[short] or { return none }
	mut same_file := []TypeCand{}
	mut own_mod := []TypeCand{}
	mut reachable := []TypeCand{}
	for c in cands {
		if test_private(c.file, file) || c.declares_host('C') != (qual == 'C') {
			continue
		}
		if qual == '' && c.file == t.file {
			same_file << c
		}
		if qual == '' && c.mod == t.mod {
			own_mod << c
		}
		if import_reaches(c.mod, 'builtin') || (qual != '' && import_reaches(c.mod, qual)) {
			reachable << c
		}
	}
	if qual != '' {
		reachable = exact_types(reachable, qual)
	}
	for tier in [same_file, own_mod, reachable] {
		if id := only_type_id(tier) {
			for c in tier {
				if c.id == id {
					return c
				}
			}
		}
	}
	return none
}

// enum_type is the enum `name` names from `file`, the type of a member selected
// from it. A qualified name, `gg.HorizontalAlign`, is an enum of that module.
fn (inf &Infer) enum_type(name string, file string) ?InferredType {
	scope := inf.scope_of[file] or { FileScope{} }
	short := name.all_after_last('.')
	qual := if name.contains('.') { name.all_before_last('.') } else { '' }
	decl := inf.find_type(short, qual, InferredType{ mod: scope.mod, file: file }, file)?
	if decl.id !in inf.enum_ids {
		return none
	}
	return decl.as_type()
}

// lowercase_type is the type that `name`, which the walk recorded as a value (`g:name`) or a
// function, names as `file` sees it: `_zbr_ty_Point` of `_zbr_ty_Point.new(4)`, or
// `zbrgen._zbr_ty_Value` of `zbrgen._zbr_ty_Value(v)`. A `@[generated]` or `@[translated]` module
// may name a type without a capital, which the walk can't tell from a const by its name, as V's
// parser can't without the module's declarations (is_generated_type_name); a capitalized name it
// already reads as a type (V3File.callee) or a cast. The type comes first, as V reads
// `array.first()` beside a `const array` as a static of builtin's array, and refuses a const of a
// type's name in one module. none for a C or JS name.
fn (inf &Infer) lowercase_type(name string, file string) ?TypeCand {
	short := name.all_after_last('.')
	qual := if name.contains('.') { name.all_before_last('.') } else { '' }
	if short == '' || qual in ['C', 'JS'] || qual.starts_with('JS.') {
		return none
	}
	scope := inf.scope_of[file] or { FileScope{} }
	return inf.find_type(short, qual, InferredType{ mod: scope.mod, file: file }, file)
}

// is_enum reports whether `t` names an enum.
fn (inf &Infer) is_enum(t InferredType, file string) bool {
	text := bare_type(t.text)
	if !is_named_type(text) {
		return false
	}
	named := strip_generic_args(text)
	qual := if named.contains('.') { named.all_before_last('.') } else { '' }
	decl := inf.find_type(named.all_after_last('.'), qual, t, file) or { return false }
	return decl.id in inf.enum_ids
}

// field_of is the type of field `name` of the struct `t` names.
fn (inf &Infer) field_of(t InferredType, name string, file string, depth int) ?InferredType {
	text := bare_type(t.text)
	// a dynamic array is builtin's `array` (`a.flags`), and a map its `map`;
	// a fixed array has no fields
	if text.starts_with('[]') || text.starts_with('map[') {
		return inf.field_of(InferredType{
			text: if text.starts_with('[]') { 'array' } else { 'map' }
			mod:  'builtin'
		}, name, file, depth)
	}
	if !is_named_type(text) {
		return none
	}
	named := strip_generic_args(text)
	short := named.all_after_last('.')
	qual := if named.contains('.') { named.all_before_last('.') } else { '' }
	if is_generic_param(short) {
		return none
	}
	decl := inf.named_decl(short, qual, t, file)?
	key := '${decl.id}\x00${name}'
	if ft := inf.field_type[key] {
		// `s.items` of a `Stack[int]` is `[]int`, where the field is `[]T`
		return InferredType{
			text:     owner_args(ft, t, short, inf.generics_of[decl.id] or { []string{} })
			mod:      decl.mod
			file:     decl.file
			field_id: inf.field_id[key] or { '' }
		}
	}
	if depth >= embed_depth {
		return none
	}
	if target := inf.alias_of[decl.id] {
		if bare_type(target) == text {
			return none
		}
		return inf.field_of(InferredType{ text: target, mod: decl.mod, file: decl.file },
			name, file, depth + 1)
	}
	// a field every variant of a sum type has, `k.text` of `type Key = Bare | Quoted`, which
	// V lets the sum type's value read; the variants agree on its type, so the first says it.
	// A field only some variants have is not the sum type's (`str` of `string` in `int | string`)
	variants := inf.sum_variants[decl.id] or { []string{} }
	mut shared := ?InferredType(none)
	for v in variants {
		ft := inf.field_of(InferredType{ text: v, mod: decl.mod, file: decl.file }, name,
			file, depth + 1) or { return none }
		if shared == none {
			shared = ft
		}
	}
	if st := shared {
		return st
	}
	// a field of an embedded struct, or the embedded struct itself, `s.Base`; copies of a struct
	// declared per platform that embed a different Base each name no one type
	mut found := []InferredType{}
	mut embeds_named := []InferredType{}
	for emb in inf.embedded(decl) {
		et := emb.as_type()
		if et.text == name {
			if et !in embeds_named {
				embeds_named << et
			}
			continue
		}
		if ft := inf.field_of(et, name, file, depth + 1) {
			found << ft
		}
	}
	if embeds_named.len > 0 {
		return if embeds_named.len == 1 { embeds_named[0] } else { none }
	}
	return if found.len == 1 { found[0] } else { none }
}

// named_decl is the declaration a type name written with the qualifier `qual` names: a C or
// JS type is one the host declares, and any other is read through imports (find_type).
fn (inf &Infer) named_decl(short string, qual string, t InferredType, file string) ?TypeCand {
	if qual == 'C' {
		return inf.c_struct(short, t)
	}
	if qual == 'JS' {
		cs := (inf.by_type_name[short] or { return none }).filter(it.declares_host('JS'))
		return nearest_type(cs.filter(it.file == t.file), cs.filter(it.mod == t.mod), cs)
	}
	return inf.find_type(short, qual, t, file)
}

// c_struct is the C struct `C.name` names, as seen from t's file. V's C types are
// not qualified by a module: a C struct is one name for the whole program, so the
// declaration in the nearest scope is the one: t's file, then its module, then the
// program. Declarations of one id in that scope are one struct, one per platform;
// two ids leave it unknown, and a V struct of that name is none of it.
fn (inf &Infer) c_struct(name string, t InferredType) ?TypeCand {
	cs := (inf.by_type_name[name] or { return none }).filter(it.c)
	return nearest_type(cs.filter(it.file == t.file), cs.filter(it.mod == t.mod), cs)
}

// js_host_type names the JS binding type a receiver's type text is, `JS.Promise` for a
// receiver typed `JS.Promise` or `vlib.builtin.js.JS.Promise`, and none for any other type.
fn js_host_type(t string) ?string {
	name := bare_type(t)
	if name.starts_with('JS.') {
		return name
	}
	if name.contains('.JS.') {
		return 'JS.' + name.all_after('.JS.')
	}
	return none
}

// same_type_method is the one method `name` that a type named `host` (a JS binding type,
// `JS.HTMLCanvasElement`) has, as method_on finds it on a receiver of that type, embedded
// types included. Every type of that name is tried, the binding's own and a V wrapper of
// it. none when there is no such method, or more than one.
fn (inf &Infer) same_type_method(host string, name string, file string) ?string {
	short := host.all_after('JS.')
	mut ids := []string{}
	for c in inf.by_type_name[short] or { []TypeCand{} } {
		if c.c {
			continue
		}
		if id := inf.method_on(InferredType{ text: short, mod: c.mod, file: c.file }, name, file, 0) {
			if id !in ids {
				ids << id
			}
		}
	}
	if ids.len == 1 {
		return ids[0]
	}
	return none
}

// bare_type drops what doesn't change which methods a type has: `&`, `?`,
// `!`, `mut`, `shared` and `atomic`; a variadic `...T` is an array.
fn bare_type(t string) string {
	mut s := t.trim_space()
	for {
		if s.starts_with('&') || s.starts_with('?') || s.starts_with('!') {
			s = s[1..].trim_space()
		} else if s.starts_with('mut ') || s.starts_with('shared ') {
			s = s.all_after(' ').trim_space()
		} else if s.starts_with('atomic ') {
			s = s.all_after(' ').trim_space()
		} else if s.starts_with('...') {
			s = '[]' + s[3..]
		} else {
			break
		}
	}
	return s
}

// is_named_type reports whether `t` is a type's name, `Foo`, `os.File` or
// `Box[int]`, rather than a function type, a tuple or a builtin form.
fn is_named_type(t string) bool {
	if t == '' || t.starts_with('fn ') || t.starts_with('fn(') || t.starts_with('(')
		|| t.starts_with('thread') || t == 'void' {
		return false
	}
	c := t[0]
	return c.is_letter() || c == `_`
}

// called_field is the result of calling the function-typed field `name` of `t`, as
// `p.factory()` does: the return type of the field's function type.
fn (inf &Infer) called_field(t InferredType, name string, file string) ?InferredType {
	// the field's type may be an alias of a function type, `type Factory = fn () &Conn`
	ft := inf.unalias(inf.field_of(t, name, file, 0)?, file)
	if !bare_type(ft.text).starts_with('fn') {
		return none
	}
	mut out := ft
	out.text = fn_return(bare_type(ft.text))?
	out.field_id = ''
	return out
}

// elem_type is the type of one element: of an array, `[]T` and `[N]T`, a
// map's value, or a string's byte.
fn elem_type(t string) ?string {
	if t.starts_with('[') {
		close := t.index(']') or { return none }
		return t[close + 1..]
	}
	if t.starts_with('map[') {
		_, v := map_parts(t)?
		return v
	}
	if t == 'string' {
		return 'u8'
	}
	// a channel's element, `chan T`, which `<-c` receives
	if t.starts_with('chan ') {
		return t[5..]
	}
	return none
}

// map_parts splits `map[K]V` into K and V.
fn map_parts(t string) ?(string, string) {
	mut depth := 0
	for i := 3; i < t.len; i++ {
		if t[i] == `[` {
			depth++
		} else if t[i] == `]` {
			depth--
			if depth == 0 {
				return t[4..i], t[i + 1..]
			}
		}
	}
	return none
}

// tuple_part is the `i`th type of a multi-value return, `(int, string)`.
fn tuple_part(t string, i int) ?string {
	if !t.starts_with('(') || !t.ends_with(')') {
		return none
	}
	inner := t[1..t.len - 1]
	mut parts := []string{}
	mut depth := 0
	mut start := 0
	for j, c in inner {
		if c in [`(`, `[`] {
			depth++
		} else if c in [`)`, `]`] {
			depth--
		} else if c == `,` && depth == 0 {
			parts << inner[start..j].trim_space()
			start = j + 1
		}
	}
	parts << inner[start..].trim_space()
	if i < 0 || i >= parts.len {
		return none
	}
	return parts[i]
}

// return_type reads the return type off a function's signature, `fn
// (b &Builder) str() string` -> `string`; '' when it returns nothing.
fn return_type(sig string, name string) string {
	mut at := 0
	for {
		i := sig.index_after(name, at) or { return '' }
		at = i + name.len
		if i > 0 && sig[i - 1] == ` ` && at < sig.len && sig[at] in [`(`, `[`] {
			break
		}
	}
	if sig[at] == `[` {
		// generic parameters, `fn map[T](...)`
		at = sig.index_after(']', at) or { return '' }
		at++
	}
	mut depth := 0
	for j := at; j < sig.len; j++ {
		if sig[j] == `(` {
			depth++
		} else if sig[j] == `)` {
			depth--
			if depth == 0 {
				ret := sig[j + 1..].trim_space()
				return if ret == 'void' { '' } else { ret }
			}
		}
	}
	return ''
}
