# `@strict_function` — annotate a definition so its guarantees are verified at *precompile*
# time. When a concrete signature violates the contract the module fails to load — the
# "Rust compiler error" experience. The check runs against the declared argument types, so no
# call-site values are needed.

# Pull the `:call` signature out of a function definition, peeling `where` and return-type
# annotations. Errors loudly on anything that is not a function definition.
function _strictdef_sig(def)
    Meta.isexpr(def, (:function, :(=))) || throw(
        ArgumentError(
            "@strict_function expects a function definition, got: $def"
        )
    )
    sig = def.args[1]
    while Meta.isexpr(sig, :where)
        sig = sig.args[1]
    end
    Meta.isexpr(sig, :(::)) && (sig = sig.args[1])   # `f(...)::RetType`
    Meta.isexpr(sig, :call) || throw(
        ArgumentError(
            "@strict_function: unsupported signature $sig"
        )
    )
    return sig
end

# Type expression for one argument; bare names and varargs degrade to `Any` (which makes the
# signature non-concrete, so the precompile check is skipped rather than wrong).
function _argtype(a)
    Meta.isexpr(a, :(::)) && return length(a.args) == 1 ? a.args[1] : a.args[2]
    Meta.isexpr(a, :kw) && return _argtype(a.args[1])
    return :Any
end

# A parametric declaration reaches this instead of `_verify_strict_def`: its type variables cannot
# be evaluated outside the method, and the resulting signature would not be a dispatch tuple in any
# case. Same verdict the abstract path gives, same remedy.
_warn_parametric_decl(target) = @warn "@strict_function $target: the signature is parametric " *
    "(`where`), so it names no concrete argument types and precompile guarantees are skipped. " *
    "List the instantiations with `signatures = [(T1, …), …]`, or use `@strict_stable` to check " *
    "every specialization as it compiles."

# Runs at precompile/module-load. Only verifies *concrete* signatures; abstract ones warn once.
function _verify_strict_def(
        @nospecialize(f), @nospecialize(types::Tuple), target;
        warn_abstract::Bool = true, mod::Union{Nothing, Module} = nothing,
        source::AbstractString = "", guarantees = nothing, listed::Bool = false
    )
    Base.isdispatchtuple(Tuple{types...}) || return begin
        # Silent when the caller supplied `signatures =`: they have already answered which concrete
        # instantiations this declaration stands for, so the declaration being abstract is expected.
        warn_abstract && @warn "@strict_function $target: signature has non-concrete argument types " *
            "$(types); precompile guarantees skipped (list them with `signatures = [...]`, or use " *
            "`@strict_stable` to check every specialization instead)."
        nothing
    end
    isnothing(guarantees) ||
        return _verify_strict_guarantees(f, types, target, guarantees; mod, source, listed)
    # Record it so the automatic drivers (audit, @strict module, the Revise loop, and
    # StrictModeTest.test_registered) re-check it.
    register_strict!(f, types; mod, source)
    # Type stability: the return type for this signature must be concrete.
    rts = _return_types(f, Tuple(types))
    # No method at all is its own mistake — usually a typo in `signatures = [...]`. Reporting it as
    # "return type is not concrete … inferred Any[]" sends the reader looking for an instability
    # that is not there.
    isempty(rts) && _fail(
        :strict_function, target,
        "no method matches ($(join(types, ", "))) — check the argument types given in `signatures`"
    )
    # A signature listed in `signatures = [...]` is one its author expects to return.
    listed && all(T -> T === Union{}, rts) && _fail(
        :strict_function, target, _ALWAYS_THROWS_WHY * " (" * _ALWAYS_THROWS_FIX * ")"
    )
    if length(rts) != 1 || !_is_typestable_return(only(rts))
        _fail(
            :strict_function, target,
            "return type is not concrete for ($(join(types, ", "))): inferred $(rts)"
        )
    end
    # Allocation-freedom (subsumes runtime dispatch / boxing, which show as allocations). This runs
    # at the enclosing module's PRECOMPILE, so it cannot use an analysis backend: a package
    # annotating its own `src/` depends on `StrictMode` alone, and AllocCheck/JET live in
    # `StrictModeTest`, a test-environment dependency that is not loadable here.
    #
    # So this WARNS, never throws — a heuristic false positive must not abort the consumer's module
    # load for code that may be provably clean. That is exactly what made checks-on unusable in
    # PureBLAS (issue #18 part 2, a `trmv!` false positive), and the scan's measured false-positive
    # rate on a real consumer is ~28% (issue #17: 19 of 68, every one measuring 0 bytes). The
    # declaration is registered either way, so `StrictModeTest.test_registered()` re-checks this
    # same signature against AllocCheck from the test environment and DOES fail.
    sig = _alloc_signals(f, types; mode = :alloc)
    if sig.alloc || sig.boxing || !isnothing(sig.abscontainer)
        @warn "@strict_function $target: " *
            _alloc_message(
            f, types, sig,
            "allocates / boxes (value-free IR scan — a structural guess, not a proof; " *
                "add StrictModeTest to your test environment and call test_registered() to " *
                "resolve it)"
        )
    elseif sig.truncated
        @warn "@strict_function $target: not established — the value-free scan found nothing, but " *
            "did not read the whole call tree below this call. Add StrictModeTest to your test " *
            "environment and call test_registered() to prove it."
    end
    return nothing
