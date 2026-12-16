# Future work and known gaps

This file records the concrete limitations identified in the current Graphify
design. It is intentionally scoped to gaps that affect graph accuracy,
portability, or day-to-day use; completed features and exploratory ideas stay
in `README.md`.

## 1. Remaining call-edge ambiguity

The extractor uses V's parser and a per-file AST table. It resolves calls by
callee name, method/function shape, file/module locality, and import
visibility, but it does not run V's whole-program checker.

**Receiver type inference (October 2026).** A method call whose receiver's
type the code doesn't write now records a recipe for it at extraction
(`recipe` in backend_v.v): where the receiver comes from, such as a call's
result, a field, an element or a loop variable. `resolve_edges` follows the
recipe through the return and field types the whole graph records (infer.v)
and picks the method on the type it reaches. Extraction stays per file, so
caching, crash isolation and partially broken projects are unaffected. On the
V compiler's tree (b69f626f14) it cut unresolved calls from 28,642 to 7,733
(11.5% to 3.1% of calls), and it replaced 1,974 earlier locality guesses,
which a sample showed were mostly wrong (`name.contains('.')` on a string had
resolved to `v.types.Scope.contains`).

**Interface members and undeclared calls (October 2026).** An interface's
methods and fields are now symbols (`builtin.IError.msg`), so `err.msg()`
and any call on an interface-typed value resolve to the interface's method;
methods and fields reached through an embedded struct or interface are
followed too. A call with no declaration to resolve to, of a function value
(a variable, parameter or function-typed field), `thread.wait()` or an array
method the compiler provides, is marked `undeclared` instead of counting as
unresolved, and `explain` no longer lists it as a possible caller of a
same-named function. On the same tree: 3,775 calls unresolved (1.5%), 1,631
undeclared.

`Graph.index()` leaves undeclared calls unresolved, so query, path, explain
and communities don't link them to a same-named declaration by unique name
(109 did so on that tree).

**Consts, globals and function fields (October 2026).** A const records the
recipe of its value and a `__global` its type (globals are now symbols), so a
receiver that names one, `preface.bytes()` or `os.args.clone()`, is followed
through it. A call of a function-typed field, `s.on_running()`, resolves to
the field's declaration with provenance `inferred`, rather than being
undeclared. `str()` on a type that doesn't declare one, and a `@[flag]`
enum's `has()`/`set()`/..., are methods V writes itself and are marked
undeclared. On the V compiler's tree (245448b415): 2,748 calls unresolved
(1.1%), 2,159 undeclared; every changed resolution in a sample was a
correction (`a.flags.set(.noscan_data)` had resolved to `array.set`).

**Builtin calls, guard errors and qualified embeds (October 2026).** A plain
`error()` resolves by V's own rule: the caller's module's function, else
builtin's, since another module's needs its prefix (`log.error`); before,
an imported module's same-named function made it ambiguous. A function
with a variant per platform (`_windows.c.v`, `_linux.c.v`) is placed by the
file a call is in, where its shared id had left it with no location at all.
`err` in the `else` of `if x := f()` is `IError`, as in `or {}`. An embedded
`veb.Context` keeps its module on the `embeds` edge, so it no longer
resolves to the local `Context` that embeds it (51 structs had embedded
themselves); a module named through an import is the one `resolve_import`
found (`import wasm` is `vlib.wasm`, not `vlib.v.gen.wasm`), and never a
standalone program's directory (`examples/veb`). A dynamic array's fields
are `array`'s (`xs.flags.has()`), `first()`/`last()`/`pop()` give an
element rather than builtin's `voidptr`, and `type_name()` on a sum type or
interface is undeclared. On the V compiler's tree (245448b415): 1,561 calls
unresolved (0.61%), 2,237 undeclared; each changed resolution in a sample
was a correction (`db.DB.select()` through an embedded `sqlite.DB` had
resolved to the calling method itself).

**Qualified type references and conditional imports (October 2026).** A
`references` edge kept only a type's last name, so `img gfx.Image` in module
`gg`, which declares an `Image` of its own, pointed at `gg.Image`, and 66
declarations referenced themselves through a same-named type from another
module (50 of them structs embedding `veb.Context`). References now carry
the module as the embeds do (`type_ref` in backend_v.v), written, aliased or
selectively imported. An `import` inside `$if mysql ? { ... }` now counts
like any other, as every branch of a `$if` does: calls such as
`sgl.v2f()` in a wrapper of the same name had resolved to the wrapper
itself. On the V compiler's tree (a78037685a): unresolved references 1,283 ->
880, with 180 retargeted; unresolved calls 1,568 -> 1,516, with 80
retargeted.

**Generic call results (October 2026).** `json.decode[Config](s)!` returns
`T`; the recipe for it now carries the type arguments written in the call
(`p:` steps), and a free function's type parameters are read from its header
line (V3's parser drops them, and they go in the symbol's `recipe`), so `T`
becomes `Config`, and in `fold[T, R]` the second argument stands for `R`. An
argument that can't be named (`&T`, `[]T`) keeps its place, so the others
still line up. Receivers of a generic type are covered in the next entry. On the V compiler's tree (the same commit
as above): unresolved calls 1,516 -> 1,441 (0.56%), 64 more resolved, 1
retargeted from a same-named method in an unrelated module to the
`json2.Any` it returns, and 11 `str()`/`type_name()` calls marked undeclared
(`d.str()` on a struct without a `str` method).

**Generic receivers (October 2026).** A method or field of a generic type
takes its type arguments from the receiver's type: `q.pop()!` on a
`Queue[models.Config]` returns `models.Config`, and `q.items[0]` is a
`models.Config` where the field is `[]T`. A generic struct's type parameters
come from its header line (`struct Queue[T]`), and a method's from its
receiver (`&Queue[T]`), both kept on the symbol's recipe as for functions. The
arguments are qualified with the module they were written in before they are
substituted, so a type named in one module still means that type in another.
On the V compiler's tree: unresolved calls 1,441 -> 1,431 (0.56%), 19 more
resolved and 7 retargeted (`Foo[int].value` and `Cell[T].v` fields, a call
on `[]string` returned by `Queue[[]string].pop()`). Two earlier links, to an
unrelated `Test.v` method, now point at the `Cell.v` field they call.

**Smartcasts and match branches (October 2026).** Inside `if x is T { ... }`
and to the right of `x is T && ...`, `x` is a `T`; inside a `match x { T { ... } }`
branch with one type pattern, too. A narrowed receiver whose type lacks the method
falls back to its declared type, as V does (`x.name()` on a `Shape`, where `name` is
declared on the sum type): the call's recipe carries both, separated by `recipe_alt`,
and infer_call tries the declared one second. The walk also stops a narrowed
receiver from being resolved against its sum type, which had sent `e.method()` in a
`match e { Variant { ... } }` method of the sum type to the sum type's own method.
On the V compiler's tree: unresolved calls 1,431 -> 1,293 (0.51%), 116 more
resolved, 29 retargeted. Eight links removed were wrong: a call to a sum type's own
method (`Any.i64()` calling itself, where its `Number` branch calls `Number.i64`),
and `condition.contains` on a string resolved to two unrelated `contains` methods.
Undeclared rose by 54, all `has()` on a `@[flag]` enum, which V generates.

**Unsafe blocks and untyped map literals (October 2026).** An `unsafe { x }`
block has the type of its last expression, as `if` and `match` already did, so
`b := unsafe { xs[0] }` is the element type. A map literal written without a
type, `{ 'name': 'Joe' }`, has `map[K]V` when its keys and its values are each
one kind of literal (string, int, bool or float). On the V compiler's tree:
unresolved calls 1,293 -> 1,046 (0.41%), 240 more resolved, 34 retargeted, 23
more undeclared (`str()` on a map, which V writes). Four links removed were
guesses by name: `raw.bytestr()` on a `[]u8` had resolved to `Response.bytestr`,
and a call in a platform variant of `close_conn` to a `free` on an unrelated
Windows type.

**Files of one program (October 2026).** A directory of `module main` files
with exactly one `fn main` is one program, which V compiles together, so its
files see each other's functions as they see a module's. Previously a `main`
caller could only see its own file, so a helper in a sibling file stayed
unresolved. A directory with several `fn main`s is several programs, which
still see only their own file (the examples directory has one program per
file). On the V compiler's tree: unresolved calls 1,046 -> 913 (0.36%), 141
more resolved and 9 retargeted to the same program's declaration rather than
an imported one with the same name (`vpm`'s `rmdir_all` for `os.rmdir_all`).
None dropped.

Shifts and bit operators keep their left operand's type, so `(u128(1) << 64).str()`
resolves to `u128.str`, and `str()` on a primitive that has no declaration (`u128`
in builds that lack one) is undeclared. On the V compiler's tree: unresolved calls
913 -> 900 (0.35%).

A declaration that exists once per platform (`open_tool_cache_entry_dir` in
`toolcache_nix.c.v` and `_windows.c.v`) can't be given one call edge that is right
on every OS, and the graph must be identical on every OS. A plain call to one now
links to every platform's version (`platform_variants`), each a real declaration,
so a change to any of them shows its caller. A method call to one used to stay
unresolved, since the receiver's type isn't checked (23 calls on the V compiler's
tree at an earlier commit). On `c6bb06f5` no unresolved call is a method call to a
per-platform declaration: the only unresolved calls that share a name with one are a
function-typed field's call and two array `index` calls. A C function's result (`C.PQerrorMessage(...)`) had the C
type, which the graph didn't name; since C bindings are symbols (below) a method on it is found.

A call in a constant's, global's or struct field's initializer (`const x = f()`, `n int = f()`) is recorded as made by that declaration. Its caller id is set after the renames that give colliding declarations their own ids (`resolve_initializer_callers`), so a constant that shares a name with a function keeps its own calls. On the V compiler's tree that adds 2,023 call edges. On a 300-name sample per group, checking the graph's caller files against the source (string literals, comments and casts excluded): names declared once 98.2% → 98.7%, names declared in several files 97.5% → 98.2%.

V generates `T.zero()` for a `@[flag]` enum, and for no other enum, so an unresolved call of that form to a flag enum in the caller's module is undeclared (`enum_names` and `flag_here`, in resolve_edges). The flag is read from the attribute by `is_flag_enum` (backend_v.v) into the enum's signature. A `zero()` on an enum from another module, named through it, is matched in the module that name names (`generated_enum_mod`, November 2026); `asn1.Integer.zero()` is not one, as `Integer` is no enum.
A call on the result of a function declared once per platform is typed when every copy returns the same type (`same_return`, in infer.v), since the copies are renamed apart in a standalone program and no single one is the call's target. A call that reaches one copy of a function or method reaches all of them (`variants_of`, in resolve_edges), since the graph must match on every platform. A receiver's method is also found when its copy is named with its file (the base-name pass in resolve_callee). On the V compiler's tree that resolves 23 more calls and adds 39 call edges.

A fixed-size array literal (`['Jan', 'Feb']!`) is a postfix node over an array literal, which the recipe code didn't read, so its elements had no type. Its recipe is now the literal's (`.postfix` in recipe). On the V compiler's tree that resolves a loop over `const month_names = [...]!` and 28 other calls.

A call of a parameter of function type (`h fn () Doc`) has the function's return type (`fn_return`, in infer.v). A generic call's map or array type argument (`json.decode[map[string]json.Any](s)`) is named as written, so the type it returns is known. What's left among the receivers on the V compiler's tree is mostly generic: a return type that is a type parameter of a generic function (`extract[H]`), or of a method (`reflect[T]()`), whose own type parameters weren't stored (they are now, `tparams`, below), and a module the tree doesn't have (`markdown`). The variable of a `$for field in T.fields` loop is a builtin `FieldData` (`comptime_for` in the walk), so its `attrs` and `name` are typed.

A member of an enum (`Colour.red`) is a value of the enum's type, when the name before it is an enum and not a constant (`enum_type` and `is_enum`, in infer.v). A method on that value is then found as on any type: `str()` on an enum that declares none is one V writes, so it is undeclared, and a `@[flag]` enum's `has()` and `set()` are too. A local initialized from a member (`flags := ArrayFlags.is_slice | ...`) has the enum's type, so `flags.set(...)` no longer links to an unrelated `array.set`. On the V compiler's tree that is 23 fewer unresolved calls (791 → 768), 14 of them `str()`, and none newly unresolved.

A call of `str()` on a type that declares none is one V writes, and it returns a `string`, so a method called on the result (`x.str().contains(...)`) is found on `string`. `follow_steps` takes the type of the `str` step from the same rule that makes the call undeclared (`no_method`, in infer.v). On the V compiler's tree that resolves 42 calls on `string`, 25 of them `contains`, and none is newly unresolved.

A generic type argument written out (`json.decode[[]map[string]json.Any](s)`) is named through the file's imports like any other type text (`type_arg` calls `type_text`, in backend_v.v), so the element type it gives the result is found. Before, `json.Any` kept its alias, found no type, and `value.str()` on it linked by name to whichever `str` was declared. On the V compiler's tree that leaves 12 calls fewer unresolved (725 → 713), 11 of them `str()`, and the `int()` calls that had linked to `cmd.tools.vmcp.Args.int` now reach `json2.Any.int`.

A directory whose `alias.v` holds `@[alias: '@VMODROOT/<path>']` stands for the module at that path, as V's module aliasing does: `import x.json2` is `vlib/json2`. `alias_dir_target` (in backend_common.v) reads the target, and `resolve_import` names the module by it, so the module's calls and types resolve. The import keeps the path as written (`from` in its signature, and `f.imports`), since calls are spelled `x.json2.decode`. On the V compiler's tree that resolves 21 more calls, the 15 of `x.json2.decode` and `x.json2.encode` among them, and none is newly unresolved.

Inside `$if field.typ is T` (or `$if method.return_type is T`), the selector `x.$(field.name)` (or `x.$method()`) has the type T. `comptime_pin` reads the condition as the type it fixes, the walk carries it into the block in `pins` (set by the `.comptime_if` case), and the recipe reads it (`comptime_field_pin` and the method form). Unpinned, a field's type differs from field to field, so the call is left unresolved: a `$map` condition, a `!is`, or a compound one fixes nothing. On the V compiler's tree that resolves 5 calls more (692 → 687), 4 of them `str()`, and one `str()` on a struct that declares none is undeclared. What stays unresolved in this group is a field whose type differs by field with no check, and a method whose return type is the same for every method but not written as a check. A generic receiver (`encode_struct[T]`), also left here then, is linked since #65 (`expand_type_param_calls`, below).
A map literal's entries are typed by `literal_type` (backend_v.v), which replaces the four-kind table: a rune, a nested literal, a cast or a conversion such as `Any(1)` or `json.Any(1)`, and an arithmetic or shift of these. So `{'a': `a`}` is a `map[string]rune`, and a `str()` on it is one V writes, not a call of some other type's `str`. `typeof(x)` is a string with `.idx` and `.name`, and `dump(x)` has x's type. `<-c` is the element of the channel `c` (`elem_type`, in infer.v). On the V compiler's tree that resolves 78 calls more (687 → 609), 17 of them `str()`, and 8 `str()` calls on values that declare none are undeclared. Left alone: comptime receivers (14 callers, covered by the comptime pins), `>>>` (its result is unsigned, which a plain recipe gets wrong), a `sql` block, and enum-literal keys. The last three are typed now ("Four receivers the source states were lost" and "Four receivers from the C and thread code", below).

A type parameter `T` is an unknown type to the graph, so a method on a value typed `T` finds nothing and falls to name matching. Inside `$if T is X { ... }`, V compiles the block only when `T` is `X`, so the block's `T` is `X` (`retyped`, in backend_v.v, and the `ct:` recipe step, read by `comptime_type`, in infer.v). The same holds for a variable of type `T` in `$if v is X`. An interface is not narrowed (`iface_ids`), since `T is Shape` holds for every type implementing `Shape`, and the call is not `Shape.str`. A generic receiver with no check, which has one type per instantiation, was left here and is linked to each instance since #65 (below). What stays unresolved in this group is a `T` whose check is `$int` or another kind of type, which names no one type. On the V compiler's tree that resolves 6 calls more (609 → 603), 4 of them `str()`, and none is newly unresolved.

The first kind is 40 calls on the V compiler's tree at `c6bb06f5` (13 `str()`, 5 `type_name()`, and the rest, many of them in V's compiler tests and a few in `json2`, `json5`, `strconv`, `redis` and `cbor`). Linking them needs the types each generic is instantiated with, and most instantiations are inferred from the arguments rather than written: `format_thousands` has 2 explicit `[T]` call sites and 33 inferred ones, and `drop_owned` has 2 and 63. Resolving them means recording the type arguments at each generic call site, inferring those given as arguments, and linking each call to the method of every type it is instantiated with. That is now done for a non-method call of a free generic function (October 2026): each call records its argument recipes (`arg_sites`, in backend_v.v), the types a type parameter takes are read from them (`expand_type_param_calls`, in generics.v), and a method call on the parameter links to each type's method as an `inferred` edge. On the vlang tree that resolves 14 of the 82 bare-name calls on type parameters (343 → 329 unresolved), adds 38 inferred edges and removes none. The rest of that list is done too. A method of a generic struct links its type parameter to each instantiation of the struct, which is read from its receivers and field types (`expand_type_param_calls` and `instance_key`, in generics.v). An explicit type argument on a generic static method names its result, since the header `fn Box.new[T]` is found by its source name (`source_name`, in backend_v.v). A bare call in a method that no function of the module answers is the receiver's method of that name, as V calls it (`implicit_receiver_call`, in graphify.v). A type parameter passed on to another generic function, or built into a generic struct, takes the types of the one it comes from, followed to a fixed point (`Flow`, in generics.v). The `push_pq` case was a `mut` parameter: its signature writes the parameter as `&[]T`, which the parameter type did not strip, fixed in #65. A call on the result of such a call, `el.tag().bytes()`, takes the result type of each instance's method. With #65 to #67 and this change, the unresolved calls on the vlang tree fall from 364 to 348, and no call inside a generic struct stays unresolved. A call in a comptime branch on a type parameter, `$if T.unaliased_typ is string` or `$if T is X` with its `$else` blocks, is linked only to the instances that branch is compiled for, where the test is decided: an interface, an option, an array, a map, an enum, a sum type, a primitive, or a type's name (`guarded_instances`, in generics.v). A test on a generic or interface name, and `$struct`, keep every instance. Two edges this removed were wrong: `drop_owned[T]` to `IError.free`, which the `$interface` instance never compiles, and `ConcurrentMap.shard_for` to `string.str`, which the `$else` branch does not compile for a string key. Each call under a different branch is now its own edge, so a call that the old one-edge-per-callee merge hid can show as unresolved.

A value that is a `$if c { a } $else { b }` (vlib/builtin's `max_int`, and a local initialized from one) has the type its branches share. `recipe` takes the common recipe of the branches, and gives none when they differ or when a branch has no value, since V keeps one branch and the graph can't tell which. On the V compiler's tree that resolves 3 calls more (603 → 600), 2 of them the `str()` calls on `max_int`.

Four receivers the source states were lost. A `shared`, `atomic`, `volatile` or `static` statement writes its keyword in front of the declaration's name count, so `shared s := x` bound no name (`decl_count`, in backend_v.v). A qualified enum constant, `gg.HorizontalAlign.left`, looked up its enum by the short name and so found none (`enum_type`, in infer.v). A `sql db { select from T }!` block has the type the ORM transform gives it (`sql_expr` in the recipe). A map literal whose entries are enum members (`{.dog: 1, .cat: 2}`) had no type, since an enum member has none by `literal_type`, so the map had none (`literal_map_type` now takes the type from the entries that state one). A call of a method found in a same-named test file was linked across files, since the exact-id match skipped the test-only check (`resolve_callee`). On the V compiler's tree that resolves 22 more calls (600 → 578) and corrects two `Middleware[T].str` links to the enum methods they name.
Four receivers from the C and thread code. `spawn f()` had no recipe for the call's result, so `wait()` on the thread found no type; the spawn now carries `f`'s result, and `wait()` on a `thread` gives it (`thread T`, in infer.v). `str()` on a thread is one V writes (it prints `thread(int)`), so it is undeclared. A field of a C struct (`&C.addrinfo`) had no type, since `find_type` never matched the qualifier `C` and the `struct C.` declaration gave no field types; a field under the qualifier `C` now takes its type from that declaration. The unsigned right shift `a >>> b` has the unsigned type of `a` (`right_shift_unsigned`, in the recipe). What stays unresolved here: `C.getpgrp()`, since its declaration is in a system header the graph doesn't hold, and two C declarations with different results (`i32` and `int` for `strcmp`) would need one answer per platform. On the V compiler's tree that resolves 27 calls more (578 → 551), 3 of them `str()`.

**C function bindings (October 2026).** A `fn C.name(...) ret` declaration that vlib
writes in V source (3,063 across 422 files) was skipped, so a call of it had no
return type. It is a symbol now, with id `C.name` and signature `fn C.name(...) ret`,
so a call takes its result type from it (`extract_fn`, in backend_v.v). The `C.`
keeps it apart from a V function of the same name in the same file, the collision
the old skip guarded against. A binding is indexed under `C.name`, so a bare
`name(...)` never finds it. Copies of a binding declared in several files of ordinary
modules share one id, and the `unaddressable` rule does not apply to C ids,
since C has one namespace. A `type C.X = ...` declaration is a C type with the same
id form, and `C.X(v)` is a conversion to it, so it resolves as a call of the type.
On the vlib extract, 5,321 of the 5,329 calls to `C.` names now point at a binding
or a C type, and the 8 left undeclared name no declaration in the program. Before
this, every one of the 5,324 calls was raw.
Since November 2026 a `C.name(...)` call is linked in `resolve_edges`' own C step, as a
C type reference is (`host_type_ref`, below): to each of the nearest declarations the
calling file reaches; when it reaches none, to the name's one id in the program,
other test files' aside (extracted); with several ids (a `module main` file or two test files
split them, `disambiguate_ids`) or none, it is undeclared. `c_binding_callee`
(graphify.v) is left to type inference, which wants one sure function: it gives the one id
every declaration shares, and none when there are several. With several, the call's value
still has a type when every
declaration returns the same one (`agreed_return`, infer.v): the same spelling, a single type
name, read by each declaration's file as the same declared type. A spelling that is no single
type name (`[]Foo`, `map[string]Foo`, `Box[Foo]`, `fn () Foo`) gives the call no type, as each
program of a `module main` folder reads `Foo` as its own; no split C id on the vlang tree of
December 2026 returns one. So `p := C.mmap(...)` in
vlib/v/util/machosign keeps `p.vbytes(n)` and the `.clone()` calls after it linked, though a
program (examples/1brc) splits `C.mmap`'s ids.
Declarations of one C name in different ordinary modules share one id. Its return type was read
in the first declaration's module: when `fn C.mk() Foo` was declared in modules a and m, each
with its own `Foo`, a call in m typed its value as a's `Foo` and linked `a.Foo.go` for
`C.mk().go()`. Since December 2026 the call has the type its nearest declarations return, each
read in its own file, the ones its edge reaches (`host_decls`, shared with `host_type_ref`, and
`c_call_return`, in infer.v), or every one when it sees none of them; when those disagree it has
none, where it had the first declaration's type before. Split ids keep the rule above:
all of them must agree. On the vlang tree at `b75fac38d4` no edge changes.