end

# `signatures = [...]` — check the SAME contract against concrete instantiations the declaration
# cannot name. A generic declaration infers to `Any` (`return_types(pick, Tuple{Tuple,Int})` is
# `Any[Any]`), so checking it directly would fail every generic function; listing the
# instantiations that matter keeps the verdict at module load, where it belongs, without that.
function _verify_strict_signatures(
        @nospecialize(f), sigs, fname::AbstractString; mod::Union{Nothing, Module} = nothing,
        source::AbstractString = "", guarantees = nothing
    )
    for s in sigs
        types = s isa Tuple ? s : Tuple(s)
        _verify_strict_def(f, types, fname * "(" * join(types, ", ") * ")"; mod, source, guarantees, listed = true)
    end
    return nothing
end

# `guarantees = (...)`: check exactly the named guarantees through the same funnel a module policy
# uses, so each one gates or warns as `_guarantee_gates` says.
function _verify_strict_guarantees(
        @nospecialize(f), @nospecialize(types::Tuple), target, guarantees;
        mod::Union{Nothing, Module} = nothing, source::AbstractString = "", listed::Bool = true
    )
    hasmethod(f, Tuple{types...}) || _fail(
        :strict_function, target,
        "no method matches ($(join(types, ", "))) — check the argument types given in `signatures`"
    )
    # A listed signature or call is one its author expects to return; a declaration on a
    # definition gets the `:info` note the scan gives it.
    listed && _always_throws(f, types) && _fail(
        :strict_function, target, _ALWAYS_THROWS_WHY * " (" * _ALWAYS_THROWS_FIX * ")"
    )
    gs = _check_guarantees(guarantees)
    register_strict!(f, types; guarantees = gs, mod, source)
    fs = _map_findings(_scan_findings, Any[(f, types, gs)])
    source == "" || (fs = [x.policy == "" ? _restamp(x, source) : x for x in fs])
    _report_at_load(fs, :strict_function, target)
    return nothing
end

"""
    @strict_function function f(x::T, ...) ... end
    @strict_function f(x::T, ...) = ...

Define `f` and, when checks are enabled, verify its contract at precompile time against the
declared argument types. A non-concrete return type stops the enclosing module loading. An
allocation only WARNS here: this runs at the annotated package's own precompile, where the proof
is not loadable, so a structural guess must not stop a consumer installing — `test_registered()`
re-proves the same signature from `test/` and does fail.

Only concrete signatures are verified this way. A declaration whose argument types are abstract
infers to `Any` and so cannot be checked directly — list the instantiations that matter with
`signatures = [...]`, each a tuple of concrete types, and each is verified at load exactly as a
concrete declaration would be:

```julia
sigs = [(NTuple{3,Float64}, Int), (Tuple{Float64,String}, Int)]
@strict_function signatures = sigs pick(t::Tuple, i::Int) = t[i]
# the second entry infers Union{Float64,String}, so the module fails to load
```

`guarantees = (...)` replaces that contract with the named guarantees, checked at load through the
same funnel as [`@strict_policy`](@ref): a check that reads compiled output (`:vectorized`,
`:no_spill`, …) stops the module loading, an inference (`:noalloc`, `:trim_compatible`, …) warns.
With `signatures`, it is how a parametric kernel is held to a codegen guarantee at its own
precompile:

```julia
@strict_function guarantees = (:vectorized, :no_spill) signatures = [
    (Ptr{Float64}, Int, Ptr{Float64}, Ptr{Float64}, Int, Val{8}, Val{6}, Val{false}),
] function _microkernel!(c, ldc, a, b, kc, ::Val{MR}, ::Val{NR}, ::Val{Z}) where {MR, NR, Z}
    ...
end
```

Given a function NAME instead of a definition, it declares signatures of a function defined
elsewhere — an `@generated` one, say — and defines nothing. Place it after the definitions:

```julia
@strict_function guarantees = (:vectorized, :no_spill) signatures = [
    (Ptr{Float64}, Int, Ptr{Float64}, Ptr{Float64}, Int, Val{8}, Val{6}, Val{false}),
] _microkernel!
```

That keeps every verdict at module load. To check instead whatever specializations callers
actually create — including ones you could not have listed — see [`@strict_stable`](@ref), which
trades load-time failure for open coverage. With checks disabled this is just the plain definition.

```julia
@strict_function dot3(a::NTuple{3,Float64}, b::NTuple{3,Float64}) =
    a[1]*b[1] + a[2]*b[2] + a[3]*b[3]    # loads fine: stable + non-allocating
```
"""
macro strict_function(args...)
    pos, opts = _macro_call("@strict_function", args, (:signatures, :guarantees))
    length(pos) == 1 || throw(
        ArgumentError("@strict_function expects one function definition, got $(length(pos))")
    )
    gs = haskey(opts, :guarantees) ? esc(opts[:guarantees]) : nothing
    def = pos[1]
    srcstr = "@strict_function at " * string(__source__.file) * ":" * string(__source__.line)
    # A name instead of a definition: declare signatures of a function defined elsewhere — one
    # whose definition is `@generated`, or lives in a file the declarations should not be mixed
    # into. It defines nothing, so with checks off it expands to `nothing`.
    if def isa Symbol || Meta.isexpr(def, :.)
        haskey(opts, :signatures) || throw(
            ArgumentError(
                "@strict_function $def: naming an existing function needs `signatures = [...]`"
            )
        )
        checked = :(
            $(_verify_strict_signatures)(
                $(esc(def)), $(esc(opts[:signatures])), $(string(def));
                mod = @__MODULE__, source = $srcstr, guarantees = $gs
            )
        )
        return _gate(checked, nothing)
    end
    sig = _strictdef_sig(def)
    fname = sig.args[1]
    argexprs = filter(a -> !Meta.isexpr(a, :parameters), sig.args[2:end])
    argtypes = Expr(:tuple, (esc(_argtype(a)) for a in argexprs)...)
    target = string(fname) * "(" * join((string(_argtype(a)) for a in argexprs), ", ") * ")"
    sigs = get(opts, :signatures, nothing)
    # A `where` binds its type variables to the METHOD, not to the enclosing module, so evaluating
    # the declared argument types at module top level raises `UndefVarError: T`. `_strictdef_sig`
    # peels the `where` to find the call, which left `T` in `argtypes` — and since checks are on by
    # default, `f(x::T) where {T}` failed to load in every dev and test environment while working
    # in production.
    #
    # Nothing is lost by not evaluating them: `Tuple{T}` is not a dispatch tuple, so
    # `_verify_strict_def` would take its abstract-signature path anyway. That path is reproduced
    # here without touching the types, and `signatures = [...]` remains the way to name the concrete
    # instantiations a parametric declaration stands for.
    parametric = Meta.isexpr(def.args[1], :where)
    # Only a macro knows the line that asked for the guarantee (`srcstr`), so it travels with the
    # declaration and a finding can name the requirement rather than only the breach.
    checked = if parametric && isnothing(sigs)
        quote
            Base.@__doc__ $(esc(def))
            $(_warn_parametric_decl)($target)
        end
    elseif parametric
        quote
            Base.@__doc__ $(esc(def))
            $(_verify_strict_signatures)(
                $(esc(fname)), $(esc(sigs)), $(string(fname)); mod = @__MODULE__, source = $srcstr, guarantees = $gs
            )
        end
    elseif isnothing(sigs)
        quote
            Base.@__doc__ $(esc(def))
            $(_verify_strict_def)($(esc(fname)), $argtypes, $target; mod = @__MODULE__, source = $srcstr, guarantees = $gs)
        end
    else
        quote
            Base.@__doc__ $(esc(def))
            $(_verify_strict_def)(
                $(esc(fname)), $argtypes, $target;
                warn_abstract = false, mod = @__MODULE__, source = $srcstr, guarantees = $gs
            )
            $(_verify_strict_signatures)(
                $(esc(fname)), $(esc(sigs)), $(string(fname)); mod = @__MODULE__, source = $srcstr, guarantees = $gs
            )
        end
    end
    return _gate(checked, esc(def))