What is left of C is decided, not open (measured October 2026 on the full vlang
tree, 158,767 symbols). Calls to C names: 5,806, of which 5,798 resolve to a
binding or a C type. Type references to C names: 185, all resolved. The 8 that
stay undeclared name nothing a V file declares. Two are functions declared in a
C header in the repo (`add_two_numbers` and `hello_from_c`, in
`vlib/v/tests/include_c_gen_fn_headers/cheader.h`), and three are valgrind macros
(`VALGRIND_HG_DISABLE_CHECKING`, `ANNOTATE_HAPPENS_BEFORE`,
`ANNOTATE_HAPPENS_AFTER`) from headers the repo does not hold. Resolving the two
would take a parser for C headers, a backend this graph does not have (§3), and it
would still leave the valgrind macros unresolved. They stay undeclared.

Six receivers the source states were lost, in sum-type arms, method type parameters and array aliases. A `match` on a sum type narrowed its subject only for a capitalised name, so an arm that names a primitive (`i64 { val.str() }`), a module's type (`toml.Doc { doa.ast.table.str() }`) or an array (`[]int { ... }`) left its calls untyped (`match_pattern_type`, in backend_v.v). A method's own type parameter (`fn (d Doc) reflect[T]() T`) was not kept, so `x.reflect[User]()` returned an unknown `T`; a method now keeps its type parameters (`tparams`, which the batch protocol carries), and the type arguments the call writes stand for them (`p:` steps). An alias of an array (`type Sources = [2]Source`) took its element type by the alias's own name, so `source.map(it.value.str())` was lost; `[]`, `k`, and a method the alias doesn't have now unalias it first (`unalias`). A `map` whose closure states its return type is an array of that type (`mapto`). On the V compiler's tree that leaves 58 fewer unresolved calls (551 → 493): 43 now resolve, 4 are undeclared, and 11 merged into an identical edge of the same caller, which the resolver keeps once. Six of them are `str()` calls (41 → 35). The resolved edges that changed target, checked against the source by sample, each now name the type their receiver has in that arm: `Any.i8 → Any.i8` is `string.i8` in a string arm, and `hash.Hash.size` is `sha256.Digest.size` in its `sha256.Digest` arm.

A C struct is one name for the whole program, but V's C declarations are not unique: `C.Event`, `C.KEY_EVENT_RECORD` and `C.uChar` are declared in the terminal UI's Windows files and again in vlib's compiler tests and in `vlib/term`. `c_struct` (in infer.v) gave up when a name had more than one declaration, so a field of `C.Event` in `parse_events` had no type and its `str()` stayed unresolved. It now takes the nearest declaration: the one in the field's own file, then in its module, then in the program, and declarations of one id are one struct, one per platform (as `C.addrinfo` is). On the V compiler's tree that resolves one call (`parse_events`'s `str()` is `rune.str`) and changes no other edge.

An `if` or `match` expression's value was its first branch's value alone (`last_value` of the first block). A first branch that names no type, such as an interpolated string or a nested `if` with none, left the value untyped, though V requires the branches to share one type, so the value is the first branch that has a type (`if_expr` and `match_stmt` in backend_v.v). On the V compiler's tree that resolves four calls, all on string values: `display_host.contains` in `listen_host_display`, `name.contains` in `fn_text`, `constraint.bytes` in `check_inline_asm_intel_ios`, and `text.clone` in `drain_inbox`. A fifth, `name` in `check_lambda_expr`, now resolves to a `Type.name` edge the same caller already has, and the resolver keeps one edge for it.

A map literal was typed only when each of its keys and values stated its type in the text, so one variable value, or one empty `[]`, left the whole map untyped, and the calls on its values and keys went unresolved. V gives every entry the type the map has, so the map is the first key's type over the first value's, where the value is the first that has a recipe or states a type (`map_entries_recipe`, in backend_v.v, read by the `mapof:` step in infer.v). A number is left out of that choice, since an untyped number takes the type of the entries beside it. A negative number (`-1`) has the type of its literal (`literal_type`). On the V compiler's tree that resolves eight calls more, on maps and arrays: `keys`, `values` and `clone` on `const` map literals in `examples/gg` and `vlib/strings/lorem`, and `index` on the keys of one of them. Seven more merge into an identical edge of the same caller.

A call V generates is not a call into the program, so it is not unresolved. V generates `T.from(x)` and `T.from_string(s)` for every enum `T` (vlib/v/types/checker_tail.v), and `T.zero()` for a `@[flag]` enum. A call of one of them to an enum `T` in the caller's module, or in the module its qualifier names (`generated_enum_mod`, November 2026), when `T` declares no method of that name, is marked undeclared (`resolve_edges`, in graphify.v). The check looks for the static method's id, `<mod>.T__static__from_string`, so a declared `from` or `from_string` is never taken for V's (before November 2026 it looked for `<mod>.T.from_string`, an id no static method has, and never matched). The `__addr` intrinsic and the `__v3_` forms (`__v3_isreftype`) are lowered by V's compiler or by V3 itself, so no edge is kept for them (`record_call`, in backend_v.v). On the V compiler's tree that marks 22 calls undeclared and removes 8 edges that were not calls. The runtime helpers `__malloc`, `bare_*` and `sys_write` are not generated by the compiler: the bare builtin declares them in V source, so they stay unresolved. The `g_arena_*` hooks are function-valued globals, and since November 2026 a call of one links to the global. `T.type_name` and `T.new` on an alias or a generic owner are left unresolved as well, since V's rules for them don't reduce to a name. The `zero()` case also needs a `@[flag]` enum, as the caller's file sees it (see the flag paragraph below).

V's runtime helpers are calls into the runtime, not into the program. The bare builtin declares `__malloc`, `bare_print`, `bare_eprint`, `bare_panic`, `bare_backtrace` and `sys_write` in its own source (vlib/builtin/*/libc_impl.v), which the default build does not compile, and the arena builtin declares the `g_arena_*` hooks as function-valued globals it calls through (arena_d_builtin_arena.c.v). The graph leaves each call unresolved, since the names are declared more than once or only in a build it does not read (the `g_arena_*` hooks link to their globals since November 2026, as a global holding a function is called as a constant is, so the rule no longer applies to them on the V tree). A call of one of these names that no declaration in the program resolves is marked undeclared (`runtime_helpers`, in graphify.v), after every other rule has had its chance, so a program declaration of the same name still resolves to it. On the V compiler's tree that marks 26 calls undeclared. A bare cast of a type alias, such as `uintptr_t(x)`, is a conversion to that alias, not a call, so it resolves to the alias when the alias is in scope (`alias_conversion` and `type_in_scope`, in graphify.v). A same-directory alias counts for a `module main` file when the directory has no `fn main`, since `v test` builds such a directory together, and an alias in a directory with several mains does not. On the V compiler's tree that resolves two casts in `translated_alias_casts`. Other C type names, which are not aliases, are still not covered.

A `@[flag]` enum is recorded as one. `is_flag_enum` (backend_v.v) reads the attribute lines above the declaration, and the signature carries it (`@[flag] pub enum Show`). The `zero()` check (`resolve_edges`, in graphify.v) marks a call undeclared only when the enum the caller's file sees is a flag enum: that file's own declaration first, else every enum of that name in the module, since two `_test.v` files can each declare one. On the V compiler's tree no edge changes. The eight `zero()` calls already name flag enums, and the 41 enums that carry the attribute are the 41 the source declares; the other 23 `@[flag]` lines in the tree are inside test fixture strings, not declarations.

A generic call's type argument can be a generic struct, as in `json.decode[AnyStruct[json.Any]](s)`. `type_arg` (backend_v.v) named only a plain name, a primitive, or a map or array literal, so the argument came through empty and the result's `T` stayed unknown. A field of that result, `.val`, then had no type, and `.int()` on it linked by name alone. That worked only while one `int` method was visible, so it broke once `vlib/builtin`'s `string.int` came into view. The argument is now named by its base and its own arguments, `AnyStruct[vlib.json2.Any]`, as the rest of the recipe names types, and the field's `T` takes `json.Any` (`owner_args`, in infer.v). On the V compiler's tree that resolves two `int()` calls in `vlib/json2/tests` to `Any.int` (inferred), and one `unix()` on `StructType[time.Time]` merges into the edge its caller already had to `time.Time.unix`. Unresolved calls go 416 → 413, and no resolved edge is removed.

A method a module declares on an array or map type is found from a file that names the type through an import. `method_on` (infer.v) tried only the builtin `array` and `map` methods on such a receiver, so toml's `value` on `map[string]Any`, `as_strings` on `[]Any` and `to_toml` never matched a receiver written `map[string]toml.Any`. `owner_matches` compares the declared owner with the written one token by token: each name must be the declared one, written from its own module or through an import that reaches that module, as the resolver matches imports (`import_reaches`). The exact-text match still goes first, so a generic `[]T` is unchanged. A candidate must also be in a module the file can name (its own, builtin, or imported), so the JS backend's `[]string.sort` does not stand in for the builtin one. On the V compiler's tree that resolves 12 calls. Sixteen `str()` calls, labelled undeclared, now go to the json2 `[]Any` and `map[string]Any` declarations they name. Left alone: an owner with a generic element (`[]T`, `map[K]V`), which the generic receivers already cover.

A `.map(...)` with no stated result gave its receiver builtin's `array` (`array.map` returns `array`), which no `[]string` owner matches, so a method the element type decides was lost. `follow_steps` (infer.v) now gives the result the type `[]`, an array of an element the graph doesn't know. `join` is then the one method V declares on a `[]string` alone, so `method_on` takes `[]string.join` for it (`string_array_methods`). The rule is limited to `join` on purpose: V generates `str()` for every array, so a builtin `[]string.str` says nothing about the receiver, and a rule over all names re-pointed `str` and a fixed-array `string` to the wrong declarations. On the V compiler's tree that resolves nine `join` calls, and two more on `string` (a `trim` and a `contains` after the `join`, now typed by its result). Two calls that linked to `net/http`'s `Header.join` by name are on a `[]string` and go to `[]string.join`. Left alone: a `.map(...)` followed by a method on the element (`trim`, `to_lower`), which needs the closure's own type. A `.map(it.m())` is typed since #74 (`mapit:`, in the veb paragraph below).

Builtin declares `repeat` as returning an untyped `array`, as it does `map`, but a repeat keeps its elements: the result of `xs.repeat(n)` has `xs`'s own type. `follow_steps` (infer.v) gives it that type, so an element of it (`values.repeat(3)[0].change()`) and a method on it (`bs.repeat(2).hex()`) are found. Unlike `map`, the element type is known here, so the result is typed, not `[]`. On the V compiler's tree that resolves five calls: three new edges (`change` and `get_value` on a repeated interface value, `bytes` on a repeated string) and two `hex` calls on a repeated `[]u8`, which merge into `[]u8.hex` edges their functions already had.

A call through the name of the module the file is in (`semver.from(s)` inside `module semver`) was read as a method on a global of that name. `callee` (backend_v.v) now reads it as the module's own function, unless a local or a variable of the same name shadows it, the same way it reads a call through an import. On the V compiler's tree that resolves four `semver.from` calls, and a same-module call `same_module_type_name_fn.i64()` now goes to that module's `i64` instead of the builtin `string.i64` it had been linked to by name. The three `satisfies` calls on the result of `semver.from(...)` (a `Version`, whose `satisfies` is declared) stayed unresolved after that. The receiver's recipe named the callee by its module id (`c:vlib.semver.from`), and `resolve_qualified_callee` matched a prefix only against the module name as written (`semver`), so `call_result` found no `from` and the receiver had no type. A small fixture resolved only because its module had no other `satisfies`, so the name alone picked the method; the real `vlib/semver` also has `Range.satisfies`, `ComparatorSet.satisfies` and `Comparator.satisfies`. A prefix that is the file's module id now counts as its own module, and `test_a_method_on_a_module_call_result_is_typed_through_the_module_name` adds a second `satisfies` to the module, which fails without the fix. On the V compiler's tree at `c6bb06f5` unresolved calls go 381 → 378: the three `satisfies` edges go to `vlib.semver.Version.satisfies`, and no other edge changes.

**Range loop variables (October 2026).** A `for c in a .. b` loop variable was
typed `int` whatever its bounds. It now takes the type of the first bound that
states one (`range_recipe`, in backend_v.v): `u8(0) .. 255` loops over u8, and
`0 .. n` over n's type. On the V compiler's vlib tree, 3 `int.str` links are
replaced by the `str` methods of the types they loop over (`u32`, `u64`, `i64`,
`i32`), and `c.ascii_str().hex()` in `builtin/string_test.v` resolves. Unresolved
calls: 355 to 354.

What remains, measured on the vlib extract (October 2026, 272,668 calls): 354
calls are unresolved, and 3,013 bare-name calls are already undeclared (function
values, runtime helpers, `wait()` on a thread, and the rest of the rules above).
The cases checked are method calls on values of a type parameter, which the
generic receivers paragraph leaves unresolved (`work D` in `crypto/hmac`, and
`digest := h()` where `h fn () H` in `crypto/hkdf`; both resolved since, under
Function-typed parameters below), and JS declarations
(`JS.Array.prototype.constructor()`). A multi-line chain is not the cause: 2 of
the 3,368 bare-name calls sit on a continuation line of one. A string literal
receiver is typed and resolves (`'Hello World!'.hex()`).

JS host calls (October 2026). A `fn JS.name` binding is deliberately not a symbol
(`extract_fn` skips it), so a call into the JS host has no declaration to
resolve to, and it is `external`, the class `JS.parseInt` already had. Two shapes
were unresolved, or linked to a same-named V function, and are external now. A
static member of a binding, `JS.Promise.race(p)` or `JS.Math.abs(x)`, keeps its full
path as its callee (`js_path`, in backend_v.v). A method on a receiver typed by a
binding, `p.promise.then()` on a `JS.Promise`, resolves to the method of that type
when the program declares one, a V wrapper or the binding's own member, with
embedded types followed. Otherwise it is `JS.Promise.then`, which is not linked by
name to some other type's `then` (`same_type_method`, in infer.v). On the vlang
tree unresolved calls go 329 to 309, and external calls 32 to 66. Of the calls that
were resolved and now are host calls, 18 were links to a same-named V function
(`JS.Math.round` to `vlib.math.round`) or to an unrelated type's method
(`JS.Math.ceil` to `wasm.Function.ceil`). The `string` helpers' `s.str.slice` and
`s.str.split` now reach the binding's `String` members, which is where they go. Three JS builtin calls
stay unresolved: `reduce` on `[]int`, whose `array.reduce` is declared in module
`vlib.builtin.js`, which the array fallback does not look in; `push` on the result of
`JS.Array.prototype.constructor()`, which has no type; and `concat` on a `js'...'`
string literal, which is not typed as a JS string.

Function-typed parameters (October 2026). A parameter `h fn () D` of a generic function
takes D from the function its argument names: a function-typed variable, or a function named
as a value. A function named as a value is found by its id: `sha1.new`, recorded as
`g:crypto.sha1.new`, is matched with the vlib prefix an import path leaves out
(`import_names`), and a function of the caller's module is found by its own module
(`fn_value_type`, in generics.v). A method on a field of a generic struct instance,
`m.work.block_size()` on an `m` that is a `Hmac[D]`, names that instance too, through the
field's owner, the prefix of the recipe (`expand_type_param_calls`). On the vlang tree the
hkdf and hmac calls resolve: unresolved calls go from 309 to 297, 18 links are added, and
none is lost. The instances are the ones the extraction can see. `new_digest` in
`prekeyed_hmac` is a local `if` over function values, which has no recipe, so
`Hmac[D].reset` links to sha1's `copy_from` only, not to sha224's or sha256's. Not examined:
the `test_digest_implements_hash` calls in the crypto tests (`free`, `size`). veb was examined
later (below).

Fields of a type parameter, and explicit type arguments (October 2026). A method on a field
of a type parameter, `ctx.req.header.get()` on a `ctx T`, takes that field of each instance of
T: the recipe `t:T | f:req | f:header` is walked from each instance in place of T, in the file
the instance is written in (`path_method_ids`, in generics.v). A generic function called with
explicit type arguments, `decode_gzip[Context]()`, names the instances of its type parameters
in order. The call records them as a site of their own, `ta:` (`type_arg_site`, in
backend_v.v), and each is an instance in the caller's module. An instance's name is written
with its module (`vlib.veb.tests.Context`), and the walk drops the module, since the instance's
own file gives the name its scope (`path_method_ids`). On the vlang tree unresolved calls go
from 297 to 284, 21 links are added, and none is lost.

A tuple from an `if` or `match` (`compressed, ext := match n { ... c, '.zst' }`) gave each
name the first value's recipe with `#i` after it, and that value's `c` is declared inside its
branch, so no name got a type. Now each name takes the first branch's own value for its
position, read after the branch's `:=` names are declared (`tuple_recipes` and `branch_values`,
in backend_v.v). On the vlang tree unresolved calls go from 288 to 283: `bytestr` in
serve_compressed_static and send_compressed_response, `lock` and `unlock` in
channel_select_priv, and `bytes` in parse_memory_limit. The links are the methods of the
types those values have, and no call changes its target.

The nine veb calls left unresolved after that all resolve now (October 2026, #74 to #77).
`trim` and `to_lower` in parse_form_from_request follow a `.map(it.trim_left(' \t'))`, whose
recipe now carries the method called on `it` (`mapit:`), so the array's element type is that
method's return type. The two `clone` calls, in check_duplicate_routes_in_controllers and
run_new, sit under `$if T is ControllerInterface`, which retyped T to the interface and lost
the instance path. The check now keeps both (`ctp:T:X`), and resolve_edges settles it to the
parameter's instances when X is an interface (`comptime_recipe`). The four `app.$(field.name)`
calls in veb/middleware.v are pinned to the field that `$if field.name == 'Middleware'` names
(`comptime_name_pin`), and an argument narrowed by `$if A is I` passes its instance on to the
callee (`comptime_sites`). `set` in the closure of Throttle.acquire reads the instance
`ThrottleContext` in the test file that declares it, not in throttle.v, which can't see it
(`declared_file`). On vlang `4413ab4aaa` 271 calls are unresolved.

**Type references (October 2026).** On vlang `4413ab4aaa` 808 type references were
unresolved, besides the 47,959 to primitives, and most were not ambiguous names. A `C.` or
`JS.` type lost its qualifier: `C.Window` was recorded as `Window` and `JS.Number` as
`Number`, so it was matched by name against V types: it took a V struct `Cursor` for
`C.Cursor` when that was the only `Cursor`, and the 346 references in vlib/js/dom to
`JS.Number`, `JS.String`, `JS.Boolean`, `JS.Any` and `JS.Array` stayed ambiguous among
same-named V types, although vlib/builtin/js declares each one (`pub interface JS.Number`). `type_ref`
(backend_v.v) now keeps the qualifier, and a JS declaration keeps its `JS.` on its signature,
as a C struct keeps `C.`. `host_type_ref` (graphify.v) then names only C or JS
declarations: the nearest ones, in the referencing file, its module, or a module it can see,
then (since November 2026) in the modules those modules import, and theirs in turn, one
depth at a time (builtin's own imports count as one step away, like the imports of a module
the file imports), the nearest depth that declares it winning, then the program's one.
Not covered: an import reaches every module whose id ends in its path (`import_reaches`, as for
the modules a file sees), so `import alpha` also takes in the imports of an unrelated
`other.alpha`, and a C type one of those declares wins over the one the program reaches a depth
further, where graphify `1a0e5fb` left the reference undeclared. On the vlang tree of December
2026 no C or JS reference changes target this way. A bare name is a V type,
so a C or JS declaration is no longer a candidate for it: the bare `Window` in
`sokol/sapp/sapp_linux.c.v` had been ambiguous with `type C.Window`. A C or JS type that
nothing in the program declares is marked undeclared and counted as external. When the
nearest scope that declares it holds several, the reference is linked to each, as each
describes the one C type: `C.timespec` is declared by os, sync and time, which fasthttp all
imports. V3 picks one of them (time's from fasthttp and picoev, but os's `C.timeval` from net),
and the graph does not try to tell which. One declared by several modules, none of which the
referencing code sees, is undeclared too: `C.XEvent` in x.x11, which clipboard.x11, sokol.sapp,
x.multiwindow and a compiler test declare (on the vlang tree of November 2026, the 4 references from
the bindings x.x11 shares with those modules, `C.XNextEvent` and three more, stay undeclared,
while each declaring module's own references link its own declaration). One declared once in the program is still that one,
seen or not. A module sees a C type through the imports of any of its files, its tests apart,
as the type is the program's; a `module main` directory of separate programs is no module
here, and one with no `fn main`, which `v test` builds together, is one. (Type inference wants one type, so `c_struct` in infer.v still takes the nearest one
with `nearest_type`, and none on a tie.)
A C or JS declaration in a test file counts only for that test file (November 2026), as a
V type's does (`test_private`, in `type_in_scope`): a non-test file whose module declares a
C type only in a `_test.v` or `_test.c.v` file now looks further, in the modules it imports,
and is undeclared when none of them declares it, where before it linked the test file's
declaration, which its build never compiles.
`u128` and `i128`, V3's 128-bit integers, are counted as primitives.

**Types named in bodies (November 2026).** A `references` edge came only from a signature,
a field, a global or an alias, so a type named only in a body was referenced by no one: on
vlang `846d7185`, 13 edges from 7 files went to `net.http.Server`, which 44 files name
(comments included), and `&http.Server{}` in `vlib/mcp` was none of them. The body walk now
records each type a body names as a reference from its declaration, with the lines it is
named on (`body_type_refs` and `add_body_ref`, in backend_v.v): a struct literal and its
`...` update, an array or map literal of a written type, a cast, `as`, `is` and a
compile-time `$if x is T` or `!is T`, `sizeof`, `typeof` and `__offsetof`, a function literal's
parameter and return types, a match branch's types, and a generic call's type arguments.
A name counts when it is written as a type: with a capital, as a primitive (`int`, `char`,
`thread`, `none`) or as a C or JS type. A type the signature names keeps the signature's
edge, which has no lines. A constant's and a global's value is walked as the declaration's
own, and a global's written type and its value are one edge, the type's. A field's default
value is the field's own, apart from the struct's reference to the field's type. The edge
resolves as a signature's does. A vlib file's body and initializer references are dropped
with its calls, and a module from VMODULES keeps them. On vlang `846d7185`: references
161,210 → 230,895 (84,736 of them to primitives, 56,720 before), unresolved 6 → 15, calls
unchanged; 65 edges from 22 files go to `net.http.Server`. Checked against V3
(`sample-accuracy.vsh -kind missing-references`, seed 20261110), of the places a body
writes a capitalized name that V3 resolves to a type of the graph, 643 of 710 have an edge
from their declaration to it (90.56%), against 114 of 710 (16.06%) before; with `-kind
references`, 968 of the 971 sampled inferred reference edges that V3 answered are its
(99.69%): in two V3 answers a JS-backend file as the C build, and in the third it answers
`&C.xdg_toplevel(x)` as the struct field of that name on the line. An earlier sample, of
the graph before `$if x !is T` was read, had 954 of 957: two linking each module's
`C.fd_set` or `C.timeval` beside the one V3 picks, as the nearest-declaration rule above
does, and one JS-backend file.

**A type before a field, and type arguments (November 2026).** `Color.red`, `Foo.new()`
and `mod.Color.red`, which the parser writes as a field of a name as it writes a module's
function or a variable's field, were not read (66 of the 67 places missing above). V's
checker rejects a variable, a constant, a parameter, a global and a function named with a
capital, and a module alias may have one (`import os as Os`, checked with `v -check`), so a
capital before `.` is now a type (the selector case of `body_type_refs`), apart from the
foreign prefixes `C.`, `JS.` and `WASM.` (`WASM.fd_write()` in vlib/builtin/wasm), a type
parameter, and a module the file imports under that alias; after a module alias, a
capital name is that module's type, and `Foo[int].new()` and `mod.Foo[int].new()` name
Foo and its arguments. A
type's generic arguments and a map's key, `Bar[Foo]` and `map[Foo]int`, are types it names
too, in a signature as in a body (`generic_type_args`, beside `strip_generic_args`): only
what is written as a type counts, so a fixed array's size after a map (`map[string][3]int`)
and an old field attribute V3 leaves in the type text (`id int [primary]` reads
`int[primary]`) are none. A `$for x in Todo.fields` names Todo, and an ORM query names the
type after `from`, `into`, `table` or `update`, on its own line. A pointer type argument,
`f[&Foo]()`, was already read, in a body and in a signature. On vlang `eeee53a268`:
references 230,941 → 242,512 (85,997 to primitives, 84,758 before), unresolved 15 → 18,
calls unchanged; of the places a body writes a capitalized name that V3 resolves to a type
of the graph, 722 of 722 are linked (vlang `0409a631a7`), and 959 of 960 sampled inferred
reference edges are V3's (the other links a `C.` function's type in one module beside the
one V3 picks, as above). The 3 new unresolved references: `const a = Foo.a` in a test file
whose id another test file's `const a` shares; `zmod_foo.Foo` from a test project whose
module name is not its folder's; and `promise.Promise[JS.Response, String]` in vlib/js,
where `String` is written but declared nowhere. On native-backend, unresolved references
343 → 351: test modules the old copy's imports don't find (`geometry.Shape`), and
`gg.KeyCode` from `examples/breakout`, whose `import gg` finds the sibling folder
`examples/gg` there (its calls and signature references go there too, `gg.window_size()` and
`gg.Context`).

Not read, and so not linked: a type named in lower case, as `@[translated]` and
`@[generated]` modules name theirs (`_ty_point{}`, `token(0)`), which a call resolves as a
type, and whose generic arguments are then not read either; a function type's
parameters written as a generic argument, `Bar[fn (Foo) Color]{}`, of which only the
return type, `Color`, is read; a struct declared in a
function, which is no symbol (V3 names it `Tick@local@App_x2e_work`); the literal
`$embed_file()` makes, of
`embed_file.EmbedFileData`, which the file doesn't name; a `$if` condition other than
`x is T` or `x !is T`; and the build a reference is made in (`Edge.build`, which a call records). An
anonymous struct's literal is on its statement's line, as V3 places it elsewhere. The 9
new unresolved references are 4 in checker tests meant to fail, 3 in constants whose id
is declared in two test files of a directory, so the site of one is not found (as for
their calls), and 2 to a `TestVector` that only `blake2b_test.v` and `blake2s_test.v`
declare.

**Copies of V in one tree (November 2026).** A tree holding two checkouts of V, such as
S:/vProjects/native-backend's `native/` and `spydr06/`, has the same modules twice. A type
reference took a type declared once in the program wherever it was, so `i32(x)` in
`native/` linked the `type i32 = int` only `spydr06/`'s builtin declares (225 signature
references on master, 173 more from bodies), and a type both copies declare was a tie
between them, left unresolved. A copy is now the folder whose `vlib/builtin` holds a file
(`copy_roots`, in graphify.v), and a type reference from code in one copy takes no
declaration in another (`in_copy_of`, in `resolve_type_ref` and `host_type_ref`); a tree
with one copy, the V tree itself or a project using vlib, has none. On native-backend:
unresolved references 12,366 → 343 with body references (14,424 without the copy rule),
and 76 calls move from unresolved to inferred, as type inference resolves through the
same function. No reference goes from one copy to a type of the other, but for 7: those
`spydr06/` makes to Windows C types only `native/` declares (`type C.HWND = voidptr`) are
undeclared, and keep the name `C.HWND`, which is also that declaration's id, as a C type's
is the program's; a reader looking the name up finds `native/`'s. The vlang tree doesn't
change. Not covered: a reference from a declaration whose id several declarations share
has no known site, so it takes no copy; and calls keep their own resolution, which does
not read copies.

The 46 references to `string` itself that stayed unresolved had four causes. A type declared
once per platform (`gg.Config` in gg.c.v and gg.js.v) had no site, since only a function or
method got its per-file site back, so its references had no locality to pick builtin's
`string` by. A type now gets one too, and so does an id whose copies are all in one file (a
function in each branch of a top-level `$if` in a test). `import wasm` reached
vlib/builtin/wasm by its last segment as well as vlib/wasm, so the wasm builtin's `string`
competed with builtin's. A bare type name is now the caller's module's, or else builtin's,
before imports are looked at (`type_in_scope`). A global that shares its id with colliding
functions (`__global value` in a test) kept its id but had its edges renamed to an `id@file`
that named nothing. Only a renamed declaration's edges move now (`disambiguate_ids`).

On the same tree unresolved references go from 808 to 104: 635 more resolve, 36 are
external, and 35 more are primitives. No reference changes its target. Eleven lose one:
the ten typed arrays' `every(JS.EveryFn)` in vlib/builtin/js, which name the V alias `EveryFn`
through `JS.` (V3 keeps `C.` and `JS.` names in their own namespace, so they are external
now), and `&SSL` in net/openssl's `openssl_openbsd.c.v`, where only `struct C.SSL` is
declared. Calls are unchanged.

The 104 left come down to 18 (October 2026, same tree):

- An anonymous `struct { ... }` or `union { ... }` is named by V3 after its file and a
  counter that starts again in each file (`register_anonymous_aggregate_type`, in
  vlib/v/parser), so `_VAnonStruct1` was a different struct in each of 21 files, and a
  reference to it named no declaration. The declaration that writes one now references the
  types of its fields instead, nested ones included (`add_type_ref`, in backend_v.v):
  `cli.Command` references `cli.Defaults` and `cli.CommandFlag` through its anonymous
  `defaults` field, which nothing recorded before. 32 references go and 27 are added, 19 of
  them to primitives.
- A named variant, `type Expr = IntLit(int) | Void`, is a struct V3 declares for the sum
  type, `Expr@variant@IntLit { payload int }`. `@` can't be written in a source name
  (`named_variant_marker`, in vlib/v/flat), and elsewhere the variant is written
  `Expr.IntLit`, never by its name alone. The reference kept only `IntLit`, which nothing
  declares, or named another type of that name. `base_name` and `type_text` now read the
  struct's name whole, so the sum type references each variant's struct, and the struct
  references its payload's type. 33 resolve, and 4 that went to a wrong type are corrected:
  `Void` had gone to the alias `type Void = int` beside it, `Ref` to a `type Ref` in another
  program, and `Nil` to the checker's `v.types.Nil`.
- A C struct had the id of a V type of its name, `<module>.name`, so `type Size = C.Size`
  beside `struct C.Size` was one id for two declarations, which a test program couldn't
  address, and the alias referenced itself. Nine ids were shared this way on the tree,
  `vlib.builtin.IError` (the interface and `struct C.IError`) and `vlib.os.stat` (the
  function and `struct C.stat`) among them. A C struct's id is now `<module>.C.name`, as its
  methods' ids already were (`extract_struct`), and `find_type` (infer.v) takes a name
  qualified `C` only for a C declaration, as resolve_type_ref does. The 602 C structs and
  their fields change id, and the 329 edges that went to a shared id now go to the
  declaration they name: 216 references to `IError` go to the interface and 60 calls to
  `os.stat` go to the function. An id whose copies are all of one kind in one file of a
  program, one per branch of a top-level `$if`, is addressable now (`resolve_edges`), which
  also resolves the three `ret()` calls in the comptime_if_top tests: unresolved calls go
  from 271 to 268. 13 references resolve. A generic struct instance in a field of a struct
  whose id is told apart by file took its module from that id up to the last dot, which is
  in the file name (`struct_module`, in generics.v); that changes nothing on the tree.
- A variadic `...JS.Any` left its dots on the qualifier, so it was read as the bare `Any`
  and could go to `json2.Any` (`type_ref`). 7 resolve.
- A `module main` directory with no `fn main` is one program for type references too, as it
  already was for alias conversions, since `v test` builds such a directory together
  (`type_in_scope`): `Country` in vlib/v/tests/generic_calls resolves. With it, 15 `string`
  references in vlib/builtin/js's own `*_test.js.v` files go to the JS builtin's `string`,
  which their module declares, as the module's other files' references already do.

No reference or call loses its target. What remains is 18 references. Ten are C types that
several modules declare and the referencing file can't choose between (`C.timespec`,
`C.timeval`, `C.XEvent`; since linked to each nearest declaration or counted external,
see the type references paragraph above). One is a type declared once per platform in one program
(`ToolCacheEntryDir` in cmd/v). Three name modules that are not in the tree (`js.promise`,
vdoc's `markdown`). One is a bare `SSL` where only `struct C.SSL` is declared, and three are
the checker's unknown-type fixture. A JS binding type still shares the id of a V type of its
name in two places (`vlib.builtin.js.Error`, `vlib.builtin.js.Promise`).

Comptime field selectors (measured October 2026): 11 of the 354 unresolved calls
go through a `$for` field, `x.$(field.name).m()`. Four are on a generic `A` in
`veb/middleware.v`, which resolve now (see the veb paragraph above), and seven are
in vlang's comptime test fixtures. Resolving the rest would give one
call an edge to the method of every field type that declares it. The
one-edge-per-call model does not express that, so they stay unresolved. Still
open: a receiver from a call with a computed argument.

**The rest of the unresolved calls outside tests (October 2026).** Of the 279
unresolved calls on the V tree (614db074f6), 83 were outside test code. Most were a
sum type's value read after a type check the walk didn't follow: a value built in a
branch, `clean := if t is Alias { t.base_type } else { t }`, or in a `match` on it;
a check on a field, `match x.base_type { Alias { x.base_type.base_type } ... }`;
`t !is Struct || t.f()`; and the code after `if t !is Struct { return }`, or in its
`else`. These now narrow as `if t is T { ... }` and `&&` did (`false_checks`,
`value_path`, `always_leaves` in backend_v.v). A recipe also follows:

- a field that every variant of a sum type has, `k.text` of `type Key = Bare | Quoted`
  (one that only some variants have, `str` of `string` in `int | string`, is not the
  sum type's);
- a call of a function-typed field, `p.conn_factory()`;
- a slice of a fixed array, `digest[..]`, as a `[]u8`;
- an element read through a pointer, `b.data[i]`;
- the value of an `rlock` block;
- a branch's own `:=` names when typing the branch's value;
- a struct literal with `...spread`;
- the variable of `$for a in T.attributes` (a `VAttribute`);
- a `@[flag]` enum's `T.zero()`;
- a const in another file of a `main` module that is one program, `cmd/tools/vpm`;
- a generic call's type argument in the caller's module, so `json.decode[[]Envelope](s)`
  in mcp gives mcp's `Envelope`.

Unresolved calls go from 279 to 225, and from 83 to 39 outside tests. Five more are
undeclared (a `@[flag]` enum's `has` and `set`). References are unchanged. In 27
functions a call changes target, each a correction checked against the source: in 23
it now goes to the narrowed type's own method (`Type.source_type_id` to
`Struct.source_type_id`, which V calls on a value narrowed to `Struct`, or
`IError.msg` to `CommandError.msg` after `err is CommandError`), and four had been name
matches (`msg[..n].bytestr()` on a `[4096]u8` had gone to
`http.Response.bytestr`, `c.client.close()` to `websocket.Server.close`). Ten edges
merge with an edge of the same function that now has the same target. Of the 39 left, 26 are calls on a type parameter that no
instance in the tree decides, 6 are in modules outside the tree (vdoc's `markdown`,
the JS prelude's `stats_import`), 3 are JS-only, and 4 are single cases: a const
holding a function, `ctx` in a veb example that never declares it, an untyped
array literal, and json2's `T{}.clear()`.

**Calls on any field in a field loop (October 2026).** Inside `$for field in T.fields`,
`x.$(field.name).str()` is another field's `str()` on each iteration, so no one target
is right. Unless a `$if field.typ is X` or `$if field.name == 'x'` fixes the field,
and when x is of the type the loop walks (`T` of `$for field in T.fields`), the
receiver's recipe now ends in an any-field step (`fa:`, `field_any_step` in
backend_v.v) carrying what the enclosing `$if`s narrow the field to
(`comptime_kind_pin`): `field.is_struct`, `is_array`, `is_map`, `is_enum` and
`field.unaliased_typ is $kind` test the unaliased type, as V's FieldData does;
`field.typ is $kind` the type as declared; `field.is_option` the option; a leading `!`
negates. Each `$else` branch takes the negation, and the `$else` after a
`$if field.typ is X` or `$if field.name == 'x'` leaves out that type or field; the type
is compared whole, as V does, so an `&X`, `?X` or `[]X` field stays in the `$else`,
and a named type by its declaration on each side (a map or generic-instance field
declared in another module than the loop is undecided, and kept).
x may be any receiver whose recipe follows to the loop's type, such as an element of
an array of it.
`expand_type_param_calls` links the call to the method on every field type the
narrowings keep, one edge each with provenance `comptime`, and every platform copy of
that method, even where `method_on` sees the copies as several methods
(`field_any_ids` and `platform_copy_method` in generics.v). The fields are those of the instances of a
type parameter, under the call's comptime guards, as for a method on a type parameter,
or of the one type the recipe names. A primitive, array, map, channel or function type
is never a struct, enum, sum type or interface. Steps after the field are followed from
each field's type, so `k.str()` and `v.str()` in `for k, v in data.$(field.name)` reach
the key's and the value's `str()`. A call no field answers is resolved as before, on an
unknown receiver. On vlang `2586a70d02`: unresolved calls 221 to 213, 16 `comptime`
edges, and one `array.map` call keeps its target as `comptime` rather than `inferred`.
Not followed, and so resolved as before: a selector nested in another field loop's
selector, `value.$(field.name).$(sub.name)`; a field of a type parameter's field,
`val.inner.$(field.name)` on a `val T`; x of a type other than the loop's, which
includes x retyped by `$if T is X` around a loop over `T.fields`; a loop over a
qualified type, `$for field in a.S.fields`, whose type V3's parser leaves unnamed; and a
compound condition. A kind the declarations can't tell keeps the field. The comptime edges carry
no build of their own: a field type that is an alias declared once per build gets the
default build's method, as the generic expansion gives a type parameter's. A graph.json with `comptime` edges stores provenance 3, which a
graphify built before this change rejects when it loads the graph (x.json2 refuses an
enum value it doesn't know); a running MCP server of that build keeps serving the graph
it had until it restarts.

**Five causes of unresolved calls (November 2026).** Of the 220 unresolved calls on
vlang `aba4d07278`, five causes with a fix of their own:

- `import arrays` in vlib/v/tests named vlib/v/tests/arrays, a directory holding one
  test. A module needs a .v file other than a test (`has_v_sources`, in
  backend_common.v), so it is vlib's arrays (10 calls).
- V builds a `module main` test with the `module main` files of its directory
  (`expand_single_test_file_inputs` in V's driver), so a test in a directory with no
  `fn main` sees them (`sees_in_module`, in graphify.v, and `find_const`): `validate`
  in vlib/wasm/tests/common.v (9 calls). A file of another module in the directory,
  md5.v beside md5_test.v, stays unseen, as does another test (`b_test.c.v`). A const
  shares its id with every file of the directory declaring that name, so whether it
  is in a `module main` file is read from its own file. Not covered: a call that
  reaches a declaration through `platform_variants` (a function declared once per
  platform) picks the directory's copies by module alone, as it did before. A test with no `module` line is built alone
  by V, which the graph doesn't tell apart, so it sees them too.
- `T.from_string()` is V's for an enum T named through its module (`mod.MyEnum`):
  the module the qualifier names exactly, else the one it reaches, leaving out
  standalone programs, which no import names (`generated_enum_mod`, in graphify.v).
  A function named as a value is a function (`named_fn_type`, in infer.v), so
  `[a, b].index(b)` is an array's, and `to_fixed_size()` is a method V provides (7
  calls, 3 of them now linked to builtin's `array.index` and `array.contains`). Not
  done then, taken later (the selective-import item further down): `MyEnum.from_string()` under `import mod { MyEnum }`. The call is named bare,
  and qualifying it with the import breaks a static call of a module whose directory
  has another name (`import zmod_foo { Foo }`), so the graph would need each file's
  selective names kept beside the call.
- A call of a function an array or map holds, `h.list[i](x)`, is named by the field,
  and linked to it (`container_elem`, in infer.v), as a call through a function-typed
  field is. A deeper index, `h.named['a'][0](x)`, still names nothing: on a receiver
  the walk can't type, the field's name would reach name matching as a method call.
  A global whose type holds functions (`numberfns map[string]fn () int`, `&[]fn ()`),
  or that has no stated type, is called as a constant is, and so is a const typed as
  a container of functions (`const handlers = []fn () int{}`) (`holds_fns`, 7 calls). A global typed by a
  named function type (`__global on_tick Hook`) is not, as resolve_edges doesn't
  look the alias up. The arena hooks, `__global g_arena_alloc_hook fn (...)`, are
  such globals, so their 10 calls link to them instead of being undeclared.
- vlib/builtin's `max_int` gained `$if cross ? { portable_max_int() }`, so its
  branches' recipes differ. A branch only a command-line option selects (a `-d` flag,
  or an `option_terms` name such as `prod`, `test` or `js`) is not the default
  build's (`default_term`), and the value is the rest's (4 calls, plus one in veb
  that had linked to `Middleware[T].str`).

Unresolved calls go from 220 to 183 and undeclared from 4,716 to 4,710; no resolved
call is lost. One call changes target, from `options.named` in another test module to
the `Handlers.named` field it calls.

**Calls into V's bare builtin (November 2026).** The files in vlib/builtin/<os>_bare
say `module builtin`, but V's driver (vlib/v/driver/driver.v) adds them to builtin only
for some builds: under `-freestanding` the files of one directory, picked by target OS
or named with `-bare-builtin-dir`, that the target and defines select (its `*_d_vlibc.v`
files, which hold the `vlibc_*` functions, only with `-d vlibc` too), and under `-d vlibc`
alone just that OS directory's syscall and `*_d_vlibc.v` files
(`append_hosted_vlibc_files`). graphify names a module
by its directory, so each stays its own module (`vlib.builtin.macos_bare`, or
`builtin.macos_bare` in a graph whose root is vlib). A name one directory declares
resolves by its unique name already; one that several declare, `vlibc_read_file` in os,
was left unresolved. A plain call whose every candidate function is in a bare directory
now links to every directory's copy (`bare_builtin_call`): the call can't say which OS
it is built for, and the graph is the same on every OS, as for a per-platform function.
The rule runs beside `platform_variants`, so each copy keeps its own key and a repeat of
the call (the same function declared in another platform file) adds its lines and build
to every copy. A method of the name is no candidate, since a plain call names none, and
neither is a function only a test file declares, which the caller can't see
(`test_private`): a `_test.v` in a bare directory is its own program, and a test helper of
the name elsewhere doesn't stop the call. Not
linked: a name another module declares a function of too, even one the caller doesn't
see (a standalone program's), a caller inside a bare
directory (its build compiles no other), a runtime helper (undeclared), the receiver's
own method of that name, an alias conversion, and the call written
`builtin.vlibc_read_file(...)`, which no rule resolves through the module name
`builtin`. Every bare directory counts, `wasm_bare` too, which only
`-bare-builtin-dir` selects. On vlang `e999c32b44`: unresolved calls 183 to 178, the
five `vlibc_*` calls in os, each now 7 edges (35 in all); nothing else changed. Giving
these files the id `vlib.builtin` instead was ruled out: 30 of their function names
are also core builtin's (`println`, `panic`, `malloc`), which would turn those into
per-OS variants.

The value of such a call has the type its copies return, when they all return the same
one (`call_result`, in infer.v, as for a per-platform function's copies, `same_return`):
`mut data, e := vlibc_read_file(path)` in os.read_bytes makes `data` a `[]u8`, so its
`data.free()` is the array's `free`. Copies that return different types give no type, and
neither does a call resolve_edges links elsewhere: to the receiver's own method of the
name, or an alias the call converts to. The type is read in core builtin, the module the
files declare, so a type each directory declares for itself (`VlibcErrno`) names no one
OS's copy and stays untyped, where `e.code()` on it would otherwise go to one OS's. On
vlang `78869311b5`: unresolved calls 179 to 177, the `free` in os.read_bytes and in
os.read_file; nothing else changed.

**Five more causes, from a gap review (November 2026).** Of the vlib calls left
unresolved outside tests, these had a cause the recipes could settle:
- A method with type parameters of its own, `fn (e Encoder) encode_value[T](val T)` in
  json2, `pack[T]` in cbor, `number_int[T]` in i18n, `set_session_id[X]` in x.sessions,
  was never expanded: only a receiver's type parameters made a method generic, and only a
  free function's call recorded its argument recipes. A method call now keeps them too
  (`arg_sites`), including when two raw edges resolve to one method and merge (add_lines),
  and a method's own parameters (`own_params`, from its tparams) take their types from its
  call sites as a generic function's do, keyed by the method (`instance_key`); a
  receiver's still come from its receivers. The walk sees them as a generic function's
  (V3CallCtx.tparams), so `$if T is X` narrows a value of T in its block and guards the
  calls after it: json2's `val.to_json()` under `$if T.unaliased_typ is time.Time` reaches
  only `time.Time.to_json`. A field loop on one (`val.$(field.name)`) waits for those
  types too (`caller_tparams`, in infer_call). A call the expansion itself links,
  `t.put(Pen{})` on a `t T`, keeps its argument recipes, and while they give a method a
  type not known before the expansion is done again from the start with every type known
  (expand_type_param_calls), so a call an earlier pass linked, or resolved by name for
  want of an instance, takes the new ones too; on vlang one more pass, for 10 calls.
- `T.name` on a type parameter is a string, `T.typ`, `T.unaliased_typ` and `T.idx` ints
  and `T.indirections` a u8, as V's checker types them, beside `typeof(x).name` (`.selector`
  in recipe): `table_name.to_lower()` in orm.
- A method a module declares on a C struct, `fn (mut p C.sg_pipeline) free()`, is found
  through the alias that names the struct, `type Pipeline = C.sg_pipeline`: in the
  alias's file, then its module, then, as a C struct is one name for the program
  (c_struct), the one module that declares it (method_on): `pip.free()` in gg.
- builtin's `clone()` returns plain `map` (and an array's same-type methods `array`); on an
  alias of a map or array, `type OpenApiSchema = map[string]json2.Any`, the value keeps the
  alias, so an index into it and the element's methods are typed (follow_steps): veb's
  openapi schema.
- `if x := opt { x } else { ... }` used as a value has the type of what the option holds:
  the first branch sees the guard's `x`, and the rest `err` (`.if_expr` in recipe):
  `prepared_markused.release()` in v.driver.

On vlang `8636a8fe6c`: unresolved calls 177 to 149, 56 call edges added and 41 removed.
Six calls that resolved before now resolve elsewhere, each checked against the source and
each a correction: `expr_str.contains` in cleanc is string's, not
`DirectArrayAccessFns`'; two `convert[int]` calls on a C struct are the C struct's method,
not an alias's; field-loop `?.str()` calls reach the fields' own types; openapi's `.str()`
on a `json2.Any` is Any's, not `veb.Middleware[T]`'s; and cbor's `val.bytes()` under
`$if T is string` is the string's, not `Packer.bytes`. Two `v.type_name()` calls in redis's
`hgetall`, unresolved on master too, now show as such: their edges carry the `$if T is`
guards they are under, so they no longer share a key with the undeclared `type_name()`
edge they were hidden in. resolve_edges takes about 2.5 s longer on vlang (median of three
runs, 5.3 s to 7.8 s, timed in the process), for the method calls' argument recipes, the
calls the guards now split, and the extra expansion pass (0.6 s).

**Generic results, test-only instances, implicit `ctx` (November 2026).** Four causes
that were left here before:

- A generic free function's result takes the type of its own call's argument:
  `rand.element(app.commands)` is a `Command`. Each call site in `arg_sites` starts with
  `at:` and its callee's offset, and a `:=` that binds the call's result, through `or {}`,
  `!` or parentheses, records the same offset (`bound_recipe`), so calls merged into one
  edge keep their own arguments (`arg_result`). An untyped number gives `T` only if nothing
  else does, and a chain of such results is followed 8 levels deep (`arg_depth`).
- A generic function in a non-test file that a `_test.v` file instantiates finds the
  methods the test's type has: migration's `db.execute` reaches `FakeDB.execute`
  (`instance_scope`). A caller in a test file keeps its own file.
- A veb route method's implicit `ctx` follows V's checker: a method returning `veb.Result`,
  on a receiver other than `Context`, with no `Context` parameter, has its module's
  `Context` (`implicit_veb_ctx`). A parameter of a type that embeds `veb.Context` isn't
  detected, and one file can't see whether its module declares a `Context`.
- A positive comptime check that no instance meets stands in for one, as the walk does for
  `$if T is X`: `drop_owned`'s `free` under `T.unaliased_typ is string` and `is $map` is
  string's and map's (`guarded_instances`). A bare name from a selective import isn't read.

On vlang `05e4963855`: unresolved calls 153 to 141, 29 call edges added and 12 removed, each
removed one an unresolved name; peak memory within noise of master's.

Not typed by an argument: a result used directly (`id(x).run()`), nested (`id(id(x))`) or as
an `if` or `match` value, a method's own type parameter, a result around a parameter (`[]T`),
and a parameter such as `fn () T`.

Still unresolved, looked at and left: a generic struct instantiated from another module,
`codec.Store[codec.Paper]{}` in app, gives its methods no instance: the owner is keyed
as written (`codec.Store`), not by its module's id. A call on the result of its method is
typed, on master too, and a test now holds that. At `4640b0a` the instance is found: a
fixture of this shape links `codec.Store[T].fold_item` to `codec.Paper.fold` and not to a
second module type's `fold`.

**What V provides, and more receivers typed (November 2026).** The commonest names left were
`str`, `contains`, `keys`, `type_name` and `clone`, nearly all on a receiver the graph could
not type or a method V writes:

- A map literal whose entries state no type (`{ key: 1 }`, `{ Enum.a.str(): 'x' }`) is builtin's
  `map`, with no key or value type to give a loop, and its `keys()` an array of an element not
  known. `{ ...base }` has the type of `base`, and a nested literal like that gives way to a later
  entry that states a type. A `match` branch on `map[K]V` narrows to it, as one on `[]T` did.
- `value := <-ch` in a `select` has the channel's element type, and `select` as a value is a bool.
- `$for method in T.methods` is a `FunctionData`, `.params` a `FunctionParam`, `.values` an
  `EnumData` and `.variants` a `VariantData`, as `.fields` and `.attributes` were
  (`comptime_for_types`). `$if attr is Custom` in an attribute loop makes `attr` a Custom. `x is v`
  and `$if x is v` on a variants loop's variable narrow nothing.
- `$if v is $map` or `$array` is a fallback (`comptime_kind_var`): a method the variable's own type
  doesn't answer is builtin's for that kind, as `v.clone()` is in maps.v's `merge`. A type it has
  stays first, so an alias of a map has its own methods and a `[]Foo` its elements. A variable
  typed `T` has no fallback, since its instances answer. A value of an element typed `T`
  (`for _, v in m`) whose instance is an alias with its own method of that name takes builtin's.
- `xs.map(it.name.first)` on an array is an array of that field (`mapf:`, `it_fields`), or of an
  element not known when the field can't be read. A method named `map` on another type keeps its
  declared result.
- A call of a function literal has its written result: `f := fn () T { ... }` then `f()`, and
  `$tmpl(...).x()`, which the parser lowers to such a call. `fn_return` reads what follows the
  parameter list, so `fn () fn () T` returns a function and `fn () (int, T)` two values.
- `a, b := rlock s { x, y }` gives each name its own value, and `rlock s { s.pair() }` its result's.
  `index` in an array's `init:` is an int, whatever variable has that name, and only there.
- `str()` is V's on a channel and on a type with a data field named `str`, and also on a C struct.
- A method on a type parameter that no known instance declares is undeclared when V writes it for
  every instance, as `no_method` reads each (`written_for_all`), and no call site gave the
  parameter a type this can't read (`opaque`, `collect_call_sites`): `id(x)` as an argument, or a
  parameter such as `map[K]V`, leaves it unresolved, since the type may declare one. A function
  with no known instance stays unresolved too. Only call sites of a generic function or a method's
  own parameter are tracked as opaque: a generic struct's parameter is taken from its known
  instances alone, and a function value (`h := g[Foo]`) is no call site. `type_idx` and `type_name`
  have a rule of their own, below.

Compiled programs settle the rule for a narrowed value: `x.str()` on a sum type that declares
`str` calls the variant's own or the one V writes, and never the sum type's, while any other
method falls back to it. So `str` no longer takes that fallback (`infer_call`).

On vlang `f7e5a403ff`: unresolved calls 141 to 87, with none newly unresolved. Three edges to a
declared `str` went, each one wrong: `index.str()` in an `init:` was `Answer.str` and is
`int.str`, and two calls of `str` on a variant are V's (`Any.str` on a map, in json2's tests,
and `Arr.str` on `[]int`, which the test's own output `[0, 0]` shows).

Still unresolved under those names, 15 sites of `str` and 2 of `type_name`, none of `contains`,
`keys` or `clone`: on a type parameter whose instances aren't all known, `...T` and `$if T is $int`
branches among them; on `x.$method()`'s result, which has no type here; on a field loop's
`x.$(f.name)`, whose field may be of a type this can't read; on a generic result used directly
(`id(x).str()`), or of a parameter around one (`pop(mut t Queue[T]) T`); and in a lambda, whose
untyped parameters aren't read.

**The calls left in regular code (November 2026).** Of those 87, seven sites were outside tests.
Six resolve; the seventh has no callee. Compiled programs settled each rule:

- `$if T is Iface` and `$if x is Iface` on a variable typed `T`, `mut x T` included, keep `T`, whose
  instances answer. With no instance that answers, the call is the interface's own method, as on a
  value of that type (`guard_interface_method`): `drop_owned`'s `drop` and `decode_value`'s
  `from_json_null`. Not `str()`, which V writes for a type that declares none. The check is read in
  the guard's own file, named as `type_text` resolves it, since an instance in another module may
  not see the interface's name and a selective import's is `m.Iface`. An instance that declares the
  method keeps its edge: `encode_value` still reaches each `to_json`. `mut x T`, which the parser
  writes `&T`, now counts as a variable typed `T` for these checks. `$if x is $map` still gives any
  parameter written `&T` builtin's fallback: V calls builtin's `clone` and `keys` on `mut x T` even for
  an alias that declares its own. On `x T` the alias's still comes first, as it always has, though V
  calls builtin's there too.
  `$if x is Foo` for a concrete `Foo` holds on `mut x T` and `mut x &T` but never on `x &T`, whose
  recipe is the same, so only a `mut` parameter is retyped (`holds_is_check`). The retyped block is
  `Foo`, so `mut x T` with `T` an alias of `Foo` no longer reaches the alias's own method, the limit
  `x T` has always had. `T.unaliased_typ is Iface` reads the same as `T is Iface`, names included
  (`z.Iface` of `import lib.sub as z`). `&Iface`, like `[]Iface`, is a concrete type, not an interface
  check. An instance that can't implement the interface is left out of the block
  (`lacks_interface`): it lacks a method the interface's body declares (not one written with a body
  on the interface, `is_interface_member`) or a field, or a method has another number of parameters.
  Parameter types aren't compared. It is left out only when its whole declaration was read
  (`may_have_member`): a member the lookups can't pick one of (two embeds, a copy per platform,
  `Box[int]` and `Box[string]`) or don't reach (past `embed_depth`, an embed outside the graph) keeps
  it. An alias each build declares in its own file is read as one build's type, so an instance that
  only another build's type lets implement the interface is left out. A call of a generic function in the block records no condition, so `helper(x)` still gives
  `helper` every instance of `T`, as `$if T is Iface` always has. `$if T is Foo` for a concrete `Foo`
  narrows no instance in its block: V's `is` also takes an alias of `Foo`, and `Foo` may be another
  type parameter. Its `else` does leave `Foo` out.
- `$if T is $array_dynamic || T is $map` is one guard, `$array_dynamic|$map` (`comptime_kind_union`),
  for kinds of one parameter only. With no instance of those kinds the call is on builtin's `array`
  and `map`, one edge each, as `$map` alone already was: `decode_struct_field`'s `clear`. When a kind
  has no builtin type (`$array`, `$int`) there is no stand-in at all, since one alone would read as
  the whole callee. A kind sees through an alias however it is written, as V's does, except `$bool`,
  which an alias of bool never meets. An alias of a pointer (`type Pint = &int`) meets no type's name and no kind read here,
  unaliased or not, though V holds `$alias` and `$pointer` for it, which stay undecided; `T` that is itself `&int` still reads as `int`, as it always has, though V says it isn't.
  An alias of an array with its own `clear`, which no call site shows, isn't reached. The array
  stands in as `[]`, an element not known, so `x.first().m()` is not the `voidptr` bare `array`
  declares; `chained_call_ids` no longer takes that `voidptr` for an element of a real `[]Foo`
  instance; and a `$for` over the fields of builtin's `map`, standing in, walks none, as V's does.
- `type_idx` and `type_name` on a type parameter are undeclared when nothing in the graph declares a
  function or method of that name, or a field of a function type (`only_v_provides`), whatever is known of its
  instances: each instance that compiles has it, and V refuses a sum type that declares one. `$for v
  in T.variants` is no proof that `T` is a sum type, since a struct with its own `type_idx` compiles
  through such a function. A type outside the graph may still declare it, and then the edge says V's.
- `x.field` where `x` is matched by a branch of several types (`First, Second { ... }`) has the type
  of the field when each type's agrees as a receiver (`same_receiver_type`, through `same_type`, so
  `Foo` in its own module and `lib.Foo` in another are one). V lets them differ, and then it stays
  unknown. A method on `x` is V's call of each type's, which no one edge names. Declaring `x` again
  ends it for `x.inner` as well as `x`.