end

"""
    @strict_exempt f(x::T, ...) = ...
    @strict_exempt name
    @strict_exempt name guarantees = (:noalloc,) reason = "builds the plan once"

Mark code as cold: setup or plan-time code that is meant to allocate or stay type-flexible, and is
not held to a guarantee. Inside a strict module every function is checked by default, and you wrap
only the occasional cold helper in `@strict_exempt` rather than annotating all the hot code.

The subject is the **last** positional argument, and anything before it names the guarantees to
excuse. Taking the last rather than the first is what keeps `@strict_exempt :foo` meaning the
function `foo`: a name is spelled `:foo` too, so a leading guarantee is only unambiguous when a
subject follows it.

Subjects:

- a **definition** — defines the method and exempts that method. Its own signature is recorded as
  `types`, so the exemption covers the methods the definition writes (with the extra positional
  methods of default arguments and the body of a keyword method) and no other method of the
  function: next to `@strict_exempt f(x::Int) = …`, a separate `f(x::Integer)` is still checked. A
  function whose every method is exempted this way is exempt as a whole. A qualified name works, so
  a method on a foreign function can be exempted: `@strict_exempt Base.length(::Foo) = 1`. That
  excuses that method of `Base.length`, and no other. A signature whose type variables tie two
  arguments together (`f(x::T, y::T) where T`) has no `types` that names exactly it, and is an
  error; use the name form or an explicit `types = (...)` there. An explicit `types` replaces the
  definition's own.
- a **name** — `@strict_exempt foo` or `@strict_exempt :foo`, exempting every signature of it.
- a **block** — `@strict_exempt begin … end`, exempting each method its definitions write, by its
  own signature as the definition form does: a method of the same name written outside the block is
  still checked. One visible marker for a cold region instead of one per definition; each
  definition still records this line, so a report points at the function and at the region that
  excused it. A signature with tied type variables is an error here too.
- an **`include`** — `@strict_exempt include("plan.jl")`, exempting each method that file defines,
  by its own signature, so a method of the same name written elsewhere is still checked. A method
  whose type variables tie two arguments together has no signature that names it; its function is
  then exempted by name, every method of it, with a warning that names the method, so one such
  method does not reject the whole file. The file's own `include` is called, so relative paths
  resolve as they would have, and the definitions are found from the module's methods defined
  during the call rather than by rewriting the file — which is also why a nested `include` inside
  it is covered.

Any subject can be **narrowed** by naming guarantees, positionally or with `guarantees = (...)`:

```julia
@strict_exempt :noalloc reason = "allocates the workspace once" begin
    make_workspace(n::Int) = Workspace(Vector{Float64}(undef, n))
end
```

A workspace or arena allocator is the case this exists for: it has to allocate, so `:noalloc` must
go, while its concrete return type is the whole reason its callers can be fast and `:typestable`
stays on to protect it. Exempting the function instead would hide exactly that.

A subject can also be narrowed to a signature with `types = (...)`, as in
`@strict_exempt :noalloc types = (Vector{Float64}, Integer) f`. That names one method, the one the
signature selects, as `invoke(f, Tuple{Vector{Float64}, Integer}, …)` would select it, and excuses
its specializations whose argument types are within the signature. Another method of `f` stays
judged even for the same argument types: next to an exemption of `(Vector{Float64}, Int)`, a wider
`f(a, n::Integer)` that an `invoke` compiled for `(Vector{Float64}, Int64)` is checked on its own.

`reason = "..."` is carried into the report, where it is the difference between an opt-out a
reviewer can judge and one they can only wonder about.

An exemption records where it is written, so a report can point at the line. Exempt code is skipped
by `audit`, the whole-module load check, the coverage gate, and `StrictModeTest`'s
`test_registered`/`test_compiled`. The macro is never gated itself; the exemption always applies.

A narrowed exemption silences only what it names. It does not make the function count as covered
for any other guarantee, which is what keeps `guarantees = (:noalloc,)` from quietly turning off
type stability too.
"""
macro strict_exempt(args...)
    pos, opts = _macro_call("@strict_exempt", args, (:guarantees, :reason, :types))
    isempty(pos) && throw(
        ArgumentError("@strict_exempt expects a definition, a function name, or a `begin … end` block")
    )
    # The SUBJECT is the last positional, and anything before it names the guarantees to excuse.
    # Taking the last rather than the first is what keeps `@strict_exempt :foo` meaning the function
    # `foo` — a name is spelled `:foo` too, so a leading guarantee is only unambiguous when a
    # subject follows it.
    arg = pos[end]
    gs = length(pos) > 1 ? (length(pos) == 2 ? pos[1] : Expr(:tuple, pos[1:(end - 1)]...)) :
        get(opts, :guarantees, nothing)
    reason = get(opts, :reason, "")
    types = get(opts, :types, nothing)
    file, line = string(__source__.file), __source__.line

    # A block exempts the methods its definitions write, which is one visible marker for a cold
    # region instead of one per function. Each definition still records this line, so a report
    # points at the function and at the region that excused it.
    if Meta.isexpr(arg, :block)
        defs = filter(s -> Meta.isexpr(s, (:function, :(=))), arg.args)
        isempty(defs) && throw(
            ArgumentError("@strict_exempt: the block defines no functions to exempt")
        )
        fexprs = Dict{Symbol, Any}()
        for d in defs
            fx = _strictdef_sig(d).args[1]
            get!(fexprs, _exempt_name(fx), fx)
        end
        names = unique(_exempt_name(_strictdef_sig(d).args[1]) for d in defs)
        # Each definition is marked, so a docstring in front of the block reaches all of them;
        # `@doc` cannot document the block this expands to otherwise.
        marked = Expr(
            :block,
            (
                Meta.isexpr(s, (:function, :(=))) ? :(Base.@__doc__ $s) : s
                    for s in arg.args
            )...,
        )
        # Each method the block writes is exempted by its own signature, as the definition form
        # does, so a method of the same name written outside the block stays judged.
        isnothing(types) && return quote
            $(_exempt_mark!)()
            $(esc(marked))
            $(_exempt_defined!)(
                @__MODULE__, ($((esc(fexprs[n]) for n in names)...),), $(Tuple(names));
                guarantees = $(esc(gs)), reason = $(esc(reason)), file = $file, line = $line
            )
            nothing
        end
        return quote
            $(esc(marked))
            $(
                (
                    :(
                        $(_exempt!)(
                            $(QuoteNode(n)), @__MODULE__;
                            guarantees = $(esc(gs)), reason = $(esc(reason)),
                            types = $(esc(types)), file = $file, line = $line
                        )
                    ) for n in names
                )...
            )
            nothing
        end
    end

    # `@strict_exempt include("plan.jl")` excuses each method that file defines. The file's own
    # `include` is escaped and called, so relative paths resolve exactly as they would have, and the
    # methods it defines are found by the world they were defined in rather than by rewriting the
    # file's syntax — which is also what makes a nested `include` inside it work.
    if Meta.isexpr(arg, :call) && _exempt_name_or_nothing(arg.args[1]) === :include
        return :(
            $(_exempt_included)(
                @__MODULE__, $(esc(arg.args[1])), $(esc.(arg.args[2:end])...);
                guarantees = $(esc(gs)), reason = $(esc(reason)),
                file = $file, line = $line
            )
        )
    end

    name = _exempt_name(
        Meta.isexpr(arg, (:function, :(=))) ? _strictdef_sig(arg).args[1] :
            (arg isa QuoteNode ? arg.value : arg)
    )
    record = :(
        $(_exempt!)(
            $(QuoteNode(name)), @__MODULE__;
            guarantees = $(esc(gs)), reason = $(esc(reason)), types = $(esc(types)),
            file = $file, line = $line
        )
    )
    Meta.isexpr(arg, (:function, :(=))) || return record
    isnothing(types) || return quote
        Base.@__doc__ $(esc(arg))
        $record
        nothing
    end
    # The definition's own methods are exempted, each by its own signature, and no other method of
    # the function.
    return quote
        $(_exempt_mark!)()
        Base.@__doc__ $(esc(arg))
        $(_exempt_defined!)(
            @__MODULE__, $(esc(_strictdef_sig(arg).args[1])), $(QuoteNode(name));
            guarantees = $(esc(gs)), reason = $(esc(reason)), file = $file, line = $line
        )
        nothing
    end