- `JS.X.prototype.constructor()` is a `JS.X`, as each of the ten such bindings in vlib declares. No
  symbol records it (`extract_fn` keeps no `fn JS.` binding), so the name is what is read:
  `promise_race`'s `push`. Other `JS.` calls still have no result type.

On vlang `f7e5a403ff`: unresolved calls 87 to 78, with none newly unresolved and no resolved edge
lost. `type_idx` at three sites in tests went with the same rule. The seventh site, redis's
`T.type_name()` in an `$else` no instance compiles, stays unresolved: V has no such function unless
the type declares a static method of that name, so there is nothing to link to and nothing V writes.

**Plain names (November 2026).** Rules for a call that names its target. V's behaviour behind each
comes from a compiled program, except where noted:

- A `module main` test beside `module io` is not in io, so `copy()` is builtin's, though io declares
  one. `sees_in_module` is the test, and a one-`fn main` program now sees the `module main` files of
  its directory, and a `module builtin` file V compiles in, not a `module lib` file beside it. A main helper of the directory is what a test
  writing `module main` is built with; a test with no `module` line, as vlib/io/io_test.v, is built alone.
- A callee's prefix is an import path first: `jj.start()` under `import benchmark as jj` comes out
  as `benchmark.start`, though `import x.benchmark` takes `benchmark` as its alias. Only callees read
  it this way, since a type's text can name the alias.
- An import with no such function in a module it reaches may name a module a file beside the caller
  declares (`import c` with c.v in the directory, as in vlib/v/tests/testdata/enum_in_builtin). A directory
  build of V takes that, over a module the import reaches, and a single-file build refuses it. A call can't
  say which build it is in, so a module the import reaches comes first when it declares the function, as in
  a single-file build; one outside the graph, or one that doesn't declare it, is passed over, unless
  the caller's own file is of that module: `module bar` with `import a.bar` wraps it, and keeps the raw name. `import stats_import` in vlib/v/preludes_js was read,
  not compiled.