end

# The bare name a definition or reference carries. A qualified one (`Base.length`) keeps its last
# component: exemptions are matched by the demangled function name, and that is what `nameof` gives
# for a method on a foreign function too.
function _exempt_name(x)
    x isa Symbol && return x
    Meta.isexpr(x, :.) && x.args[end] isa QuoteNode && return x.args[end].value::Symbol
    throw(
        ArgumentError(
            "@strict_exempt: expected a function name, got `$x`. A definition and a plain or " *
                "qualified name are accepted (`foo`, `:foo`, `Base.length(::Foo) = 1`)."
        )
    )
end

# --- `@strict_stable` -----------------------------------------------------------------------------
# `@strict_function` checks the DECLARED signature once, at the enclosing module's load. That leaves
# two gaps: a declaration whose argument types are abstract is skipped entirely (`isdispatchtuple`
# is false, and it warns), and a concrete declaration says nothing about the other specializations
# callers actually create.
#
# This closes both by moving the body into a hidden inner function and giving the public one a
# wrapper that infers the inner's return type. `Base.promote_op` is inference, so `T` is a
# compile-time constant and `_is_typestable_return(T)` folds with it: a stable specialization keeps
# no branch at all — measured, the wrapper compiles to the same LLVM as the unannotated function and
# still inlines into its caller — while an unstable one throws as that specialization is compiled.
#
# The trade is that the verdict is re-derived per specialization instead of being fixed at load, so
# a definition that loaded clean can still throw later when inference changes under it. That is the
# whole point of the macro, and it is why it does not share a name with `@strict_function`.

# Name for one argument, so the wrapper can forward it. `::T` with no name gets one.
function _stable_argname(a)
    Meta.isexpr(a, :(::)) && return length(a.args) == 1 ? gensym(:arg) : a.args[1]
    Meta.isexpr(a, :kw) && return _stable_argname(a.args[1])
    return a
end

# Cold path only: reached when inference already proved the return type non-concrete, so nothing
# here has to be cheap.
@noinline function _stable_violation(target, @nospecialize(T))
    # A call made while some module is precompiling is compiling a program this verdict does not
    # own; failing there aborts a build over code the caller may never run.
    iszero(ccall(:jl_generating_output, Cint, ())) || return nothing
    _fail(
        :typestable, target,
        "return type is not concrete for this specialization: inferred $T"
    )
    return nothing
end

"""
    @strict_stable f(x::T, ...) = ...

Define `f` so that **every concrete specialization** carries its own type-stability check, and pay
nothing for the ones that hold.

The body moves into a hidden inner function; `f` becomes a wrapper that infers the inner's return
type. That inference is a compile-time constant, so a stable specialization compiles to exactly the
code the unannotated definition would — the branch is gone, and the wrapper still inlines into its
caller. An unstable specialization throws [`StrictViolation`](@ref) when it is compiled.

Use this where [`@strict_function`](@ref) cannot reach:

```julia
@strict_function pick(t::Tuple, i::Int) = t[i]   # skipped: `Tuple` is abstract, so it only warns
@strict_stable   pick(t::Tuple, i::Int) = t[i]   # throws on the call whose tuple is heterogeneous
```

The difference from `@strict_function` is not just coverage but *when* the verdict is formed.
`@strict_function` decides once, at the enclosing module's load, against the declared argument
types. This decides per specialization, at that specialization's compile time — which means a
definition that loaded clean can begin throwing after unrelated code changes what inference can
prove. Reach for `@strict_function` when the contract is a fixed concrete signature; reach for this
when the guarantee should follow the function wherever callers take it.

Positional arguments only. Keyword and varargs definitions are rejected rather than silently left
unchecked. Only type stability is enforced: allocation and vectorization are read from compiled
output and cannot be delivered this way. With checks disabled this is the plain definition.
"""
macro strict_stable(def)
    sig = _strictdef_sig(def)
    fname = sig.args[1]
    fname isa Symbol || throw(ArgumentError("@strict_stable: unsupported function name $fname"))
    args = sig.args[2:end]
    any(a -> Meta.isexpr(a, :parameters), args) && throw(
        ArgumentError("@strict_stable does not support keyword arguments; use @strict_function")
    )
    any(a -> Meta.isexpr(a, :(...)), args) && throw(
        ArgumentError("@strict_stable does not support varargs; use @strict_function")
    )
    argnames = map(_stable_argname, args)
    inner = Symbol("#", fname, "#inner")
    target = string(fname)

    innerdef = deepcopy(def)
    isig = innerdef.args[1]
    while Meta.isexpr(isig, :where)
        isig = isig.args[1]
    end
    Meta.isexpr(isig, :(::)) && (isig = isig.args[1])
    isig.args[1] = inner

    wrapper = deepcopy(def)
    wrapper.args[2] = Expr(
        :block,
        :(local var"#T" = $(Base.promote_op)($inner, $((:(Core.Typeof($a)) for a in argnames)...))),
        # The compile-time-constant test comes FIRST so a stable specialization folds the whole
        # branch away; anything runtime-valued here would keep it alive.
        :(
            if !$(_is_typestable_return)(var"#T")
                $(_stable_violation)($target, var"#T")
            end
        ),
        Expr(:call, inner, argnames...),
    )

    # The wrapper is the method a caller sees, so it is the one a docstring belongs to.
    return _gate(
        esc(Expr(:block, innerdef, :(Base.@__doc__ $wrapper), fname)), esc(def)
    )