- A const or global holding a function, or a type, of the caller's own module takes a plain call only
  from what the caller can't see: `token(0)` no longer links to an unrelated module's `token`. Where the
  caller may see a function of the name (of its module, as far as it sees it, of a `module main` or `module builtin` file of
  its directory, or builtin's) or its receiver has a method of the name, the call stays what the function lookup makes it, as before. This is deliberate
  and leaves some calls wrong, each as it was. V's order there depends on more than a declaration says: it
  takes a const over a plain function and over a type from a file that isn't `@[translated]`, a conversion
  over a plain function, a generic function over a type or const, and a receiver's method over a type or
  const only in a generic struct or between generic methods. Three rounds of review kept finding more
  shapes of it, none in the V tree, so the rule no longer models it.
- A value is known to hold a function by a literal or a written `fn` type, so `const f = g` and a value
  typed by an alias aren't read as one. Between a const holding a function and a type, both of the module,
  the const takes the call. A call of a held function has the result of the declaration the caller sees,
  as files of a directory share a const's id. One in a platform's file isn't read from another file, of that
  platform or none, so a call there can still link to an unrelated module's function, as before. A global sharing an id with a function or type has an id of its own (`::global::`), as a
  const already did, and takes its type references with it. Two programs of a directory that each declare
  such a global share that id, so the reference goes to one program's type.
- The value of a conversion has its type. A struct or enum of the module takes a call the lookup leaves open,
  unless the caller may see a function of the name or a method of the receiver has it; an alias of the module
  takes such a call either way, as before. An alias of an imported module or of builtin is still only tried
  after the function lookup, as before, so `uintptr_t(x)` of a builtin alias can link to a uniquely named
  function elsewhere, or to a function of the caller's own module, where V converts. A `type JS.x` isn't
  told from a V type of the name (its signature drops the host). A call of a local and a conversion of one
  name in one function share an edge, as they did. A call in a const's initializer is judged from the one
  file kept for the const's id, so where two programs of a directory declare that const, one program's call
  can take the other's answer, as on master.

A local of the name is what a call of it reaches, and the value is what the local holds returns
(`f := mk`), where a function, const or type of the name used to answer. A function literal sees the
locals it captures, read from its `fn [a, mut b]` list, and a `$for` loop's variable, which V lets it read
without one. A `$tmpl` in an expression becomes a literal the parser writes, which keeps every local, with
one limit. Its position is in the text the parser generated, not in the file, so it is told by what the file
holds at that offset: a literal starts `fn`, then a list or its parameters, and ends in `}`, as all 3681
literals in vlib, examples, cmd and S:/vProjects do. A file that holds all of that there by chance drops the
template's locals. Of the 94 files using `$tmpl` in those trees, none does.

On vlang `4e0cc6baa8`: unresolved calls 84 to 73. 14 call edges change, three of them wrong or
accidental results corrected (`token`, `func3` to another module's function, and a `str` on a value of
a local function, now `[]string.str`), and 3 globals get `::global::` ids, with their `defines` edges.

A `c'x'` literal is a `&u8`, where it used to read as a rune: `typeof` says so on both of V's compilers,
and the C they generate calls u8's `vstring`. `str()` on an anonymous struct or union is one V writes, including a literal whose
members V types later (`union {}`, `union { text: text }`), which the parser names only `union`. A
static call on a type a selective import names (`Box.make()` after `import mod { Box }`) is that
module's. A static call through an alias is the first type along the aliases that declares it:
`MyAlias.new()` after `type MyAlias = MyStruct` is `MyStruct.new`, and the value of the call has that
method's result. On a chain the compilers differ: V3 looks one alias deep and refuses a static it
doesn't find there, and `-old-compiler` skips to the last type. The first type that declares it is
V3's answer wherever V3 builds the call. Through an alias each build declares in its
own file (`ssl.SSLConn`), the call reaches each build's type, under that build, as a method call
through it does.

On vlang `95a0d5191f`: unresolved calls 73 to 64. 11 call edges go and 9 come, all of these shapes.
What stays open or as it was:

- `T.type_name()` isn't V's: V refuses it when it is reached, and vlib/db/redis/redis.v:614 only
  compiles because that `$else` is never taken.
- A selective import's path that the tree's root cuts off, `import net.http { Box }` in a tree rooted
  at `net`, stays open, as a function's does, where a unique name used to link it. Extracting vlib/net,
  vlib/v, vlib/x, vlib/x/json2, vlib/net/http, vlib/v/tests, vlib/db, vlib/veb and cmd alone lost no
  such edge.
- A static call through an alias to a method declared per platform stays open, and so does one of an
  enum's generated methods through an alias (`E2.from_string`).
- Through an alias each build declares, a static that a further alias's type declares (`SSLConn =
  opn.Conn`, `Conn = Inner`, `Inner.new()`) is linked with no build: the build is found by the type
  the per-build alias names. V3 refuses that call; `-old-compiler` makes it in that build only.
- On a chain of three aliases where a middle type and the last both declare the static, the middle
  one is taken. V3 refuses the call and `-old-compiler` takes the last. No static call through a
  chain of two or more aliases is in vlang at 95a0d5191f (each alias whose target is an alias,
  grepped for `Name.method(`).
- In a directory of standalone `module main` programs, a static that the aliased type doesn't
  declare in its own program can be taken from another program's type of the same name, as a
  static is matched by the module, not the program. In vlang at 95a0d5191f no alias static call
  changed edges in such a directory other than vlib/v/tests/fns/aliased_static_method_test.v.
- `str()` on an anonymous struct that embeds a type with its own `str` is taken as V's: V3 writes
  it, and `-old-compiler` calls the embedded one, as it does for a named struct, which keeps the
  embedded `str` here. An untyped `struct { text: text }` literal, unlike `union { text: text }`,
  isn't typed, so its `str()` stays as name matching makes it. Neither shape is in vlang at
  95a0d5191f.
- `MyEnum.from_string()` on a private enum named by a selective import is taken as V's generated
  method, as it already was through `mod.MyEnum`, though V refuses both. The one case in vlang is
  the checker test that expects the refusal
  (vlib/v/checker/tests/modules/enum_from_string_in_different_mods).
- A field read off an anonymous literal (`v.nested.str()` on `struct { nested: union {} }`) has no type
  here, so the call stays what name matching makes it.
- `str()` on a `&u8`, a C string's included, links to u8's `str`, as a receiver's `&` is looked through
  everywhere, where V prints the pointer. A rune's `str` took the literal's call before.

**Static calls on a type parameter, string loops and variadics (November 2026).** A static call on a
type parameter, `T.parse(mut p)`, is each instance's static: its own, or through an alias the first
type that declares it (`static_along`, which alias statics use too). For an enum with no `from` or
`from_string` of its own it is the one V generates. As for a method on a type parameter, the declared
statics are linked, and the call is V's only when every instance is known, each gets it from V, and
no call site gave the parameter a type this can't read (`opaque`). It keeps the comptime guards it is
under, so an instance a `$if T is $enum` leaves out of the `$else` doesn't reach the call. With no
instance it stays open. The variable of a `$for` over a string's `split`, `split_any` or `fields`
is a string, as V's checker types it. Each argument of a variadic `...T` gives `T`, past the
parameter list too, and a spread `...xs` gives the elements of `xs` (`spread_step`), for the
function's instances and for its result (`arg_result`).

On vlang `95a0d5191f`: unresolved calls 64 to 59, the five sites of these shapes. What stays open or as
it was:

- `T.zero()` isn't taken as V's for a `@[flag]` enum: which enums are flags is recorded
  (`flag_here`, `flag_in_mod`, in resolve_edges), but only read for a direct `X.zero()`.
  None is in vlang.
- An instance of a generic struct, `T.make()` with `T` a `Box[int]`, finds no static, and V refuses the
  call. An instance given through a pointer, `build(&f)`, is read as the type it points to, `Foo`, as
  for every call on a type parameter, so `Foo.make` is linked, though V refuses `T.make()` for `&Foo`.
- A static call in the block of `$if T is Foo` reaches every instance's static, not only Foo's: that
  block keeps every instance (guarded_instances), since the walk retypes a variable typed `T` there
  but not a call on `T` itself. `build[Bar]` then links `Bar.make`, which V never compiles there. The
  `$else` does leave Foo out. No such call is in vlang at 95a0d5191f, 4e0cc6baa8 or the frozen copy,
  native-backend, graphify's own source or the 27 project folders: none of them changed an edge except
  at the five sites and native-backend's vendored copies of them.
- An enum's generated `from` through an alias instance (`T` a `type Al = Color`) stays open, as through
  the alias directly, though both compilers build it.
- V3 builds `each(...xs)` with `T` the array, `[]Bar`, and prints `['[]']`, but `first(...xs)` with `T`
  the element, as `-old-compiler` builds both, and vlang's own generics_test.v asserts the element for
  `max('krkr', ...a)`. The element is taken. Of vlang's spreads into a generic `...T` (calls of `arrays.concat`,
  `arrays.group`, `max` and `reflected_collect` among them), only the two into `varargs` in
  arraydecompose_nonvariadic_test.v change an edge: `varargs(...args)` passes on `call`'s `int`,
  `f64`, `string` and `Any`, and `varargs(...c)` adds `Any`, whose `str` V writes either way.
- In native-backend, which holds two clones of builtin, the vendored copies of vlang's tests reach no
  primitive's `str`: none of the 101 call edges there that reach one on master comes from them. So
  `method_on` finds no `str` for `varargs`' `int`, `f64` and `string` in those copies, `no_method`
  takes each as V's, as for `u128`, and the two copies of `varargs` are now labelled V's.
- Calls whose type comes from a field loop's argument (`f(val.$(field.name))`, which leaves the
  instances opaque), from `x.$method()`'s result, or from a generic call's result used directly, around
  a parameter (`pop(mut t Queue[T])`) or of a method's own type parameter, stay as they were.

**Types named without a capital, and receivers of one instantiation (November 2026).** A
`@[generated]` module may name a type without a capital, `_zbr_ty_Point`, which the walk can't tell
from a const and records as a value (`g:_zbr_ty_Point`). Where the caller sees a type of that name
(`lowercase_type`), a method call on it is the type's static, `_zbr_ty_Point.new(4)`, that static's
result types what is called on it, and a call through a module, `zbrgen._zbr_ty_Value(v)`, where no
function of the name resolves, is a conversion to the type, as a bare one of the caller's own module
already was. The type comes before a const of its name: V refuses the two in one module, and reads
`array.first()` beside a `const array` as builtin's array. A generic type may declare a method for one
instantiation and one of the same name for a pattern, `fn (e Expect[[]int]) m()` and
`fn (e Expect[[]T]) m()`: a receiver calls the one declared for its own type arguments, else the one
pattern they fit (`instance_method`, `fits_pattern`), and an alias names the type it stands for.

On vlang `95a0d5191f`: unresolved calls 59 to 45, the fourteen sites of these shapes. What stays open
or as it was:

- A `match` branch on a type named without a capital doesn't type the subject (`match_pattern_type`
  reads a capital), nor does a generic argument named so (`make[_ty_a]()`): a call on either value
  stays open, as before. A smartcast by `is` does type it.
- A pattern method's result, `T` of `fn (e Expect[[]T]) first() T`, isn't put in place of `T`, so a
  call on it stays open, as before.
- Types are compared by name, as a caller qualifies one (`lib.Item`) and its declaration doesn't:
  `Expect[[]lib.Item]` then fits both an own `Expect[[]Item]` method and the pattern, and stays open
  where V calls the pattern's.
- A call through a type parameter, `e.m()` in `fn run[T](e Expect[T])`, stays open, as before. The
  compilers differ there: for `run(Expect[[]int]{})` V3 calls the pattern's `m` and `-old-compiler`
  the one declared for `[]int`.
- Two patterns that both fit, `Expect[T]` and `Expect[[]T]` for `Expect[[]int]`, leave the call open:
  neither of V's compilers builds that program. A pattern of another form, `Expect[&T]`, fits only
  itself.

**What an assert narrows (November 2026).** `assert x is T` narrows `x` to a T in what follows it,
as V3 does (`apply_post_assert_smartcasts`), through the same check an `if` makes for its block
(`type_checks`): a value, a field path, and each side of an `&&`. The message, which runs where the
check failed, and what follows a block holding the assert keep the type they had.
After an assert, `-old-compiler` reads a variant's field but calls a sum type's own method, and
refuses a method only an interface's variant declares, so where the two differ the graph follows V3: on
`IError`, `err.msg()` after `assert err is MalformedMessage` is `MalformedMessage.msg`, as it was
already after an `if`, and on a sum type `typ.name()` after `assert typ is Alias` is `Alias.name`.

On vlang `95a0d5191f`: unresolved calls 45 to 41, the four `name()` calls of `v.types`' tests, and
about 70 calls move from an interface's or sum type's method to the variant's. On native-backend two
`draw` calls move to `WidgetB.resize`; nothing else changes.

**What a lambda's parameters are (November 2026).** V types the parameters of `|x| expr` from
the function type its call expects in that place (`call_arg_expected_type`, and
`contextual_generic_lambda_type` for a generic callee), and so does the graph:
- parameter k of the function-typed parameter the lambda is passed as, of a function (`lc:` recipe,
  `Infer.lambda_param`), a method (`lm:` step) or a function value the caller holds;
- on an array, builtin's `map`, `filter`, `any`, `all`, `count`, `sort`, `sorted`,
  `sort_with_compare` and `sorted_with_compare` take an element; which method a call is, and whether
  the receiver is an array, is known only once the receiver is followed, so a type's own `map`, or
  one an alias of an array declares, types its lambda from its declaration, while an alias that
  declares none takes builtin's;
- a type parameter of a generic function is the type argument written for it, or else the type the
  call's other arguments give it (`arg_result`), and a lambda inside a generic function whose
  parameter is the caller's T is linked for each of its instances, a field path off it included.

Each parameter is a new variable that shadows an outer one of its name: before, the body saw the
caller's `x`, so `x.show()` in `apply(|x| x.show())` was linked to the outer `x`'s method, and in a
file that imports a module `x` it was a call of that module. A lambda passed to `filter` and the
other methods that bind `it` sees the `it` of the code around the call, not the one the call binds.

A field path on an element of a `[]T`, `x.name.up()` for `x` in `xs []T`, is now walked from each
instance of T, in a `for` loop and on `it` as in a lambda (`path_method_ids`). `param_types` reads
an unnamed parameter of function type, `fn (fn (Foo) string) string`, as one type.

Not followed, and left unresolved, though V3 types each of them: a lambda parameter whose type names
a type parameter of a method or its receiver, or of a function value's declared type; one whose type
has a type parameter inside it (`fn ([]T)`); one whose parameter type is an alias of a function type
(`f Cb`); a lambda that is no call's argument (a struct field's value, a return value); and one passed
to a function declared once per platform, which the call links to every copy of.

On vlang `95a0d5191f`: unresolved calls 41 to 37, the lambda calls of `lambda_generic_test.v` (`abc2`
now reaches the `str` of string, int and f64, its three instances, and `x.str()` is int's) and the two
`x.name.to_upper()` of `generic_fn_literal_then_lambda_same_param_test.v`. On native-backend
`|typ| typ.name()` in `Tuple.name` is `Type.name`, and its copy of `lambda_generic_test.v`'s two calls
is marked undeclared, as 658 other `str` calls of that tree are: it holds two builtin modules, its own and
`spydr06`'s, and which one's `int` a call means isn't picked (a tree with only the first links
`int.str`). The other trees don't change.

**What a type parameter's name is (November 2026).** V's parser takes a generic parameter's name to be
exactly one capital letter ("generic parameter name needs to be exactly one char"). The graph read a
type of one or two characters starting with a capital as a type parameter where it collects a generic
function's instances from its arguments (`collect_call_sites`) and where it types a lambda's parameter
from a method's or a function value's declared type, so an argument of a type named `Aa` or `ID` was
never an instance, and a lambda's parameter of that type had none. Those now use `is_generic_param`,
V's rule, which the rest of the graph already used, and so does the check on a written type argument,
`f[ID]()`, though nothing changes there: that name is read with its module, `main.ID`, and was an
instance before. A type named with one capital letter (`struct S`) still reads as a type parameter
when it is an argument's type or a lambda parameter's: V allows the name, and the graph can't tell the
two apart from the text.

On vlang `95a0d5191f`: unresolved calls 37 to 36. `obj.dump()` in
`generic_fn_multi_mutable_struct_test.v`, `Foo.set[T]` called with `Aa` and `Bb`, links both `dump`
methods. `val.str()` in `comptime_var_param_test.v`, called with `Aa`, now has that instance but stays
open: its field loop passes `val.$(field.name)` on, which gives no instance yet. The other trees don't
change.

**Call recall (November 2026).** The figures of this paragraph and the two after it predate
#191 (`7715265`), which moved 845 calls on vlang to their nearest declarations, and were not
measured again. The call figures above count the edges the graph has that
V3 agrees with; `sample-accuracy.vsh -kind missing-calls` counts the other way, the calls a
body writes that have no edge. On vlang `0409a631a7` (graphify `edb7c83`, seed 20261110),
all 863 sampled places V3 resolves to a declaration of the graph have an edge on their line
(95% 99.56–100%). That bounds what a sample of 1000 can see, not the 38 calls the graph
leaves unresolved. Not measured: a call in a string's `${...}`, a generic call written with
its type arguments, and the places V3 doesn't answer (133 of 1000, mostly in tests).

**Extracted edges (November 2026).** The edges marked `extracted` (a name with one
declaration, or a call on a receiver the parser typed) were taken to be right, not
measured; on vlang they are two thirds of the call edges and 57% of the reference edges to
a declaration (234,645 and 88,663).
`sample-accuracy.vsh -provenance extracted` samples them: on the same copy and graph, 924
of 924 call sites and 946 of 946 reference edges V3 answers are correct (95% lower bounds
99.59% and 99.60%).

**Undeclared calls (November 2026).** The 4,839 call edges marked `undeclared` (8,747 sites)
claim no declaration: one V writes, or a value holding a function. `sample-accuracy.vsh
-provenance undeclared` asks V3 about them: on the same copy and graph, 154 of the 155 sites V3
names a declaration for are right (95% 96.44–99.89%). The wrong one, fixed in December 2026,
was not a local's scope, as this paragraph first guessed: in
`vlib/v/tests/generics/generic_function_block_local_shadow_test.v`, `make_gate[Gate]()` is
called before a `for` whose body declares a local `make_gate` holding functions, and again
after it (line 39). The local ends with the loop body, so the walk read the call after it as
the generic function's, but a repeated call joined the latest edge of its name, which was
the local's value call (`add_call_site` did not compare the kind of call). An `if` block did
the same with a call before it. A repeated call now joins the edge of its own kind of call;
on the vlang tree at `b75fac38d4` that moves this one line and nothing else. 831 of the
1000 sites are calls V3 says nothing about while it answers another name on their line
(`has` 459, `str` 231, `wait` 95): V3 is silent about some calls that have a declaration too
(`i.str()` on an int), so these are not measured.

**Uses of a constant or global have no edge.** A body that reads `os.args` or
`os.path_separator`, or a `__global` such as `g_main_argc`, gives no edge to it: such a
symbol shows no `referenced-by`, so "who uses this constant" can't be answered from the
graph. On vlang no `references` edge goes to a constant or a global; only a call of a
function one holds gives a `calls` edge to it (8 such edges to constants, 14 to globals).

**Gaps a mutation run found (November 2026).** Six one-line changes planted in
`resolve_edges` and `expand_edges` left every test passing because the changed code gave a
better graph than the real one. Each case below was run on small sources. On the vlang tree
each planted change left the graph byte-identical.

- A generic static reached through a type parameter gets no types of its own:
  `fn Maker.make[X](x X) string { return x.draw() }`, called as `T.make(Pen{})` in
  `fn build[T]()` with `build[Maker]()`, leaves `x.draw()` open, where V calls `Pen.draw`.
  `passes_own_params` (generics.v) only takes a method, and a static is recorded as a function.
- Fixed in December 2026: a method call on a type parameter named like a runtime helper was
  marked undeclared: `fn uniq[T](v T) { v.sys_write() }` with `uniq(Pen{})`, Pen declaring
  `sys_write`, gave an undeclared `sys_write` instead of `Pen.sys_write`. The runtime-helper rule
  in `resolve_edges` now skips method calls, as a helper is a function or a global called by its
  bare name; a method call of the name whose receiver is unknown keeps the name. On the vlang tree at `b75fac38d4` no edge changes.
- A call of a function-valued field of another generic struct stays an unresolved name:
  `o.func()` in `fn (b Box[T]) call_other(o Other[T])`, where `Other[T]` has `func T` and T is a
  function type, is `func` (extracted), while `b.func()` on Box's own field is undeclared.
- An interface declared in two `module main` tests of one folder, whose id carries `@file`,
  records no methods: `$if T is Speaker { x.speak() }` in `talk[T]`, called with `Dog` (which has
  `speak()`) and `Cat` (which has `speak(n int)`), links both `speak` methods, where the same code
  in an ordinary module links Dog's only. Both the owner computed for the interface's methods and
  the lookup of their signatures drop or keep the `@file` wrongly.
- A method an aliased type embeds is not linked in another build: `ssl.SSLConn` is `opn.Conn` in
  `ssl_d_use_opn.v` and `mbd.Conn` in `ssl_notd_use_opn.v`, each embedding its module's `Base`
  with `base_m`; `c.base_m()` on an `ssl.SSLConn` links `mbd.Base.base_m` only, and the
  `-d use_opn` build's `opn.Base.base_m` gets no edge. The methods of each build's alias target
  are collected from the type's own methods, not those it embeds.

**A call of a function-valued field named like a function (November 2026).** In a module `lib`
that declares `fn run()`, `s.run()` on a struct field `run fn ()` is linked to `lib.run` as
extracted, in the same edge as a plain `run()` beside it, though it calls the field's value. Graphify `1a0e5fb`
does the same. Not reproduced at `4640b0a` (2026-12-12): with a public field with a default,
a private field, a field with no default, and a call from a method, `s.run()` links the
field (`lib.Runner.run`) and `run()` links `lib.run`. The shape that shows it is not known.

**`$if T !is X` and `$if T is $struct` guard nothing (December 2026).** A call that depends on T,
such as `x.m()` in `fn g[T](x T)`, reaches every instance of T under either condition. With
`g(Alpha{})`, `g(Beta{})` and `g(Kind.one)` (two structs and an enum), V compiles the block of
`$if T !is Alpha` for Beta and Kind and its `$else` for Alpha only, and the block of
`$if T is $struct` for Alpha and Beta only; `&Alpha` and `?Alpha` are no struct to V either. A
change that guarded both was tried and dropped: it gave byte-identical graphs of vlang, gui, c2v
and graphify itself. The two vlib uses read wrap `T.name` and `$for field in T.fields`
(`flag_to.v`) and `$compile_error` (`lockfree/counter.v`), with no method call on T; why none of
vlib's other `!is` uses (`T !is Element` in `x.encoding.asn1`, `T !is $struct` in `toml`) changed
an edge was not looked into. The change also left the `$else` of `!is` reaching every instance;
the fix chosen for it was for the walk to narrow a value of T to X there, as it does in the
block of `$if T is X`. Worth doing when a real tree shows such a call.

The raw edge is retained and `explain` reports ambiguous callers rather than
inventing links. A future opt-in deep mode could run the checker over a whole
project, but given the small remainder, it would need to address these
constraints first:

- checker state would make extraction results depend on the whole project;
- per-file cache entries could become stale when another file changes;
- parser worker crash isolation and parallel extraction would no longer be
  independent per file;
- partially broken projects must remain navigable, even when they do not
  typecheck.

Any implementation should preserve unresolved edges, provenance, incremental
cache correctness, and the current performance path. It should be benchmarked
against the parser-only mode rather than silently replacing it.

## 2. Structural `implements` edges

V interfaces are satisfied structurally and have no explicit `impl` declaration
for the parser to extract. Detecting these edges requires matching resolved
methods and fields, including embeds, against visible interfaces with a
whole-program type table.

Graphify currently does not emit `implements` edges. This should remain an
evidence-gated feature: measurements recorded in `README.md` found almost no
project-specific interface relationships across the tested corpora. If the
feature is revisited, first establish a corpus where the additional edges
materially improve navigation, then decide whether an opt-in checker-backed
mode justifies its cost and compiler dependency.

## 3. Language scope remains V-only

The live backend is deliberately V-specific and uses V's own compiler
frontend. The earlier tree-sitter scaffolding was removed because it did not
provide a working second backend.

Supporting another language would require a real backend, language-specific
symbol identity and resolution rules, tests, cache behavior, and an explicit
CLI/MCP contract. Do not reintroduce placeholder language switches without an
implemented backend behind them.

## 4. Graph freshness and source availability

Structural queries work from `graph.json`, but the graph must be refreshed
after source changes. `get_body` additionally needs access to the source
checkout because it reads the captured line range from disk.

**Freshness check (October 2026).** `stale_note` (freshness.v) compares the
manifest's `source_commit` with the checkout's commit and its `binary_hash`
with the graphify that would re-extract it (`extractor_of`); the CLI prints the note on
stderr and the MCP server puts it at the top of a tool result, rechecking at
most once a minute (a `git rev-parse` of the checkout, of each library root and of
each library module with a recorded commit, and a hash of each binary). The MCP
server also reloads `graph.json` when an extract replaces it, and
`update-vlang-graph.vsh` rebuilds graphify when its code or the `vlib/v`
directories it compiles in changed. Nothing re-extracts on its own: an automatic refresh would make a
read-only query pay for an extract.

**Source drift check (October 2026).** Each extract writes a text hash of
every source file to `manifest.json` (`source_files`, with CRLF read as LF so a
Windows checkout matches). `get_body` hashes the file it reads and, when that
differs from the extract's hash, puts a note on the header line: the file has
changed since the graph was built, or a `--source-dir` holds different text.
Hashing one file per call is cheap next to the read `get_body` already does.
Over the V compiler's `vlib` (7,845 files) every recorded hash matched the
unchanged tree. A merged graph has no hashes and no check.

Still open: the check covers only the file `get_body` reads. Uncommitted
edits elsewhere aren't reported (they're the normal state of a checkout being
worked on, and hashing every file per query would cost more than the query),
and a query result names symbols from the graph, not their current text.

**The hook's file list (December 2026).** The hook decides whether a path is in the
graph from `graph.json.files`, the list of every file a symbol of the graph is in. An
extract writes it right after `graph.json` (`write_bundle`, `write_file_list`), so the hook
finds a list as new as the graph. Before, the first hook call after each update built the
list itself, and on the vlang graph (154 MB) that took 10.4 s, past the 10 s a hook was
first given, so every call was cut off before it saved the list. A list the extract
couldn't write is reported on stderr, and the hook builds it on its next call, as before.

Still open: the hook trusts a list whose time is no older than `graph.json`'s. A hook
that began building the list from the old graph and finishes after a new graph is
published writes the old graph's list with a newer time, and it is trusted until the next
update. Reminders are then wrong only for the files that update added or removed.
Recording the graph's size and time in the list, and checking them, would close it.

## 5. Large-graph visualization limits

SVG and HTML exports intentionally cap the rendered view at 300 symbols so
the result remains legible. GraphML and Cypher are the uncapped outputs for
large repositories.

Future visualization work could add user-selected filters, community-focused
exports, or a generated index for navigating very large graphs. It should not
silently render a partial graph: truncation must remain visible to the user.

## 6. Porting the extractor to V3 (done, October 2026)

Done on 7 October 2026: the extractor (`backend_v.v`) reads V3's flat AST,
graphify builds and tests with plain `v`, and the V 0.5.2 extractor and
`-old-compiler` are gone. CI tests on Linux, macOS and Windows and checks
that all three extract the same graph of one vlang commit
(`extract-on-every-os`, `same-graph`). The rest of this section is the
history: why the port was needed, the spike, and how V3's output was matched
to the old extractor's, including where it deliberately differs.

The extractor (`backend_v.v`; its V1 code moved later to
`backend_v_notd_graphify_v3.v`, deleted in `33a6ee1`, with shared code in
`backend_common.v`) imported `v.ast`,
`v.parser`, `v.pref`, and `v.token` from V's V1 compiler frontend. Upstream V removed V1 and made V3 the default compiler
(vlang commit `2a7447b5e5`, #28556): `vlib/v/ast` no longer exists, and
`v.parser`, `v.pref`, and `v.token` are now V3 modules with different APIs.

Graphify no longer uses the V 0.5.2 fallback. It builds and tests with plain
`v`, the CI workflow sets no `-old-compiler`, and the V 0.5.2 extractor is
gone. The costs of that fallback no longer apply: a per-machine V 0.5.2
install, the Windows `make v1` recipe, the V 0.5.2 parser's failure on newer
syntax, and the September 2027 deadline by which the port had to land.

The eventual fix is porting the extractor to V3's frontend. V3's parser
produces a flat arena AST (`vlib/v/flat`: `NodeId` indices into a node array,
a single `NodeKind` enum, and node payloads held in a process-global table).
That is an internal compiler representation, not a stable API. Before any port,
establish the following (the feasibility spike below answers all three):

- whether the V3 parser can parse a single file in isolation, as the
  per-file workers, crash isolation, and incremental cache require;
- how declarations, line ranges, and call edges map onto the flat AST, and
  whether existing symbol ids can be preserved or must change under an
  explicit schema version;
- how graphify will track V3's frontend as it changes.

The incremental cache is already keyed on the extractor binary's hash, so a
ported extractor will not reuse cache entries produced by the V1-based one. (Since #171
the key is what was compiled in, `build_cache_key`, with the hash as fallback.)

### Feasibility spike (October 2026)

Run against vlang `612eda2c73` (7,467 `.v` files), with a fresh V1 extraction
of the same commit as the baseline. Conclusion: a V3 port is feasible, and it
is needed sooner than the fallback deadline, because the V1 extractor is
already losing code.

**Silent truncation in the V1 extractor (since fixed, see below).** When V
0.5.2's parser met syntax it did not know, it stopped and returned what it had
read so far. graphify's parse worker discarded stderr and stored that partial
result, so the file was not counted as unparseable. Compared with V3, 190
files lost functions: about 3,500 of roughly 70,000 (5%), while the update log
reported 3 unparseable files.

- 153 files stop partway; every function V3 finds after that point is missing
  (2,957);
- 26 files yield no functions at all (232);
- 11 files differ in the middle (311).

177 of the 190 fail V 0.5.2's `-check-syntax`. Grouped by the commit that last
touched the failing line: 75 files (1,988 functions) come from vlang
`70ee511b35`, which migrated `os` command strings to argument arrays using the
array spread `[..., ...(expr), ...]`; 102 files (1,431 functions) use V3-only
features with no V1 form (raw and Intel inline-asm blocks, sum types with
named variants, newer generics rules); 13 files (81 functions) have no V1
syntax error and differ for other reasons. The spread has appeared in later
vlang commits too, so the loss grows regardless of the port.

**Fixed (October 2026).** The stopping was graphify's configuration, not a
limit of the parser: in its default `.stdout` output mode V 0.5.2's parser
aborts at the first syntax error, while in `.silent` mode it records the
error, skips the bad token and keeps going, as `v -check-syntax` does.
Extraction now parses in `.silent` mode. On vlang `414f15fb7b` that brought
the functions missing relative to V3 from 3,548 down to 561, with no function
lost and no spurious one added. The remaining 561 sat in 45 files (320 in
`vlib/v/types/checker_ownership_d_ownership.v` alone).

**Per-declaration re-parse (October 2026).** The 320 were not outside a syntax
error, as first written here. That file shadows a local with a loop variable
(`name := ...`, then `for name, typ in m`), which V3 accepts and V 0.5.2
rejects. The parser returns from the middle of the `for` without closing its
scope, so every later method whose receiver is also `tc` fails as a
"redefinition of parameter" and its body is read as garbage at file scope;
only functions with other parameter names survived. Recovery cannot fix that
inside one parse, so a file whose parse reports an error is now parsed again
one top-level declaration at a time (`reparse_by_declaration` in the V1
`backend_v.v`, removed with it in `33a6ee1`): each declaration behind the file's module and imports, padded
so line numbers stay the file's own, with boundaries taken from scanner tokens
in column 1 so code quoted in a string is never split on. Anything the
whole-file parse found that the per-declaration parses did not is kept too. On
vlang `1b4ecb9c05` this added 394 symbols (295 methods, 74 functions, the rest
types and fields), 298 of them in the ownership file, which now has all 501
of its functions; it lost none, and corrected the line numbers of the few
methods the broken parse had placed at the top of the file. A full extraction
still takes about 3.4 seconds.

Recovery has one side effect: in script-style files (top-level statements, no
`fn main`), skipping a statement can land the parser on an anonymous `fn`
inside a top-level call, which it records as a declaration with no name.
Extraction drops nameless function declarations; on vlang there were 338.

Nameless struct and `type` declarations are not dropped. Each is a real
declaration that V 0.5.2 could not parse and returned empty. On vlang `abcebfc16d` (graph of 7 October) there are 27 such symbols in
25 files, 21 structs and 6 `type` declarations, with an empty name, the id
`<module>.` and, since the parser gives them no position, mostly line 1. By
the first error `-check-syntax` reports for each file: 8 files declare a
single-letter capital name (`pub struct M`), which V 0.5.2 reserves for
generic parameters and which vlang's own tests use; the rest have newer syntax
inside the declaration, such as a generic type alias, sum types with named
variants, or `mut` or an embedded struct in a struct body. In
`vlib/v/tests/single_letter_result/single_letter_result.v` the graph has the
module and the two functions but neither struct `M` nor its field `x`, so the
`!M` and `?M` in the signatures stay unresolved. Within a module the nameless
ids collide and are separated as `<id>@<file>`. The effect is small (27 of
135,723 symbols; 8 of the files are test fixtures for single-letter names) and
is left as is, because the V3 port removes the class.

Two fixes were considered and not made. Dropping them like nameless functions
would remove the noise but gain nothing, since the declaration is already
lost. Reading the name and line from the declaration's first source line in
`reparse_by_declaration` (`pub struct M {`) would put the struct back and let
references to it resolve, but not its fields. Neither was checked for edges
that already point at the nameless ids. One nameless struct, in
`vlib/strconv/format_thousands.v`, was not traced to a declaration: that
file's syntax error is a generic constraint on a function, and the function
itself survives with its parameters and return type missing.

Files whose parse reported an error are listed in the manifest's new `partial`
list (245 on vlang), counted in `graphify extract`'s output, and classified by
`graphify diff` as parsed with syntax errors. They are served from the
current, recovered parse rather than from an older cached copy: an older
copy's line ranges would point `get_body` at the wrong code once anything in
the file moved. Compared with V 0.5.2's own `-check-syntax`, the list agrees
on 212 files; the 33 it lists that the check does not are script-style files,
whose top-level statements the check accepts as a standalone program but which
recover fully here (since parsed in script mode instead, and no longer listed); and the 37 the check flags that are not listed are type
conflicts from `-check-syntax` registering vlib/builtin types twice (33), the
3 files that crash the parser (listed under `failed`), and one call to a
function named `byte` that only parses without the built-in type table.

**Single-file isolation (first question): yes.** `parser.Parser.new(prefs)`
and `parse_file(path)` return a `flat.FlatAst` for one file, from a program
built with plain V (no `-old-compiler`). All 7,467 files parse in one process
in 1.85 s with no crashes. A per-file hash over every node's kind, value,
type, position and child count is identical whether the file is parsed in a
shared process or in its own, for every file but one:
`vlib/v/tests/comptime/comptime_at_test.v`, whose `@BUILD_DATE`, `@BUILD_TIME`
and `@BUILD_TIMESTAMP` are filled from the clock at parse time, so it differs
between isolated runs as well. Batching files per worker process, as today, is
therefore safe. Speed is not an argument either way: V1's full extraction of
the same tree takes 2.4 s with parallel workers.

**Declarations, ranges, calls and ids (second question): yes, with known
work.**

- Every kind graphify extracts has a V3 node kind (`module_decl`,
  `import_decl`, `fn_decl`, `struct_decl`/`field_decl`, `enum_decl`,
  `interface_decl`, `type_decl`, `const_field`, `global_decl`). Extern `fn
  C.foo()` is a separate `c_fn_decl`, so it no longer needs special handling.
- `fn_decl.value` is receiver-qualified for methods (`Point.dist`) and `typ`
  holds the return type. A call's callee is its first child: an `ident`, or a
  `selector` whose own child is the receiver or module. That is the same
  information the V1 extractor records.
- Struct line ranges are correct. `fn_decl` has no end offset (`pos.end` is 0)
  and `enum_decl` spans only its name, so end lines must be derived, for
  example from the last descendant and the closing brace. `get_body` depends
  on this.
- `import_decl.value` is the module path as written and `typ` the alias. V1
  recorded the resolved path (`import json2` became `x.json2`), so matching it
  needs module resolution in graphify (196 imports differ).
- Of 125,665 symbols found by both at the same file and line, 97.8% get
  identical ids from a naive mapping (`<module_id>.<value>`). Nearly all of
  the rest follow three rules: strip the `C.`/`JS.` prefix V3 keeps on C and
  JS declarations (2,236), map V3's static-method form `T@static@f` to V1's
  `T__static__f` (297), and strip V's `@` escape on keyword names (`@type`). A
  few remaining differences are V1 bugs, such as `shared St.g`, where V1 kept
  the receiver modifier in the id.
- On one side only: V1's 1,741 extra imports are compiler-injected pseudo-
  imports (`builtin.closure`, `sync.threads`) placed where a closure or
  `spawn` occurs, not real imports. V3 additionally yields type aliases
  (1,976) and globals (256), kinds the V1 extractor never emitted.

**Tracking V3's frontend (third question).** Depend on the narrowest surface:
`Parser.new`, `parse_file`, the parser's `diagnostics`, and each node's
`kind`, `value`, `typ`, children and byte offsets, computing line numbers from
the source rather than through `token.File`. Pin the vlang commit graphify
builds against, and keep the spike's comparison (V3-derived ids against a V1
extraction of the same commit, grouped by cause) as a check when moving that
pin, for as long as V1 still builds.

**Errors.** V3 also stops at a syntax error, but it records the error in the
parser's `diagnostics` with line and column, so a ported extractor can mark
the file degraded instead of hiding it.

**Running both.** A V1 and a V3 backend cannot share one binary: they need
different compilers, and both define `v.parser`. They can coexist as two
worker binaries behind the existing `_parse-batch` protocol, which would allow
V1 as a per-file fallback and as a cross-check during the transition. That
requires the core module to build without either frontend, under both
compilers.

**The core builds under V3 (checked October 2026).** With `backend_v.v`
replaced by a stub that keeps its public functions (`extract_v_file`,
`extract_v_text` and their `_result` forms, plus the frontend-free helpers
`module_id`, `import_id`, `strip_generic_args`, `is_generic_param`) and
returns no symbols, every other file compiles under plain V3 (vlang
`abcebfc16d`) without a change: `cmd/cli`, `cmd/mcp` (now `cmd/mcp_server`) and the hook
script all build. Of the 104 tests, the 61 that do not extract source pass; the other 43
fail only because the stub extracts nothing. On the real vlang graph, the
V3-built CLI gives byte-identical output to the V1-built one for `overview`,
`explain`, `query`, `path` and `diff`, and with `-prod` loads and summarizes
the graph in 0.47 s against 0.38 s. So the port is confined to the
extractor: a V3 `backend_v.v` behind the same functions, with the rest of
graphify unchanged. Only `backend_v.v` imported V's frontend then (`v.ast`,
`v.parser`, `v.pref`, `v.token`, `v.scanner`); `graph_ops.v` now imports `v.pref`
too, for `host_target`.

On macOS 27, build V with `-cc cc` for this: a V compiler linked by the
bundled TCC can start with garbage in its zero-initialized globals and panic
or hang on any program (vlang/v#29744; TCC's Mach-O writer).

### The V3 extractor (October 2026)

Until the switch, the V3 extractor lived in `backend_v3_d_graphify_v3.v`,
built in place of the V 0.5.2 one with plain V and `-d graphify_v3`, while
the default build still used `-old-compiler`.
The test suite passes against both, with the tests of V 0.5.2's own syntax
errors and pseudo-imports returning early under `-d graphify_v3` and the
tests of a file-level `$if` expecting every branch there.

It parses with `preserve_comptime_conditionals`, so every branch of a `$if`
is kept, at file scope and in function bodies: the host dependence of §8 goes
away, and a call inside `$if debug {}` is still a call. On vlang `abcebfc16d`,
against the V 0.5.2 extractor on the same tree:

| | V 0.5.2 | V3 |
|---|---|---|
| symbols | 135,746 | 136,165 |
| calls resolved / total | 209,831 / 243,794 | 214,703 / 248,638 |
| type references resolved / total | 80,442 / 117,066 | 82,273 / 120,023 |
| embeds resolved / total | 668 / 678 | 668 / 678 |
| files flagged with syntax errors | 220 (+3 unparseable) | 5 |
| full extraction | 2.90 s | 2.14 s |

The symbols only V 0.5.2 has are its pseudo-imports (`builtin.closure`,
2,042), nameless declarations from its parse failures, and generic receivers
it spelled `Arc<T>` where every other id uses `Arc[T]`. The ones only V3 has
are other platforms' declarations, the three files V 0.5.2 could not parse,
and declarations V 0.5.2 lost to syntax it did not know. The 5 flagged
files are in `x/multiwindow` (methods defined in more than one `$if` branch,
which keeping every branch makes duplicates) and two test fixtures. Inline
assembly for another architecture parses fine but is reported as unsupported
by the backend unless `prefs.supports_inline_asm` is set, which the extractor
does, so the flagged list doesn't depend on the host.

Under V3, `import graphify` in `cmd/` in a worktree under `.claude/worktrees/`
resolved to the main checkout's files, not the worktree's; `graphify/alias.v`
fixed that (§9).

Imports are resolved (`resolve_import` in backend_common.v, October 2026): V3
records the path as written, so `import helper` in `vlib/v/tests/x` was just
`helper`, ambiguous among the many test modules of that name. The lookup
follows V3's order (the nearest v.mod's root, the importing file's
directory, `vlib`, then ancestors) but only inside the extracted tree, so it
stays host-independent, and names the module below `vlib` (`v.tests.helper`,
`os`) or below the tree's root (`cmd.tools.vpm.test_utils`). It corrects
V 0.5.2's nearest-first walk, which took `import rand` in `vlib/crypto/...`
for `crypto.rand` and `import json2` for `x.json2`. On vlang: 23 fewer
unresolved calls and 7 fewer unresolved type references; extraction 0.4 s
slower (2.8 s). The Mac and Windows graphs were still identical after it.

Signatures are written as V 0.5.2 wrote them (October 2026): each module
qualifier in a type, wherever it sits, becomes the module's resolved path
(`[]flat.NodeId` -> `[]v.flat.NodeId`), a type from a selective import is
qualified the same way, and a function type is `fn (...)`. On vlang the
signatures that differ fell from 10,312 to 1,036, and those are almost all
V 0.5.2's errors, which V3 doesn't copy: 362 function-type aliases it wrote
as `type X = X`, 225 variadics without their `...`, 41 generics in the old
`<T>` spelling, signatures missing their return type or parameters, `mut x
&T` written as `&&T`, and module qualifiers it left as written (`color.RGBA64`
for `image.color.RGBA64`) or named by its own import resolution. Fixed-array
sizes differ in 27, because each parser substitutes some constants
(`[node_payload_max_chunks]` is `[4096]` in V3) and neither matches the
source exactly; and 7 module symbols show the declared module name where
V 0.5.2 showed the directory's.

Line numbers follow V 0.5.2's (October 2026): a function's `end_line` is the
last line of its header, the line of the `{` that opens its body, and a
script's `main` spans its first statement to the end of its last (V 0.5.2
said line 1 to line 1). Of 479 symbols whose lines still differ on vlang,
the rest are V 0.5.2's errors or deliberate: its end lines run past a
generic header, a `&[]T` return type or a body-less declaration into the
next one; a module's line is the `module` keyword's where V 0.5.2 gave the
attribute above it (159 files start with an attribute); a declaration
repeated in several `$if` branches is listed at the first, since V3 keeps
them all; and a struct field's end line covers a default value spanning
several lines.

Imports V's parser implies (October 2026) are recorded by both extractors as
import symbols signed `import m (implied)`: `builtin.closure` for an
anonymous function, `sync.threads` for `spawn` or a `thread` type, `sync` for
channels, `<-`, `shared`, `lock` and `select`, `math` for `**`, and the
`embed_file` and `debug` preludes. V 0.5.2's come from its parser's
`auto_imports`; V3's from the same syntax in the flat AST
(`extract_implied_imports`). On vlang V3 finds 1,235 to V 0.5.2's 1,829: it
doesn't count an `it` expression such as `a.map(it * 2)` as a closure (602),
which compiles inline, nor a variable named `shared` (5), and it adds 13 in
code V 0.5.2 didn't see. The resolver ignores implied imports for
visibility, since a file can't name anything through one; counting them had
left 160 calls such as `ch.close()` unresolved in V 0.5.2's graph.

Mapping notes, for whoever moves this forward: methods are `fn_decl`s whose
value is `Recv.name` with the receiver as the first `param`; a static method
is `T@static@f` (graphify's `T__static__f`); a body-less V declaration in a
`.c.v` file is a `c_fn_decl` like `fn C.puts`, with the `C.` dropped, so only
the source line tells them apart; an embedded struct is a `field_decl` named
by its type as written; V3 records no visibility, so `pub` is read from the
source line and a field's from the nearest access label; an error diagnostic
has an empty severity.

It became the default on 7 October 2026, once its tests passed on all three
OSes in CI and the remaining differences from the V 0.5.2 extractor were
either fixed or recorded above as that extractor's errors.

Mac and Windows graphs of vlang `abcebfc16d` were compared in October 2026:
same 136,165 symbols, 3 edges apart. Each difference depended on the host and
is fixed for both extractors where it applied: directories are walked in
sorted order (the first of two same-id declarations wins, and `os.ls` order
differs between APFS and NTFS: 1,734 symbols took another file's line or
signature), the graph is assembled in file order whatever the cache held,
V3's anonymous struct names (which embed the absolute path) become
`_VAnonStructN`, inline assembly for another architecture isn't flagged, and
`@[if cond]` guards are blanked before V3 parses, since it drops a guarded
body when the condition is false on the host (79 calls on vlang). The rerun
then matched in every edge and all but one symbol: a `const` inside a
file-scope `$match @OS`, which V3 resolves for the host even with every `$if`
kept. The extractor now writes `$match @X` as `$match mut @X`, which makes
the parser build the `$if` chain and keep every branch (3 consts on vlang).
V 0.5.2's extractor records nothing declared inside a file-scope `$match`.

The spike's probe programs were not kept; the method above is enough to repeat
it.

## 7. Publishing, degraded extractions, and manifest detail

A full three-way reconciliation between a common-base graph, another
branch's overlay, and the graph rebuilt from a merged commit is not needed.
Git already reconciles the *source*; the graph is derived only from current
source plus the extractor, so anything another branch contributed that
survived the merge is already reachable from current source, and anything
that did not survive is correctly excluded by the rule that the graph must
not retain symbols whose source is gone. The one real gap — a file that
fails to extract on the current commit — is already covered by the
incremental cache's own prior result for that file, not by another branch's
graph.

**Done (commit `22023d8`).** The three narrower gaps this section identified,
plus the audit command, are all implemented:

- **`graph.json` publishes atomically.** `save_graph` writes to a temp file
  and publishes it with `atomic_replace`. Windows needed real attention:
  `os.rename` FAILS outright there when the destination already exists
  (verified against the actual Windows C runtime), so Windows publishes via
  `MoveFileExW`/`MOVEFILE_REPLACE_EXISTING`, a genuine single-operation
  replace — `os.mv`'s fallback (copy then delete the source) would have
  reintroduced the exact torn-read window this exists to avoid.
  It fails while a program has `graph.json` open, so a publish waits up to 2 s
  for a reader, and a graph is opened so that a program started meanwhile (the
  MCP server's extract) does not inherit it and block its own publish.
- **A file that fails to parse now falls back to its last successful
  extraction, marked stale**, instead of silently vanishing from the graph.
  `CacheEntry` gained a `stale` flag; `stale_fallback_for`/`fresh_reuse_of`
  in `graphify.v` decide when to serve it and when to clear it (a hash match
  against current content directly reverifies the file, clearing `stale`
  even if it was previously carried forward). Both places in
  `build_graph_resilient` that used to drop a file's symbols outright — a
  crashed worker, and a listfile write failure — use this now.
- **`manifest.json` records `binary_hash`, a best-effort `source_commit`,
  and `failed`/`stale` file lists**, via a new `ExtractReport` threaded from
  `build_graph_resilient` through `write_bundle`.
- **`graphify diff <old.json> <new.json>`** lists symbols in `old` missing
  from `new`, grouped by file, classified from `new`'s manifest as
  parse-failed / stale / file-removed / symbol-specifically-missing — this
  is the audit trail, and it does cover losses beyond a merge, such as a
  walker or skip-list change.

The stale-carry-forward *wiring* inside `build_graph_resilient` is tested
through a real child process that dies partway through its batch. The test
passes a stand-in worker as `worker_exe`, a small V program the test compiles
with `@VEXE`. It copies each file's canned worker line to the output and panics
on `crash.v`, so the extract's own spawn, harvest and recovery run unchanged,
on every platform. It checks three things: a crashed file carries its last
extract forward marked stale, a file queued behind the crash is parsed in the
next wave, and a file that crashes on its first sighting has no symbols and is
not stale. Breaking the carry-forward makes the test fail.

## 8. Extraction depends on the build host's OS and architecture

Resolved in October 2026 by the V3 extractor, which keeps every branch of a
platform conditional (`extract_v3` sets `preserve_comptime_conditionals`; see
the end of this section); CI checks that the Mac, Windows and Linux graphs
match. The "Consequences" and "Options" below are from the V 0.5.2 extractor,
since removed, and no longer apply.

The same vlang commit can extract to different graphs on different hosts.
Compared on vlang `1b4ecb9c05` (October 2026), an arm64 Mac against an x86_64
Windows machine, after symbol ids were made independent of the working
directory (`5170207`) and extraction began recovering past syntax errors
(`b2f253b`): of 132,735 symbols found on both, none differ in id. What remains
is 3 import symbols and 11 call edges, all inside `$if darwin` or
`$if windows` blocks, plus one file, `vlib/net/http/util.v`, that only the Mac
reports as having a syntax error, in its Windows-only branch.

An earlier comparison (vlang `d2a18d9`, September 2026: 108,812 versus 108,848
symbols) attributed most of its gap, 37 more symbols on x86_64 in five
inline-assembly tests (`vlib/v/slow_tests/assembly/*.amd64.v` and `*.i386.v`),
to the CPU architecture. That was mistaken. V 0.5.2 cannot parse those tests'
asm syntax on either host, and before `b2f253b` each host's parser stopped at
its first error, at different points. With recovery both hosts read all 16
such files in full and extract the same symbols from them. The architecture
played no part beyond where the parser happened to stop.

Host dependence now comes only from platform conditionals. Extraction parses
with preferences from `pref.new_preferences()` (`extract_prefs` in the V1
`backend_v.v`, since removed), which default the target OS and architecture to the host's,
and the V1 parser evaluates conditionals against them at parse time: a
top-level `$if` whose condition is false for the target is skipped
(`comptime_skip_curr_stmts` and `skip_scope()` in V 0.5.2's
`vlib/v/parser/if_match.v`). That holds for architecture conditions such as
`$if amd64` as well as for OS conditions.

Graphify's own extractor used not to descend into top-level `$if` blocks, so
a declaration inside one was missing on every host, not only on the platforms
where the condition is false. (Imports were unaffected: the parser collects
those itself.) Fixed in October 2026: `top_level_decls` in `backend_v.v`
flattens the branch the parser kept into the file's top-level statements. On
vlang `414f15fb7b` that added 180 symbols in 25 files (functions, methods,
constants, structs, enums and fields; an earlier count of 16 covered functions
only) and lost none. One id changed form: three test files each declare `ret`
inside a top-level `$if`, so it is now split per file by the usual collision
disambiguation. The fix makes the platform difference below somewhat larger,
since declarations in a taken branch now appear on the hosts that take it
instead of on none.

Consequences:

- graphs in a store shared between machines differ by platform, even after
  symbol ids were made independent of the working directory (`5170207`);
- `graphify diff` across two machines' graphs reports symbols as missing that
  are only another platform's code;
- the difference is small for vlang today (3 symbols and 11 edges between the
  Mac and Windows), but grows with the amount of platform-specific code in a
  project.

Options:

- pin the target OS and architecture in the parser preferences, so every host
  extracts one canonical view. This would be deterministic but omit code that
  only exists for other platforms, and it is not known to work in V1 (see
  below);
- extract every branch of each platform conditional. V3 supports this
  (`preserve_comptime_conditionals`, measured below). V1 does not: see the
  experiment below.

**V1 has no usable keep-all-branches mode (checked October 2026, vlang
`414f15fb7b`).** V 0.5.2's parser skips false top-level `$if` branches unless
`is_fmt` (set for `vfmt`) or `output_cross_c` (`-os cross`) is set, so both
were tried as extraction preferences, against V3 as ground truth: V3 in
preserve mode finds 2,254 symbols that its default mode does not, the code
other platforms see, and today's graph has none of them. Formatter mode
captured 48 of the 2,254, lost 62 real symbols (44 of them functions) and
added 22 that V3 does not find; cross mode captured the same 48, lost 101
(mostly struct fields) and added 8. Both only pick up some platform-gated
imports, and both change parsing elsewhere.

Overriding the target OS in V1's preferences also does not behave like a
different host. In a fixture with `$if windows { import winonly }` and
`$if macos { import maconly }`, the Mac with the target OS set to `windows`
still resolved to `maconly`, and combined with formatter mode it lost
`winonly` again. This was observed, not root-caused. It means cross-host
behavior can only be verified on a real second host, and that pinning the
preferences would need such a check before being relied on.

Host independence therefore belongs to the V3 port (§6) rather than to the V1
path.

**The V3 extractor is host-independent (verified October 2026, vlang
`abcebfc16d`).** Built with `-d graphify_v3` and extracted on the arm64 Mac
and the x86_64 Windows machine, the two graphs have the same 136,168 symbols
and 498,034 edges, field for field, and the same 5 flagged files; only
`root`, the binary hash and the timestamp differ. Getting there took the
fixes listed in §6: every `$if` and `$match` branch kept, `@[if]` guards
blanked, inline assembly for another architecture not flagged, anonymous
struct names without the path, and files walked and assembled in sorted
order. The last also applied to the V1 extractor, whose graphs differed
by platform conditionals as described above; it was removed in `33a6ee1`.

**V3 resolves this (October 2026, §6).** V3's parser has a
`preserve_comptime_conditionals` preference, and `extract_v3` sets it. Every
platform branch is kept, inside `comptime_if` nodes that carry the condition
text (`windows`, `macos`), so the graph does not depend on the host, and
Linux-only code is in it: the vlang extract has 1,667 symbols in `*_linux*`
files. The graph did not then record which platform a declaration belongs to;
§12 added that (`Symbol.build`, `Edge.build`).

The effect is larger than the Mac/Windows comparison suggests. On the Mac,
V3's default mode hides 892 functions, 205 structs, 863 fields and 19,030
calls in vlang compared with preserve mode, mostly Linux-only code (X11,
Wayland, `sapp_wayland_linux.v`). Today's V1 graph matches V3's default mode
on those files. Linux-only code is therefore missing from graphs built on both
the Mac and Windows, and can never show up in a comparison between the two.
Preserve mode parsed all 7,467 files without crashing, and no file had fewer
functions than in default mode.

With every branch kept, V3 reports a method declared once per branch as a
duplicate method: `$if darwin { fn (b B) f() } $else { fn (b B) f() }`, or under
`$if d3d ? {}` and `$if !d3d ? {}`. Both copies are read and calls to them
resolve, but the file was listed as `partial`. `extract_v3` now passes over
that error when each copy is in another branch of a condition than the rest
(`method_branches`), and reports it as before when two copies can be compiled
together. On vlang (adea615a6b) the three `vlib/x/multiwindow` files it flagged
leave the `partial` list, and `graph.json` is unchanged byte for byte. A file of
nothing but comments, `vlib/v/slow_tests/acommentedmodule/commentedfile.v`, gives V3
no file node and no error; it declares nothing and V builds it, so it is no longer
`partial` either (`only_comments`). What remains is the checker fixture whose error is
its point, `module_alias_started_with_underscore`.

**The declaration shown is the host's (October 2026).** A function declared once per
platform, as `os.ls` is in os_nix.c.v and os_windows.c.v, is one id, and the index shows
one of its declarations (`shown_before`). Between files of one backend that was the later
in the graph, so on macOS `get_node`, `get_body` and a call's location went to
os_windows.c.v. A file that this host compiles now comes first, then a `_default` one,
which V compiles only when the OS has no file of its own, then one for another OS or
architecture, as V itself decides (`pref.file_has_incompatible_target_suffix`, in
`host_rank`). This is the index's choice, made when a graph is read, so graph.json is
unchanged and stays the same on every host. On the V compiler's tree, on macOS, 612 of
the 3,789 shared ids are shown from another file, 592 of them from one macOS doesn't
compile; 84 are still shown from such a file, having no copy for macOS.

## 9. Building inside a git worktree compiles the main checkout (fixed, October 2026)

`cmd/cli`, `cmd/mcp_server`, and `cmd/hooks/graphify_hook.vsh` all `import graphify`.
V3 looks for an imported module beside the importing file, then at the
project root (the nearest `v.mod`), then in vlib and `~/.vmodules`, and last
in each directory above the importer (`resolve_ancestor_module_path` in
`vlib/v/driver/driver.v`). graphify's sources are the project root itself,
not a `graphify/` directory in it, so only that last walk found them, and it
took the first directory named `graphify` above the program. Claude Code
worktrees live at `.claude/worktrees/<name>/`, so from a worktree that was
the main checkout: every binary built there silently contained the main
checkout's code. A checkout in a directory with any other name, and no
`graphify` above it, didn't build at all.

`graphify/alias.v` makes the project root resolve to itself:

```v ignore
@[alias: '@VMODROOT']
module graphify
```

V checks for a module alias at the project root before vlib or the walk up, and
`@VMODROOT` is the checkout holding `alias.v`, so `import graphify` now
means the checkout being built, whatever its directory is called. CI builds
a copy of the checkout from inside the main one, the worktree layout, and
fails if any graphify source comes from outside it. `v -print-v-files
cmd/cli` shows which sources a build uses.

Still true: `v test .` from the main checkout also descends into
`.claude/worktrees/` and runs every worktree's copy of the tests, each against
whatever commit that worktree has checked out. Since `77742d7` and `e48a80c`
those copies no longer race on shared temp directories, but their results
describe stale code; the main checkout's own result is the line for
`graphify_test.v` at the root. (With V 0.5.2, `v test graphify_test.v`
tested just that file; V3 compiles a file given that way on its own, without
the rest of the module, so it fails.)

## 10. Calls into vlib and ~/.vmodules from a project outside the V tree (done, October 2026)

A project is extracted on its own, so the modules it imports from vlib and
`~/.vmodules` are not in its tree, and nothing they declare can be resolved to.
Measured October 2026 with the current extractor:

| Project | Files | Unresolved calls | Unresolved type references |
|---|---|---|---|
| `~/.vmodules/gui` | 343 | 2,201 of 11,990 (18%) | 1,377 |
| vebidor | 95 | 850 of 2,273 (37%) | 397 |
| vglyph | 68 | 508 of 1,689 (30%) | 176 |
| vxui | 53 | 611 of 1,433 (43%) | 416 |
| graphify | 27 | 936 of 2,546 (37%) | 360 |

On the V tree itself it is 268 of 304,579 (0.09%). The top unresolved callees in gui
are `panic`, `contains`, `trim_space`, `msg`, `error`, `starts_with`, `os.join_path`
and `time.now`, and `string` itself is an unresolved type reference 1,159 times:
builtin declares it as a struct, and builtin is not in the tree. Each miss also
breaks the receiver inference after it (`x.trim_space().split(',')`).

The upper bound, measured by extracting a tree that holds the project and all of
vlib (and vglyph for gui): gui's unresolved calls go from 2,201 to 12, 2,468 calls
resolve into the library, and no type reference stays unresolved; graphify's go
from 936 to 27, most of the 27 an artifact of that tree's layout.

### Design

**Which declarations.** The modules a project imports that are not in its tree,
looked up as V3 does after the project: `$VROOT/vlib/<path>`, then
`$VMODULES/<path>` (`~/.vmodules` by default), followed through each loaded
module's own imports, plus builtin, which every file imports. A module is the
`.v` files directly in its directory, without `_test.v` files; every platform
file is read, as for the project. VROOT is the `VROOT` environment variable, or
the directory of the `v` on PATH when it holds `vlib/builtin`. Nothing is loaded
for a module that the project's tree has, so extracting the V tree itself loads
nothing. For gui that is 92 vlib module directories and 879 files, for graphify
35 and 448; a cold extract of the whole V tree takes about 6 s, so the closure
costs well under a second, and it is cached like the project's files.

**How they get into resolution.** Library files are parsed by the same workers
and cache as the project's, before `disambiguate_ids` and `resolve_edges`. Their
symbols and their `embeds` edges and the `references` of their signatures, fields
and aliases join the project's for resolution, so `resolve_edges` and infer.v see
their declarations, return types, fields and embeds. Their `calls` edges are
dropped, and so are the `references` their bodies and initializers make (the ones
with lines, see "Types named in bodies" in §1): calls and type uses inside the
library are not the project's. A module from VMODULES is kept whole. `resolve_import` gains the same two lookups after the
project's, so a project's `import x.json2` is `json2` (vlib/x/json2 is an alias
directory) as it is inside the V tree; the library roots are part of the cache
envelope, since an import's name now depends on them.

**How ids line up.** A vlib file is extracted with VROOT as its root, so its rel
is `vlib/os/os.v` and its ids are `vlib.os.join_path`, `vlib.builtin.string`,
exactly as in the V tree's own graph. Imports already name vlib modules without
the prefix (`os`), and `import_names` and `import_reaches` already match
`vlib.os` to it. A `~/.vmodules` file gets the rel `vmodules/vglyph/x.v`, so its
ids are `vmodules.vglyph.Foo`, and `import_names` matches `vmodules.` as it
matches `vlib.`. The prefix keeps a library module apart from a project module of
the same name (`ui` in the project and `~/.vmodules/ui`).

**What goes into graph.json.** After resolution only the library declarations
the project's edges reach are kept, with their parents (a method's struct, a
module), in a separate `library` section: `{"roots": {"vlib": VROOT,
"vmodules": VMODULES}, "symbols": [...]}`. They are not in `symbols`. Measured:
431 for gui (10,257 project symbols) and 140 for graphify (926). Edges keep the
library ids as their `to`. Old readers skip the unknown key. The alternatives
were worse: putting library symbols in `symbols` makes `string`, `contains` and
`panic` the top hubs of `query`, `path`, the report, communities and the SVG
layout, lets `Index.resolve`'s unique-name fallback hijack or drop project
edges, churns `diff` as the project's stdlib use changes, and makes the hook
match `vlib/os/os.v` against project files; keeping only ids, with no
declarations, leaves `explain` and `get_body` nothing to show; and putting the
library under `roots` turns off the drift check and confuses `merge-graphs`.

**Consumers.** The index keeps library declarations apart (`lib_by_id`): they
label edges in `explain` and answer `get_body` (read from the library's root),
but never join traversal (`query`, `path`, neighbours), ranking (most connected,
communities, SVG and HTML) or name resolution, and `diff`, the skeleton and the
hook see only project symbols, as before. The report counts an edge into the
library as `library`, apart from `extracted` and `inferred`, so `unresolved`
stays an honest count of what the project's own names leave open. The manifest
records each library root with its commit (`git rev-parse` in VROOT) so a stale
note can say the library moved.

**Switch.** On by default when a VROOT is found; `graphify extract --no-library`
turns it off, and so does an empty `VROOT`. The in-process `build_graph` that the
tests and `skeleton` use stays without a library.

**Risks.** The `v` on PATH may not be the V the project builds with. A function
declared once per platform in vlib resolves to the shared id, as it does inside
the V tree. `get_body` on a library declaration reads the file the library has
now.

### What was built, and measured

As designed above (`library.v`, `build_graph_with_library`, `keep_reached_library`
in graphify.v), with these details found on the way:

- An id can be both the project's and the library's: a `fn C.name` binding both
  declare is `C.name` for each. The library's edges are therefore told apart by
  the file they were made in, not by their `from`, and such an id stays the
  project's. Copies of a library id, one per platform, are kept once, the one the
  index shows (`shown_before`).
- A function's `end_line` is the end of its header, and get_body finds the end of
  a body from the next declaration of its file, which the library section keeps
  only some of. A kept library declaration's `end_line` is set to the last line
  of its body at extraction, from all the declarations of its file
  (`with_body_ends`, `decl_end`).
- `~/.vmodules/vebidor` is a link to the vebidor checkout, so `import
  vebidor.webdriver` in vebidor's own examples was its own module, read again as
  a library, and its calls went to that copy. A VMODULES module whose real path is
  inside the tree is named by its path in the tree (`resolve_import`), and is
  never read as a library.
- A call in a field's default value, `bg Color = rgba(0, 0, 0, 50)`, was placed
  by module only through its struct: a field's site took the struct as its
  module. With `rgba` declared by gui and by vlib's gg and gx, that left it
  unresolved. A field's site is its struct's module now (`decl_mod`). It changes
  nothing on the V tree.

Measured with each project extracted on its own, against the extractor before
this change (vlang adea615a6b as VROOT):

| Project | Unresolved calls | Into the library | Library declarations kept | Cold extract |
|---|---|---|---|---|
| `~/.vmodules/gui` | 2,201 → 6 | 2,468 | 429 | 0.7 s |
| vebidor | 850 → 0 | 824 | 131 | 0.3 s |
| vglyph | 508 → 0 | 537 | 116 | 0.4 s |
| vxui | 611 → 7 | 707 | 164 | 0.3 s |
| vpm | 145 → 2 | 175 | 114 | 0.3 s |
| graphify | 970 → 2 | 1,311 | 144 | 0.3 s |

Unresolved type references go to 0 in each. No project edge loses its
target. The edges that change target were name matches to a project declaration
of the same name, checked by sample in each project: `s.split(...)` had gone to
gui's own `split`, `m.lock()` on a `sync.Mutex` to `gui.Window.lock`, `x.str()`
on a `json2.Any` to vebidor's only `str` (54 calls) and vxui's (44), `err.msg()`
to `VxuiErrorDetail.msg`, and `text_width` to gui's own where vglyph's is called.
The V tree's graph is the same byte for byte with the library on, off, and
before the change, since it imports nothing from outside itself.

Still open:

- `merge-graphs` keeps no library: the merged graph's edges into one name ids it
  doesn't have, so they count as unresolved there.
- A library file's syntax errors and crashes are not reported, and a library is
  re-read from the project's own cache, so two projects read vlib twice.
- The `v` on PATH decides which vlib is read. A graph's library section names the
  roots, and the stale note says when VROOT's commit moved, but not when a
  project builds with another V.
- A call inside a library generic function that an instance from the project
  makes (`arrays.map[T]` calling `T.str()`) is not recorded. That still holds for vlib
  at `4640b0a`; a module under `~/.vmodules`, kept whole, records it.

## 11. A project's graph layered on the V tree's

A project's graph (§10) holds the vlib declarations its calls reach, but not what they
call in turn, so a problem that goes deeper into vlib had to be followed in a second
graph by hand. A bug found in gui usually ends in gg, sokol or builtin.

### Design

**The join.** A project's library ids are the V tree's own (`vlib.gg.Context.draw_text`
in both), so the two graphs join without renaming anything. `layer_graph` (layer.v)
puts the project's symbols first, then each V tree symbol declared in a `vlib/` file
whose id the project doesn't have; the project's edges, then the V tree's edges from
those symbols, resolved by the V tree's own index first, so a raw name is resolved
among the V tree's declarations, not the project's. The project's library section
keeps only what the V tree doesn't stand in for: modules from VMODULES
(`vmodules.vglyph...`), and a vlib id the V tree's graph doesn't have. The V tree's
`cmd/`, `examples/` and tests stay out: a project calls vlib, nothing else.

**The project comes first.** Ids from the V tree are marked (`Graph.base`). An edge's
raw name is still resolved among the project's declarations only, as before, so a
name that is unique in the project stays linked although vlib has one too. A search
(`query`) seeds from the project's matches, and from the V tree's only when the
project has none; a name names the project's declaration before the V tree's. The
overview is the project's own report, with a line saying what it is layered on.
explain and the path tools treat both alike, which is what crossing the boundary
needs, and mark a V tree symbol `[library]`, as a library declaration was.

**Bodies and freshness.** A V tree symbol's body is read from the V tree's root, and
its drift check uses the V tree's file hashes. Each graph keeps its own manifest, so
the stale note is the project's and the V tree's, joined. The join is exact only when
the project read vlib from the checkout the V tree's graph is of, at the same commit:
the project's manifest names the library root and commit it read (§10), and the
note says when they differ from the V tree graph's root and `source_commit`.

**Which project.** The MCP server takes the V tree's graph as before and, with
`--projects <dir>`, a directory of project graphs (`<store>/<name>/graph.json`, as
`extract --store` writes them). It serves the project whose root holds its working
directory, the deepest such root, so a session in a worktree inside the project gets
the project's graph too; elsewhere, or in the V tree itself, it serves the V tree's
graph alone. A replaced graph.json of either is reloaded, as one was before.

**Extracting projects.** `graphify.config.json` gains `projects`, the roots to
extract. The update script extracts each project after the V tree when the project's
commit differs from its graph's `source_commit`, when graphify was rebuilt, when the
V tree moved, or when it has no graph yet. It doesn't pull a project: they are the
user's own checkouts.

### What was built, and measured

As designed (layer.v, `--projects` in cmd/mcp_server, `projects` in update-vlang-graph.vsh).
vlib's tests stay out with the rest of the tree's tests: a `_test.v` file, a platform's
`_test.c.v`, and the `tests`, `slow_tests`, `compiler_tests` and `testdata`
directories. Before that, gg's module symbol was shown from
`wayland_pipe_abi_test.c.v`.

Measured on gui and vebidor, each extracted against the vlang checkout its graph is of
(1e63d0f20e):

| Project | vlib declarations its calls reach | Missing from the vlang graph | Edges into them | vlib symbols layered under it |
|---|---|---|---|---|
| `~/.vmodules/gui` | 388 (and 41 from VMODULES, kept as library) | 0 | 3,845 | 69,888 |
| vebidor | 131 | 0 | 1,187 | 69,888 |

From inside gui, `shortest_path` from `gui.draw_rounded_image_batch` to
`vlib.sokol.sgl.v2f` is one query, and `get_node` on `vlib.gg.Context.draw_image` lists
its gui callers at their gui locations next to its own calls in gg. Loading and answering
three tools takes 1.4 s and 1.5 GB at most, against 1.6 s and 1.8 GB for the vlang graph
served alone, whose index holds all 163,000 symbols, not vlib's 70,000.

Still open:

- ~~A project's modules from VMODULES are layered only as the library declarations
  its calls reach.~~ Done, see below.
- ~~A worktree inside a project gets the graph of the project's checkout, as a
  worktree of vlang gets vlang's.~~ Done, see below.
- ~~Each session's server holds its own copy of the vlang graph, as one did before.~~
  Done, see below.

**The index is built once (October 2026).** Each tool call built the whole index
again, and some twice: on the V tree that was about 0.4 s a call, and the garbage
it left raised the server's peak memory with every call. The server now keeps the
index of the graph it serves (`cache_index`), rebuilt when a graph.json is replaced.
Loading the vlang graph and answering ten typical calls went from 4.6 s and 2.75 GB
to 0.8 s and 1.0 GB (gui layered: 2.7 s and 1.75 GB to 1.0 s and 1.25 GB), with the
same answers byte for byte. A module, whose symbol each of its files declares, is
shown from one of its own files rather than the last one read, which was often a
test (`vlib.gg` from `wayland_pipe_abi_test.c.v`): `shown_before` puts a non-test
file first.

**Modules from VMODULES, whole (October 2026).** A module the project imports from
VMODULES was kept only as the declarations the project reaches, so a traversal from
gui stopped at vglyph as it had stopped at vlib. It is now kept whole when the project
is extracted, with its own edges, calls included, resolved as the project's are
(`keep_reached_library`); the MCP server layers it under the project with vlib
(`layer_graph`). This is the module the project builds against, at the version
installed, with the library's ids, so it needs no graph of its own: a clone being
worked on, `~/repo/vglyph`, has its own project graph. vlib is still pruned to what is
reached, and the V tree's graph stands in for the rest. The project's report counts
its own edges only.

Kept whole, vglyph showed that a VMODULES module's own submodule wasn't read:
`import accessibility` in vglyph names `vglyph/accessibility`, which V finds beside the
module's v.mod, but the library looked only in vlib and at the top of VMODULES, so
`ts.am.commit()` on an `accessibility.AccessibilityManager` resolved by locality to
`TextSystem.commit` itself. Such an import is now resolved beside the importing
module's v.mod first (`vmodules_own_import`, in library.v). A test fixture whose
VMODULES directory was named `vmodules`, as the rels are, had hidden it: the files'
paths ended in their rels, so they were taken for the tree's.

On gui, the only one of the five projects that imports from VMODULES: the library
goes from 429 to 1,680 declarations (vglyph and `vglyph.accessibility` whole), with
3,557 edges of vglyph's own, none of them unresolved calls (6 before the submodule
was read); graph.json from 5.1 MB to 5.8 MB. gui's own edges are unchanged. One
`shortest_path` goes from `gui.renderers_draw` through `vglyph.TextSystem.commit` to
`vglyph.accessibility.AccessibilityManager.commit`, or through
`vglyph.Renderer.commit` to `vlib.gg.Image.update_pixel_data`.

**A worktree's own graph (October 2026).** A session in a git worktree got the graph of
the checkout, so what its branch had added or changed was missing or out of date, in
the code being worked on. The MCP server now finds the worktree it starts in
(`worktree_graph`, in worktree.v): one of a project in the store or of the V tree,
told by its repository (`git rev-parse --git-common-dir`), inside the checkout or
beside it, with the project's root at its place in the worktree for a project in a
directory of its repository. It extracts the worktree with the CLI beside it into a
store of its own (`worktree_store`, under the user's cache directory), seeded with
the checkout's `.gf_cache.ndjson`, which is keyed by each file's text, so only the
files the branch changed are parsed, and serves that graph, layered as the project's
is, in place of the checkout's. The extract runs in a thread of its own; the
checkout's graph is served, with a note, until it is there. The worktree's commit
and the size and time of each V file git reports as changed (`worktree_state`) are
looked at on a tool call at most every two seconds, and a change starts another
extract, so the graph has edits not yet committed. A store whose worktree is gone is
removed when a server starts.

Measured on vebidor (1,273 symbols) layered on vlang: a warm extract of the worktree
takes 0.5 s, and is done before the vlang graph is read, which the server starts it
ahead of, so the worktree's graph is the first served; gui's takes 0.5 s, and the
whole V tree's 6.2 s, in a process of its own peaking at 2.2 GB. A session with one
edit made during it, so served twice, peaked at 1.65 GB, against 1.36 GB for the same
session in the checkout. The graph served before is let go before the next is built
(`gc_collect`), which took about 0.1 GB off that.

**The session's directory is the client's root (October 2026).** The server took its
working directory for the session's, but the Claude desktop app starts a server in the
project's own checkout (`CLAUDE_PROJECT_DIR`), not the worktree a session is in, so no
real session got its worktree's graph; the tests and the measurements above started
the server in the worktree. The app does say where the session is: its `initialize`
declares `roots`, and its answer to `roots/list` is the session's directory,
`file:///…/.claude/worktrees/<name>`. The server now asks after the handshake, and
again on `notifications/roots/list_changed`, when the client declared roots, and on an
answer that names another directory chooses the project and worktree again from it
(`session_dir`, in cmd/mcp_server/main.v); the next tool call serves what that chose, reading
the base again only when it is another graph.json. A client without roots keeps the
working directory, as before.

**On V's `mcp` module (October 2026).** The server's JSON-RPC was its own; it is now
`vlib/mcp`'s, which brings the 2026-07-28 revision, `server/discover` among it (Claude
Code 2.1.299 sends it before `initialize`; the old server answered -32601), and the
standard error codes. A 2026-07-28 client has no session to be asked for its roots in,
so the first tool call asks for them through its result (MRTR, `require_roots`). Over
stdio the module can't ask a 2025-11-25 client itself: no handler sees a notification,
so nothing knows the handshake is done or the roots changed; the `roots/list` that
`Server.list_roots` sends is queued until the module has answered the next message the
client sends; and `list_roots` blocks, so a tool handler calling it waits for an answer
that the loop running the handler would have to read. So the server sat between the
client and the module (`tap_stdin`): the client's messages reached the module through a
pipe put on fd 0, and the tap asked for the roots and took the answer, as the server
did before. vlang/v#30940 fixed the module: a `notification_handler` sees each of the
client's notifications, and a request from another thread is written at once. The
server now asks with `Context.list_roots` from a thread its handler spawns
(`ask_roots`), and the tap is gone. Tool results are the same, and so is what the session allocates (4.26 GB
over a run of 42 tool calls on the vlang graph, against 4.26 GB). The run's peak was
1.45 GB or 1.57 GB from one run to the next, with either server: the graph read leaves
0.7 GB of garbage that the first calls added to before the collector ran. One collection
before the first call (`gc_collect`) keeps it at 1.45–1.49 GB.

Still open: two sessions in one worktree extract into one store, each its own extract,
when no one daemon serves both (one daemon keeps one App per directory, `Daemon.apps`,
so its sessions share one); and a worktree of a project the store has no graph of gets
none, as before.

**One daemon for every session (October 2026).** Each session's server read vlang's
graph and built its index, about 1.1 GB a session, so a few sessions took several GB
for the same graph. Each server now relays its tool calls to one daemon
(cmd/mcp_server/daemon.v), over a Unix socket in the user's cache directory, one line of
JSON each way: the session's directory, the tool and its arguments, then the text
and whether it is an error. The first server to find none starts `graphify-mcp
--daemon`, which leaves the client's process session (`setsid`; on Windows, which has
none, a copy of the binary started as a detached process, `daemon_windows.c.v`), so that it outlives
the server, and closes the descriptors it got from it, a copy of the client's stdin
among them. It keeps an App for each session's directory, made on the first call
from there, and the base graphs they share (`BaseCache`): a graph is indexed once,
and a copy of it, each App's and the one each layered graph reads, shares that index
(`cache_index` now builds only once). One call runs at a time. The server keeps the
roots and the protocol; the daemon does what an App does, worktree extracts included.

The socket is named after the server's binary (its size and time) and what it
serves, so a rebuilt server starts a daemon of its own, and the old one exits once
no server is connected; any daemon exits after `daemon_idle()` with none. A server
whose daemon has gone starts another, and reads the graphs itself if it can't.

Measured on the V tree with the five projects and graphify: a relaying server is
12 MB; the daemon is 1.0 GB with the base read and indexed, and 0.3 GB more for each
session's layered graph, 3.0 GB with six; six servers each reading their own took
about 7 GB. A call to a daemon already running took 0.04 s.

Three things V's library did that had to be worked around: a `unix.StreamListener`
blocked in `accept` whatever its accept timeout (the daemon waited with
`wait_for_accept` first), a `unix.StreamConn` reads with a 30 s timeout by default
(a quiet session would have lost its connection), and a File from `os.open_append`
had `fd` 0 (the daemon's log was opened with `os.open_file`). vlang/v#30944 and
#30945 fixed the first and the last, and the daemon now uses `accept` and
`open_append` as they are; the read timeout is still set to `time.infinite`.

**A layer falls through to the base's index (October 2026).** Each layered graph
copied vlang's 69,000 vlib symbols and the edges from them, and indexed all of it,
about 0.3 GB a session. A layered graph now holds the project's symbols (and the
modules' from VMODULES) and an index over them only. Its index falls through to the
base's (`Index.under`) for the vlib declarations under the project: an id the
project doesn't have, with a copy in a vlib file that isn't a test. Lookups go
through accessors that see both (`symbol`, `has`, `named`, `neighbors_into`,
`edges_of`). A walk of the symbols (`find`, `resolve_one`, `get_body`) goes through
`all_symbols`, which yields them in the order the copied graph had. What a
lookup can't tell at a glance is worked out once per base and shared by every layer
on it (`Layer`, in layer.v): the set of layered ids, where the layered symbols are,
the copy shown for an id whose preferred copy is a test, and a name's ids in the
order of their first vlib copies. What only a layer has is small: its own index,
the base's edges into the project's library, and the exact vlib-side neighbours
of each declaration a vlib edge links to a project declaration of the same id
(`Index.fix`). The base's adjacency doesn't record direction, so it can't drop
the edges of the vlib declaration a project one shadows.

Answers are the same byte for byte. On ~2,700 lines of output per project
(`get_node`, `get_neighbors`, `get_body` and `shortest_path` on 25 of its symbols
and 12 of vlib's, `query_graph` breadth- and depth-first, and `overview`), gui,
vebidor, graphify and vxui each layered on vlang give the same text as before.
The daemon with the base loaded and four sessions (gui, vebidor, graphify, vxui)
is 1.18 GB, against 2.26 GB before. The first layer takes 0.11 GB: the shared
`Layer` and what reading gui's graph leaves. Each further layer takes a few MB:
the next three took 16 MB together, against 0.32–0.37 GB each before.

## 12. Code that only some builds compile (design, October 2026)

The benchmark (bench/compare, Q3) asked for every route from `http.get` to
`net.dial_tcp`. Ten of them exist only under `-d use_openssl`, and
`shortest_path` showed none. Only a grep run found all ten.

### What the graph has today

The graph already has every build's code. `extract_v3` keeps both sides of each
`$if` (§8), and every file is read, `ssl_d_use_openssl.v` as well as
`ssl_notd_use_openssl.v`. What it lacked, before PR 1 and PR 2 below, is two things
(since then a build is recorded, a `_d_`/`_notd_` file counts as a platform file, and an
alias is followed in each build's world, `build_worlds`; `platform_variants` itself still
leaves out methods):

- **Which build a declaration or call belongs to.** Nothing records it. A symbol's
  id is the same in both files (`vlib.net.ssl.SSLConn`), and the index shows one
  copy (`shown_before`). Between two files of the same rank, the later one wins,
  so here that is `ssl_notd_use_openssl.v`.
- **Resolution through every variant.** `ssl.SSLConn` is an alias, to
  `mbedtls.SSLConn` in one file and to `openssl.SSLConn` in the other. A call
  such as `conn.connect()` in `socks5_ssl_dial` is resolved through the alias the
  index shows, so it links to mbedtls's `connect` only. openssl's `connect` and
  `dial` are in the graph, with their calls of `net.dial_tcp`, but nothing calls
  them. `platform_variants` already links a plain call to each platform copy of a
  function. However, it doesn't count a `_d_`/`_notd_` file as a platform file,
  and it leaves out methods and aliases.

On vlang `417c85b1ec`:

- 1,785 ids are declared in more than one file:
  - 965 by OS-suffixed files;
  - 498 by `_d_`/`_notd_` files;
  - the remaining 322 by test files and `cmd/tools` programs, which isn't a build
    question.
- 13 aliases point at different types in different files: the three `net.ssl`
  ones, `clipboard.Clipboard`, `picoev.LoopType`, `termios.TcFlag` and `Speed`,
  `builtin.FnGC_WarnCB`, and five in tests and `x.multiwindow`.
- File names use 19 `-d` flags. `$if x ?` uses over 100, led by
  `gg_multiwindow` (239), `ownership` (149), `arm64` (68) and `gcboehm` (52).

### Option A: a graph per build

Extract once for each set of flags, for example the default build and
`-d use_openssl`, and let a session (or a tool argument) choose which graph to
use.

- For: each graph is exact for its build, and nothing in the resolver changes.
- Against:
  - Extraction would have to pick a side of each `$if`, which `extract_v3` stopped
    doing in §8.
  - Each build costs a full extract of vlang's 8,917 files, a full graph on
    disk, and about 1.2 GB in the daemon while it is loaded.
  - With over 100 flags, which builds to extract is a guess. Covering just the
    file-name flags would take 19 or more extracts.
  - A question that spans builds needs one call per graph and a merge by the
    agent. Q3 needs that: list every route, OpenSSL's included.
  - The graph would depend on build settings again, where CI now checks that
    every host gives the same graph.

### Option B: one graph, with each build's code marked

Keep the one graph and add what it lacks:

1. **A build condition on each declaration** (`Symbol.build`). It is taken from
   the file name (`_d_use_openssl` gives `use_openssl`, `_notd_use_openssl`
   gives `!use_openssl`, and `_linux` gives `linux`, following
   `pref.file_has_incompatible_target_suffix`), combined with the top-level `$if`
   branches the declaration is inside (`comptime_branch` already builds that
   path, for `method_branches`). Empty means every build.
2. **A build condition on each call edge** (`Edge.build`): the body `$if` branches
   the call is in. The walk already passes through `.comptime_if`, so it only
   needs to keep the path, the way `ctx.guards` does for type parameters. It goes
   in a new batch_proto field and into graph.json as `"build"` only when it isn't
   empty, the way `lines` is.
3. **Resolution through every variant.**
   - Count `_d_`/`_notd_` files as platform files.
   - Resolve an alias that has several targets to each of them.
   - Link a method call on such a receiver to each target's method, the way
     `platform_variants` links a plain call to each copy.
   - Each resulting edge carries its callee's condition.
4. **Showing it.**
   - `get_node` marks a declaration or call that only some builds have:
     `connect (vlib/net/openssl/ssl_connection.c.v:271) [-d use_openssl]`.
   - `shortest_path` keeps a route only if its conditions can all hold at once.
     A route needing `use_openssl` and `!use_openssl` is not a route.
   - Each route then says what it needs, `[-d use_openssl]`, and routes for the
     default build come first.
   - An optional `build` argument (`"use_openssl"`, `"windows"`) can come later,
     if the marked answers turn out to be too much.

- For:
  - one extract, one graph, and one daemon;
  - the graph stays the same on every host;
  - the 1,785 multi-file ids and the 13 aliases are all covered;
  - a question across builds is one call;
  - most of it reuses code that exists (`comptime_branch`, `platform_variants`,
    `ctx.guards`, `shown_before`).
- Against:
  - Edges are more numerous, and answers can show calls that no single build
    makes together. The second is limited by dropping routes whose conditions
    contradict each other.
  - Conditions joined with `&&` or `||` are only partly read. The plan is to keep
    them as text, and to rule out only the plain contradiction `x` against `!x`.
  - Like the platform copies today, an answer is about the code, not about one
    build. A reader who wants only the default build has to read the marks
    (step 4).

### Recommendation

Option B. A graph per build means going back on §8's host-independent extract,
and it multiplies the extract time, disk use and daemon memory by the number of
builds. It also can't answer Q3 in one call. B's pieces are mostly there, and
they can land in three PRs, each measured as before (the edge counts on the same
vlang tree, and the benchmark's Q3):

1. Steps 1 and 3: build conditions on declarations, and resolution through every
   variant. This alone makes openssl's `connect` and `dial` reachable, and Q3's
   ten OpenSSL routes appear.
2. Step 2: conditions on calls inside a body's `$if`.
3. Step 4: the marks in answers, and dropping contradictory routes.

### PR 1: build conditions on declarations, and calls through every variant (October 2026)

- **Build conditions.** Each declaration has a `build`: the condition, as a `$if`
  writes it, under which V compiles it. It comes from its file's name
  (`file_build`) and the file-scope `$if` branches around it (`top_level_builds`),
  joined by `&&`. graph.json carries it only when it isn't empty. `get_node`
  shows it, `[$if !use_openssl ?]`, and lists the declarations of the same id in
  other builds' files on an `other builds` line.
- **Calls through every variant.**
  - An alias with a different type in each build's file is resolved to each type.
    `resolve_edges` keeps every type an alias names (`alias_targets`). For each
    further type it makes a copy of `Infer` whose aliases name that type instead
    (`build_worlds`).
  - A method call whose name is a method of one of those types is inferred again
    in each copy. Where the answer differs from the default, the call links to
    both.
  - A call that never goes through the alias resolves the same in every copy, so
    it gains nothing: `mbedtls`'s own `connect` calls stay its own.
  - `_d_`/`_notd_` files count as platform files, so a call that reaches one copy
    of a renamed function reaches every copy.

On vlang `417c85b1ec`, against master:

- **Symbols:** 164,321 before and after, the same field for field, apart from
  `build`. 14,376 of them have one. The most common are `js` (1,868), `windows`
  (1,696), `gg_multiwindow ?` (1,489) and `linux` (1,370).
- **Edges:** 609,038 before, 609,109 after (72 added, 1 removed).
  - 65 of the added calls go into `net.openssl`, from `net.ssl`, `net.http`,
    `db.redis`, `net.websocket`, `net.imap` and `net.smtp`.
  - The rest are the `_notd_gcboehm` copy of `C.GC_gcollect`, and both copies of
    a wasm test's `abc`. Those two copies replace the raw, unresolved call that
    was the one edge removed.
- **Q3:** `shortest_path http.get net.dial_tcp` counts 10 chains, against 7
  before. The 3 new ones go through `openssl.SSLConn.dial`.
- **Cost:** extraction time and peak memory are unchanged, within noise
  (6.6–7.6 s, 2.35 GB).

### PR 2: build conditions on calls (October 2026)

- **Conditions on calls.** A call in a function body records the conditions of the
  `$if` branches around it, outermost first, joined by `&&`: `Edge.build`, written
  to graph.json only when it isn't empty.
  - The walk passes the conditions down in `V3CallCtx.builds`, the way
    `ctx.guards` carries the conditions on a type parameter.
  - The block of a `$if` takes its condition, and an `$else` its negation. An
    `$else $if` is a `$if` nested in the `$else`.
  - Each condition is read from the source, as a declaration's is (`build_cond`).
- **Conditions that pick no build.** A `$if` that tests a type (`T is X`, `x in
  [A, B]`) or a member of a value (`field.is_array` in a `$for`) picks no build:
  every build compiles one branch or another of it (`is_build_cond`).
- **One callee called more than once.** One edge stands for every call of its
  callee in a declaration, so its condition is that of any call site: `a || b`
  across two `$if`s, and empty, every build, once one call is outside any `$if`
  (`either_build`).
- **Brackets.** A condition with an `||` of its own is put in brackets beside an
  `&&` (`grouped_build`). PR 1 wrote `a && b || c` for `a && (b || c)`.
- **Display.** `get_node` marks a call that only some builds make, in both
  directions: `a (m/m.v:7) at line 27 [$if linux]`.

On vlang, against master:

- **Edges:** 618,154 before and after, the same apart from `build`. 12,378 of the
  313,536 call edges have one. The most common are `linux && sokol_wayland ?`
  (1,504), `windows` (1,446) and `darwin` (1,056).
- **Host-independence:** no condition names the host.
- **Declarations:** 150 conditions change, each now bracketed as it means:
  `darwin && (gg_multiwindow ? || x_multiwindow_render ?)`.
- **Cost:** extraction time is unchanged.

### PR 3: builds in routes (October 2026)

- **Routes in one build.** `shortest_path` keeps a chain of calls only if its
  builds can all hold at once. A route's builds are those of its declarations and
  of its calls, split into the terms joined by `&&` (`build_terms`). A route with a
  term and its opposite, `use_openssl ?` and `!use_openssl ?`, is in no build and is
  dropped as the walk meets it (`opposite_term`). As planned, only that plain
  contradiction is ruled out. `windows` against `linux` isn't.
- **Builds for calls through an alias.** A call that comes out differently in
  another alias world (PR 1) now needs the build of the alias declaration that
  names its callee's type. `net_ssl_do`'s `dial` is `openssl.SSLConn.dial` under
  `use_openssl ?` and `mbedtls.SSLConn.dial` under `!use_openssl ?`. Without this,
  the OpenSSL routes carried no build, because the condition sits on
  `ssl.SSLConn`, not on the call. A call that resolves by its unique name before
  the worlds are asked gets none.
- **Marks.** Each step of a route says the build its call and its callee need, ` [$if
  use_openssl ?]`. A route that needs one ends with `needs $if …`.
- **Default build first.** A route is the default build's unless one of its terms
  needs an option on the command line: a `-d` flag, `x ?`, or one of `option_terms`
  (`default_term`): `prod`, `debug` (`-g`), `test` (`v test`), `profile`, `autofree`,
  `nofloat`, `freestanding`, `prealloc`, `no_bounds_checking`, and the `js` and
  `native` backends. A term naming an OS, an architecture or a C compiler holds on
  a host's default build. The names V has beyond these, `wasm32` for one, are taken
  for the default build's. (Since 2026-10-24 `option_terms` also has `fast_math`,
  `apk`, `interpreter`, `es5`, `cplusplus` (a C++ compiler), and the WebAssembly
  targets `wasm32`, `wasm32_wasi` and `wasm32_emscripten`, which no host builds for
  unasked.)
  The default build's routes are listed first, then the others, each shortest first.
  The count says how many are the default build's. When routes of other builds
  don't fit among the 5 shown, a last line gives their builds, with how many routes
  each.
- The index keeps each declaration's build and each call's (`Index.builds`,
  `Index.call_builds`), so the walk doesn't scan the edges. For an id that several
  files declare, the build is either of theirs (`either_build`), and none when one copy
  has none.

On vlang `22b23697e8`, against master:

- **Edges:** the same, apart from `build` on 130 call edges: 63 gain
  `use_openssl ?` and 63 `!use_openssl ?`, and 4 add one of them to
  `macos || linux`. They are in `net`, `net.http`, `db.redis`, `net.websocket`,
  `net.imap`, `net.smtp` and `veb`'s tests.
- **Q3:** `shortest_path http.get net.dial_tcp` counts 10 chains, as before, and
  says 7 are the default build's. The 5 shown are all default-build routes. The
  last line gives the other 3 routes' builds: `use_openssl ?` (2) and
  `windows && !no_vschannel ? && use_openssl ?` (1). None of Q3's routes was
  contradictory.
- **Cost:** extraction time is unchanged (7.9–8.8 s for both). A path answer
  takes about 1.1 s from the CLI, as before.

### PR 4: the routes of another build that are long (October 2026)

PR 3 counted 10 chains from `http.get` to `net.dial_tcp` where the benchmark's key
(bench/compare/key.md) has 17: the 7 every build has, and 10 that need `use_openssl ?`.
The 7 missing were not a build problem. A route is listed only if it is at most
`call_path_slack` calls longer than the shortest, which was 3, and the OpenSSL routes
are the long ones: the shortest route has 5 calls, and they have 7 to 14.

- **`call_path_slack` is 10.** On vlang `22b23697e8`, `http.get` to `net.dial_tcp`:

  | slack | chains | default build's | other builds' |
  | --- | --- | --- | --- |
  | 3 | 10 | 7 | 3 |
  | 5 | 12 | 7 | 5 |
  | 8 | 16 | 7 | 9 |
  | 10 | 17 | 7 | 10 |
  | 13 | 17 | 7 | 10 |

  The longest route has 14 calls, 9 more than the shortest, so 9 is the least that
  finds all 17 (8 finds 16), and 10 leaves a call to spare. The 17 are the key's 17,
  one for one: the same functions in the same order of calls, the 10 others being 5
  under `use_openssl ?` and 5 under `windows && !no_vschannel ? && use_openssl ?`
  (one) or the same with `(cross ? || windows)` (four).
- **It is cheap to look this far.** The search took 430 of its 200,000 steps at slack 3
  and about 3,000 at 10, and a path answer takes the same 3 s from the `-prod` CLI
  (3 runs each: 2.8–3.6 s before, 3.0–3.6 s after). `http.fetch`, `http.download_file`
  and `http.post_json` to `net.dial_tcp` go from 10 chains to 17 as well, and
  `veb.run` to `join_path` from 6 to 11 (8 in the default build). The other pairs I
  tried, such as `os.walk` to `os.is_dir`, are unchanged. A search that is dearer is
  still stopped at 200,000 steps or 1,000 routes, and says so ("at least").
- **`routes` lists more.** With 7 default routes, the 5 shown never included one of
  another build, only a line naming their builds, so the 10 were counted but not
  there to read. `shortest_path` takes `routes` (`graphify path a b --routes 20`): how
  many chains to list, 5 by default, at most 50, at least 1. The default build's come
  first, then the others, each shortest first, as before.

Not changed:

- Only routes up to 10 calls longer than the shortest are found. A longer one, of
  any build, is neither listed nor counted.
- The benchmark had not been re-run with this. It was later (rounds from
  `2026-10-23-windows-r2` in bench/compare/results, where all 17 Q3 routes are given).

## 13. V project workflows and dependency context

Graphify already resolves calls through vlib and `~/.vmodules`, records source
and extractor freshness, carries build conditions into graph answers, and can
diff graph snapshots. The next useful work is to make those facts more directly
actionable in common V workflows, rather than add another generic graph view.

### Impact-aware test plans

Given a changed symbol or file, show the callers and the `_test.v` files that
exercise the affected code, then suggest the smallest relevant `v test` command
or commands. Respect V's build-unit boundaries: test files are separate
programs, and visibility differs between module tests, standalone tests, and
`main` programs. Keep the result as a proposed test plan; do not run tests as a
side effect of a graph query. Measure the plan against manually selected tests
on vlib, veb, and independent `~/.vmodules` projects, checking both missed tests
and unnecessary test commands.

### Dependency provenance

When an answer reaches a declaration in vlib or `~/.vmodules`, make its source
checkout and revision easy to inspect alongside the existing `[library]` mark.
Where available, connect the imported module to the project's `v.mod` entry.
A moved revision is already reported: `stale_note` notes each library root and
each VMODULES module whose checkout is now at another commit than the one the
graph read. It does not notice when the root itself would now be another folder
(VROOT or VMODULES set elsewhere); it notes once per answer, not at the
declaration it concerns; and a module that no git checkout inside the VMODULES
folder holds (one copied in by hand) records no commit, so a change to it is
never noted. The V tree and the VMODULES folder record the commit of whatever
checkout holds them: none for a release download, and for a folder inside
another repository that repository's commit, so a change there is noted only
once that repository moves. Report those three. This should build on the existing
library roots and freshness metadata, not claim version certainty when V's
module metadata does not provide it.

### Build-specific views

Build conditions are already retained on declarations, calls, and routes. Add
an optional build filter to graph queries and explanations so a user can ask
for the default build or a selected OS, architecture, backend, or `-d` option
without losing the all-build view. Reuse the existing condition logic; verify
that filtering never combines incompatible branches and that unfiltered
answers remain unchanged. Benchmark the filtered and unfiltered answers on
vlib, veb, and projects with meaningful platform or comptime branches.

### Evaluation gate

Use these V-specific workflows to decide whether each feature helps: compare
answer completeness and command usefulness on a small, version-pinned corpus
covering the V compiler, a veb application, and modules from `~/.vmodules`.
Keep the source commit, V compiler revision, dependency roots, and build options
with each result so changes in V's evolving compiler and module ecosystem are
not mistaken for Graphify regressions.