end

macro strict_stable(args...)
    return _reject_options("@strict_stable", args, "one function definition")
end

"""
    @strict_policy guarantees
    @strict_policy guarantees check = false
    @strict_policy guarantees only = r"^kernel_"
    @strict_policy guarantees max_bodies = 10_000

Apply `guarantees` to every definition in the enclosing module, and check the ones above this line.

It is the non-wrapping spelling of `@strict module … end`: a package's `module` line comes from its
own file and need not be restructured to adopt StrictMode. Place it **last** in the module to check
everything, which is where `@strict module` effectively puts its check.

`guarantees` is a `Symbol` or a collection of them, nested collections allowed, so a shared policy
can live in one place and be named by each module that follows it:

```julia
module Kernels
using StrictMode
include("a.jl")
include("b.jl")
@strict_policy (:typestable, :noalloc)     # or: @strict_policy MyOrgBase.KERNEL_POLICY
end
```

Every definition the module has made **by that line** is checked, including those in `include`d
files: the check reads the module's methods, not the text of its body, and it runs where the macro
is written. A method defined below the line is not read. A policy with no function to check
at its line (none defined above it, or none its `only` Regex or predicate matches) warns and loads,
so a package can state its rules before it has the functions they cover. One with methods above its
line, none of them checked or accounted for, raises an `ArgumentError`. A method is accounted for when it is exempt, when its
instantiations are declared with `@strict_function signatures = [...]`, or when it is a
constructor, a macro or a callable object's method. An exemption accounts for a method only when
it covers every guarantee in the policy, alone or with others: under `:default`,
`@strict_exempt :noalloc` leaves `:typestable` and `:noboxing` unanswered. One narrowed with
`types = (...)` counts like a declared instantiation. Place it at the end of the module, or wrap
the module with `@strict module`. A method whose own signature is not concrete cannot be checked
at load (a generic declaration infers to `Any`); declare its instantiations with
[`@strict_function`](@ref)'s `signatures = [...]`, or gate on them from the test environment with
`StrictModeTest.test_coverage`.

A callable object with fields, `(c::Reader)(x)`, is not checked here: it has no instance at load.
The module sweeps (`audit(mod; sweep = true)`, `test_compiled`) and the proofs check it from its
compiled specializations. A singleton callable has an instance and is checked like a function.

An unknown guarantee name is an error here, not a no-op: a misspelled guarantee that was accepted
would check nothing while reading as though it checked something.

`only` and `exempt` scope the check by function NAME — a collection, a `Regex`, or a predicate, as
the module sweeps take them. That is how one file holds hot kernels and cold helpers without a
submodule: `only = r"^kernel_"` checks the kernels and leaves the rest alone. Scoping by name
composes with the census, where a region would be a scope the census does not model.

A module holds one policy, set by its first `@strict_policy`. A later one that is scoped with
`only` or `exempt` checks its own guarantees on its matches and leaves that policy unchanged, so
different functions can be held to different guarantees:

```julia
@strict_policy (:typestable, :trim_compatible) only = r"_64_\$"   # the C entry points
@strict_policy :no_spill only = [:_trsm_tile_R_f64!]               # one kernel
```

A later unscoped `@strict_policy` is an error, because it would replace the module's policy.

`max_bodies` sets how many function bodies the allocation scan reads below one call, for the check this
line makes (5000 by default). It is not part of the policy: a later [`audit`](@ref) of the module uses
the default unless it is given its own `max_bodies`.

`check = false` records the policy without checking, for a module that is checked elsewhere.
Submodules inherit the policy ([`StrictMode.module_policy`](@ref)), and opting a cold helper out is
[`@strict_exempt`](@ref).

Allocation verdicts here only warn — the same rule `@strict_function` follows, because at a
consumer's own precompile the proofs are not loadable and a structural guess must not break a build.
"""
macro strict_policy(args...)
    pos, opts = _macro_call("@strict_policy", args, (:check, :only, :exempt, :max_bodies))
    isempty(pos) && throw(ArgumentError("@strict_policy needs a guarantee or a collection of them"))
    check = get(opts, :check, true)
    spec = pos[1]
    scoped = haskey(opts, :only) || haskey(opts, :exempt)
    return quote
        local _gs = $(_check_guarantees)($(esc(spec)))
        $(_set_module_policy!)(@__MODULE__, _gs; scoped = $scoped)
        $(check) && $(_auto_check_module)(
            @__MODULE__, _gs,
            $("@strict_policy at " * string(__source__.file) * ":" * string(__source__.line));
            only = $(esc(get(opts, :only, nothing))), exempt = $(esc(get(opts, :exempt, ()))),
            require_methods = true, max_bodies = $(esc(get(opts, :max_bodies, nothing)))
        )
        _gs
    end
end

# The function name an expression refers to, or `nothing` — `_exempt_name` throws instead, and the
# `include` test needs a question rather than an assertion.
_exempt_name_or_nothing(x) = try
    _exempt_name(x)
catch
    nothing
end

# Run `includer(args...)` and exempt each method it defined by its own signature, as the definition
# form does, so a method of the same name written outside the file stays judged. The set is read
# from the module's methods after the call, by the world they were defined in, so a definition
# inside a file the included file includes is covered too, and no syntax is rewritten. A method whose
# type variables tie two arguments together has no signature that names exactly it; its function is
# exempted by name instead, with a warning naming the method, so one such method does not reject the
# whole file.
function _exempt_included(
        mod::Module, includer, args...;
        guarantees = nothing, reason::AbstractString = "",
        file::AbstractString = "", line::Integer = 0
    )
    since = Base.get_world_counter()
    result = includer(args...)
    ms, _ = module_methods(mod; include_exempt = true)
    for m in ms
        m.primary_world > since || continue
        name = _method_label(m)
        types = try
            _method_exempt_types(m)
        catch err
            err isa ArgumentError || rethrow()
            @warn "@strict_exempt include: `$m` ties its argument types together through a type " *
                "variable, so no signature names exactly that method. `$name` is exempted by " *
                "name instead, every method of it."
            nothing
        end
        _exempt!(name, mod; types, guarantees, reason, file, line)
    end
    return result
end
