@testitem "@assert_noboxing passes on a clean call and returns its value" begin
    using StrictMode
    dot3(a, b) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
    @test (@assert_noboxing dot3((1.0, 2.0, 3.0), (4.0, 5.0, 6.0))) === 32.0
end

@testitem "the noboxing macros flag runtime tuple indexing (boxing)" begin
    using StrictMode, StrictModeTest
    heterogeneous = (1, 2.0, 3.0f0)
    boxy(t) = (
        s = 0.0; for i in 1:3
            s += t[i]
        end; s
    )
    @test_logs (:warn,) match_mode = :any (@assert_noboxing boxy(heterogeneous))
    @test_throws StrictViolation @test_noboxing boxy(heterogeneous)
end

@testitem "the noboxing proof flags dynamic dispatch" begin
    using StrictMode, StrictModeTest
    struct AnyBox
        x::Any
    end
    usebox(b) = b.x + 1
    @test_throws StrictViolation @test_noboxing usebox(AnyBox(2))
end

@testitem "noboxing ALLOWS a legitimate buffer allocation (unlike noalloc)" begin
    using StrictMode, StrictModeTest
    # Allocates a Vector but never boxes — the whole reason @assert_noboxing exists.
    function fill_sum(n)
        v = Vector{Float64}(undef, n)
        for i in 1:n
            @inbounds v[i] = i
        end
        return sum(v)
    end
    @test_throws StrictViolation @test_noalloc fill_sum(3)   # it does allocate
    @test (@test_noboxing fill_sum(3)) == 6.0                # …but it does not box
end

@testitem "abstract-eltype container is detected as a boxing anti-pattern (F34)" begin
    using StrictMode
    abstract type _Foo end
    struct _A <: _Foo
        x::Int
    end
    struct _B <: _Foo
        y::Float64
    end
    _val(a::_A) = a.x
    _val(b::_B) = round(Int, b.y)
    function bad(n)                       # the autoplan anti-pattern in miniature
        v = _Foo[]                        # Vector{_Foo} — abstract eltype, grown with push!
        push!(v, _A(n)); push!(v, _B(2.0))
        s = 0
        for f in v                        # dispatch over abstract elements — note _val returns concrete Int
            s += _val(f)
        end
        return s
    end
    function good(n)                      # the fix: a Tuple keeps each element's concrete type
        v = (_A(n), _B(2.0))
        s = 0
        for f in v
            s += _val(f)
        end
        return s
    end
    sb = StrictMode._alloc_signals(bad, (Int,))
    sg = StrictMode._alloc_signals(good, (Int,))
    # Detected from the IR's container type directly — even though `_val` returns a concrete `Int`, which
    # the result-type boxing heuristic would miss:
    @test sb.abscontainer === _Foo
    @test sg.abscontainer === nothing
    # …and the finding message names the root cause + the fix:
    msg = StrictMode._box_msg("boxing (IR scan)", sb)
    @test occursin("abstract-eltype container", msg)
    @test occursin("Tuple", msg)
    @test StrictMode._box_msg("boxing (IR scan)", sg) == "boxing (IR scan)"   # no enrichment when clean
end

@testitem "the two engines answer DIFFERENT questions on a memoized accessor" begin
    using StrictMode, StrictModeTest
    # The PureBLAS `_l3ws` / static-ownership shape, and a correction: an earlier version of this item
    # claimed `:fast` was RIGHT here and AllocCheck merely conservative. That was a category error.
    # It measured `@allocated` WARM — steady state — and then credited whichever engine agreed with
    # it. AllocCheck does not answer that question. It proves "cannot allocate on ANY path", and
    # this accessor genuinely allocates on its first call: measured 64 B cold, 0 B warm for the
    # equivalent `get_ws` shape. Flagging it is correct for the question AllocCheck is asked.
    #
    # So there are three different questions in play, and they must not be conflated:
    #   `@allocated` warm  — does the steady state allocate?
    #   AllocCheck         — can ANY path allocate?
    #   the fast heuristic — does the typed IR contain an allocation site? (a guess at AllocCheck's
    #                        question, made without LLVM, so it cannot see what LLVM elides)
    #
    # What this pins is the DIVERGENCE, not a winner: on a narrowed dict read the heuristic passes
    # `:noboxing` and the proof fails it. That matters because after the tier split `:fast` is the
    # only engine most consumers get, so the disagreement is user-visible and should not drift
    # silently.
    const _L3 = IdDict{Symbol, Any}()
    helper() = get!(() -> Int[], _L3, :k)::Vector{Int}
    caller() = length(helper())::Int
    caller()
    for _ in 1:5
        caller()
    end
    @test @allocated(caller()) == 0                          # steady state: nothing
    # `:noboxing` and `:noalloc` answer different questions, and this accessor separates them: the
    # `IdDict` probe allocates on the first call, and nothing is boxed. AllocCheck reports
    # `jl_eqtable_get`, `jl_eqtable_put`, `jl_idtable_rehash` and a `Vector{Int64}` here — runtime
    # calls and a typed allocation, no `DynamicDispatch` — so a `:noboxing` PASS is correct from
    # both engines, while `:noalloc` fails in both.
    @test all(f -> f.status === :pass, findings(caller, (); guarantees = (:noboxing,)))
    @test all(f -> f.status === :pass, proof_findings(caller, (); guarantees = (:noboxing,)))
    @test any(f -> f.status === :fail, findings(caller, (); guarantees = (:noalloc,)))
    @test any(f -> f.status === :fail, proof_findings(caller, (); guarantees = (:noalloc,)))
end

@testitem ":noboxing fails an isbits value stored into an abstract-eltype container, in both tiers" begin
    using StrictMode, StrictModeTest
    # `bad` fills a `Vector{_Foo}` with isbits structs. The vector's memory is a typed allocation,
    # which `:noboxing` permits; each element is not, because a slot of abstract type holds a
    # reference and the struct is heap-allocated to be stored there. AllocCheck lists that as an
    # allocation of `_A`, which the proof reads as a box; the scan reports the container.
    abstract type _Foo end
    struct _A <: _Foo
        x::Int
    end
    struct _B <: _Foo
        y::Float64
    end
    _val(a::_A) = a.x
    _val(b::_B) = round(Int, b.y)
    function bad(n)
        v = _Foo[]
        push!(v, _A(n))
        push!(v, _B(2.0))
        s = 0
        for f in v
            s += _val(f)
        end
        return s
    end
    bad(1)
    @test @allocated(bad(1)) > 0                             # it really does allocate...
    @test any(f -> f.status === :fail, proof_findings(bad, (Int,); guarantees = (:noboxing,)))
    @test any(StrictMode._failed, findings(bad, (Int,); guarantees = (:noboxing,)))
    # ...and :noalloc, which asks the broader question, agrees across both engines.
    @test any(StrictMode._failed, findings(bad, (Int,); guarantees = (:noalloc,)))
    @test any(f -> f.status === :fail, proof_findings(bad, (Int,); guarantees = (:noalloc,)))
end

@testitem "an UNNARROWED Any-returning lookup is unstable without boxing anything" begin
    using StrictMode, StrictModeTest
    # The counterpart: `docs/src/guarantees.md`'s own `unit` example returns `Any` unnarrowed, so its
    # return type is unstable. Narrowing is what separates this from the item above. It boxes nothing:
    # at `Type{Float64}`, the instance `unit(Float64)` runs, the lookup returns a value the table
    # already holds boxed.
    const _U = IdDict{Type, Any}(Int => 1, Float64 => 1.0)
    unit(::Type{T}) where {T} = _U[T]
    unit(Float64)
    @test_throws StrictViolation @assert_typestable unit(Float64)
    @test (@test_noboxing unit(Float64)) == 1.0
end

@testitem "the tier is the macro you wrote, not ambient state" begin
    using StrictMode, StrictModeTest
    # What makes the two-package split work without a preference: `@assert_noboxing` IS the
    # value-free scan and `@test_noboxing` IS the proof, decided at macro expansion by the name.
    # Nothing reads a flag at call time, so there is no state that can silently pick the other one.
    boxy(t) = (
        s = 0.0; for i in 1:3
            s += t[i]
        end; s
    )
    tup = (1, 2.0, 3.0f0)
    @test_logs (:warn,) match_mode = :any (@assert_noboxing boxy(tup))
    @test_throws StrictViolation @test_noboxing boxy(tup)

    # The scan is still the only engine `@assert_noalloc` has, even with the proofs loaded…
    @test StrictMode._noalloc_mode(nothing) === :heuristic
    @test StrictMode._noalloc_mode(false) === :empirical
    # …and asking it for the proof is refused, not silently downgraded.
    @test StrictMode._noalloc_mode(true) === :static
    @test_throws ArgumentError StrictMode._assert_noalloc("boxy", boxy, (typeof(tup),), () -> boxy(tup); mode = :static)
end

@testitem "a splat the optimizer cannot unroll is run-time dispatch" begin
    using StrictMode
    # `max(v...)` over a `Vector` stays a `Core._apply_iterate` call whose result infers as `Float64`:
    # the callee is still looked up at run time. Over a tuple the splat unrolls and nothing is left.
    splat_vec(v::Vector{Float64}) = max(v...)
    splat_tup(t::NTuple{3, Float64}) = max(t...)
    @test StrictMode._alloc_signals(splat_vec, (Vector{Float64},); mode = :boxing).boxing
    @test !StrictMode._alloc_signals(splat_tup, (NTuple{3, Float64},); mode = :boxing).boxing
    f = only(findings(splat_vec, (Vector{Float64},); guarantees = (:noboxing,)))
    @test StrictMode._failed(f)
    @test f.code === :SM0003
end

@testitem "a builtin that hands back a reference is not boxing" begin
    using StrictMode
    struct ByReference
        a::Vector{Float64}
        b::Vector{Int}
        c::String
    end
    struct StoredInline
        a::Int
        b::Float64
    end
    # A run-time field name on a struct whose fields are all held by reference is a lookup and a
    # load. With a field stored inline the value read has to be boxed.
    by_reference(q::ByReference, s::Symbol) = getfield(q, s) === nothing
    stored_inline(p::StoredInline, s::Symbol) = getfield(p, s) === nothing
    runtime_index(t::Tuple{Int, Float64, Float32}, i::Int) = t[i] === nothing
    @test !StrictMode._alloc_signals(by_reference, (ByReference, Symbol); mode = :boxing).boxing
    @test StrictMode._alloc_signals(stored_inline, (StoredInline, Symbol); mode = :boxing).boxing
    @test StrictMode._alloc_signals(runtime_index, (Tuple{Int, Float64, Float32}, Int); mode = :boxing).boxing
    # A `typeassert` to a union returns the value it was given.
    narrowed(r::Base.RefValue{Any}) = (r[]::Union{Int, Nothing}) === nothing
    @test !StrictMode._alloc_signals(narrowed, (Base.RefValue{Any},); mode = :boxing).boxing
    # `Base.inferencebarrier` boxes a value stored inline and hands a reference back as it is.
    hidden_fn(x::Float64) = Base.inferencebarrier(sin) === nothing
    hidden_value(x::Float64) = Base.inferencebarrier(x) === nothing
    @test !StrictMode._alloc_signals(hidden_fn, (Float64,); mode = :boxing).boxing
    @test StrictMode._alloc_signals(hidden_value, (Float64,); mode = :boxing).boxing
end

@testitem "a check site hides the checked function from inference" begin
    using StrictMode
    # The function is a constant at a call site, and a constant function is propagated through the
    # whole scan and inferred again per site. The cold branch therefore passes it through
    # `Base.inferencebarrier`; the guard's flag and the bare call still see the function itself.
    kernel(x::Float64) = x + 1
    for ex in (
            :(@assert_noboxing kernel(1.0)), :(@assert_noalloc kernel(1.0)),
            :(@assert_typestable kernel(1.0)), :(@strict kernel(1.0)),
        )
        s = string(macroexpand(@__MODULE__, ex))
        @test occursin("inferencebarrier", s)
    end
    body = :(runner("t", fn, (Float64,)))
    # The check is reached through `_guard_call`'s dynamic call, so the scan is not in the guarded
    # call graph.
    @test StrictMode._opaque_function(body, :fn).args[1:2] == [StrictMode._guard_call, :runner]
    @test StrictMode._opaque_function(body, :fn).args[4] == :($(Base.inferencebarrier)(fn))
    kwbody = :(runner("t", fn; depth = 2))
    @test StrictMode._opaque_function(kwbody, :fn).args[2:4] ==
        [Core.kwcall, :((; depth = 2)), :runner]
    @test StrictMode._opaque_function(:x, :fn) === :x
    site() = @assert_noboxing kernel(1.0)
    @test site() == 2.0
end

@testitem "a value boxed to be stored fails :noboxing, in both tiers" begin
    using StrictMode, StrictModeTest
    struct InlinePair
        a::Int
        b::Float64
    end
    struct HoldsVector
        v::Vector{Float64}
    end
    mutable struct AnyField
        x::Any
    end
    const RA = Base.RefValue{Any}
    # An isbits value written to a slot that holds a reference is heap-allocated first.
    ref_any!(r::RA, x::Float64) = (r[] = x; nothing)
    ref_struct!(r::RA, x::InlinePair) = (r[] = x; nothing)
    field!(m::AnyField, x::Int) = (m.x = x; nothing)
    abstract_element!(v::Vector{Real}, x::Float64) = (v[1] = x; nothing)
    union_with_reference!(r::Base.RefValue{Union{String, Int}}, x::Int) = (r[] = x; nothing)
    construct(x::Float64) = Some{Any}(x)
    iddict!(d::IdDict{Any, Int}, k::Symbol, x::Int) = (d[k] = x; nothing)   # a `jl_eqtable_put` taking `Any`
    set_global!(x::Float64) = (global BOXED_GLOBAL = x; nothing)
    # No box: the slot holds the value inline, or the reference stored already exists.
    typed!(v::Vector{Float64}, x::Float64) = (v[1] = x; nothing)
    isbits_union!(r::Base.RefValue{Union{Nothing, Int}}, x::Int) = (r[] = x; nothing)
    literal!(r::RA) = (r[] = 1.5; nothing)
    bool!(r::RA, x::Bool) = (r[] = x; nothing)
    byte!(r::RA, x::UInt8) = (r[] = x; nothing)
    singleton!(r::RA) = (r[] = nothing; nothing)
    narrowed!(r::RA, q::RA) = (y = q[]; y isa Float64 && (r[] = y); nothing)
    asserted!(r::RA, q::RA) = (r[] = q[]::Float64; nothing)
    not_isbits!(r::RA, x::HoldsVector) = (r[] = x; nothing)
    on_throw_path(r::RA, x::Float64) = x < 0 ? (r[] = x; error("negative")) : x
    for (f, T, boxes) in (
            (ref_any!, (RA, Float64), true), (ref_struct!, (RA, InlinePair), true), (field!, (AnyField, Int), true),
            (abstract_element!, (Vector{Real}, Float64), true),
            (union_with_reference!, (Base.RefValue{Union{String, Int}}, Int), true), (construct, (Float64,), true),
            (iddict!, (IdDict{Any, Int}, Symbol, Int), true), (set_global!, (Float64,), true),
            (typed!, (Vector{Float64}, Float64), false),
            (isbits_union!, (Base.RefValue{Union{Nothing, Int}}, Int), false), (literal!, (RA,), false),
            (bool!, (RA, Bool), false), (byte!, (RA, UInt8), false), (singleton!, (RA,), false),
            (narrowed!, (RA, RA), false), (asserted!, (RA, RA), false), (not_isbits!, (RA, HoldsVector), false),
            (on_throw_path, (RA, Float64), false),
        )
        scan = only(findings(f, T; guarantees = (:noboxing,)))
        @test StrictMode._failed(scan) == boxes
        @test StrictMode._failed(only(proof_findings(f, T; guarantees = (:noboxing,)))) == boxes
        boxes && @test scan.code === :SM0003
    end
    r = Ref{Any}(0)
    ref_any!(r, 1.0)
    @test @allocated(ref_any!(r, 2.0)) == 16
    @test @allocated(literal!(r)) == 0
end

@testitem "a value boxed to be passed fails :noboxing where the callee stores it, in both tiers" begin
    using StrictMode, StrictModeTest
    struct Holds
        x::Any
    end
    struct Pair2
        a::Float64
        b::Float64
    end
    # None of these specializes on `x`, so Julia compiles each once, for `Any`.
    @noinline store(@nospecialize(x)) = Holds(x)
    @noinline relay(@nospecialize(x)) = store(x)
    # `donotdelete` has a side effect, so no call of this is evaluated at compile time.
    @noinline store_unfolded(@nospecialize(x)) = (Base.donotdelete(x); Holds(x))
    @noinline read(@nospecialize(x)) = x isa Int ? x + 1 : 0
    @noinline domain(n) = n > 3 ? throw(DomainError(n)) : n
    store_int(n::Int) = store(n)
    store_struct(a::Float64, b::Float64) = store(Pair2(a, b))
    relay_int(n::Int) = relay(n)
    caught(n::Int) = try
        domain(n)
    catch
        -1
    end
    # No box: the reference exists before the call, or the callee keeps none.
    store_string(s::String) = store(s)
    store_bool(b::Bool) = store(b)
    on_throw_path(n::Int) = n < 0 ? (store(n); error("negative")) : n
    # Julia boxes `n` at this call too. AllocCheck compiles `read` for `Int` and lists no site, and the
    # scan is not stricter than the proof.
    read_int(n::Int) = read(n)
    # The box of a literal is a constant of the caller's code, so these allocate nothing when they run,
    # and the scan passes them. AllocCheck compiles the callee for `Float64`, where the argument is no
    # constant, and lists the box: the proof fails every such call that is not evaluated at compile
    # time. `store(1.5)` is evaluated then, except under code coverage, whose counters are a side effect.
    store_literal() = store(1.5)
    store_literal_unfolded() = store_unfolded(1.5)
    covered = !iszero(Base.JLOptions().code_coverage)
    for (f, T, boxes, proof_boxes) in (
            (store_int, (Int,), true, true), (store_struct, (Float64, Float64), true, true),
            (relay_int, (Int,), true, true), (caught, (Int,), true, true),
            (store_string, (String,), false, false), (store_bool, (Bool,), false, false),
            (on_throw_path, (Int,), false, false), (read_int, (Int,), false, false),
            (store_literal, (), false, covered), (store_literal_unfolded, (), false, true),
        )
        for g in (:noboxing, :noalloc)
            scan = only(findings(f, T; guarantees = (g,)))
            @test StrictMode._failed(scan) == boxes
            @test StrictMode._failed(only(proof_findings(f, T; guarantees = (g,)))) == proof_boxes
        end
    end
    keep!(r, f::F, args...) where {F} = (r[] = f(args...).x; nothing)
    r = Ref{Any}(0)
    bytes(r, f::F, args...) where {F} = @allocated keep!(r, f, args...)
    foreach(_ -> (bytes(r, store_literal), bytes(r, store_literal_unfolded), bytes(r, store_int, 1000)), 1:2)
    @test bytes(r, store_literal) == bytes(r, store_literal_unfolded) == 0
    @test bytes(r, store_int, 1000) == 16
    # The warning names the callee that stores the value.
    @test occursin("store", StrictMode._origin_note(store_int, (Int,); mode = :boxing))
end

@testitem ":noboxing passes a walk that reads Any elements and narrows each with isa" begin
    using StrictMode, StrictModeTest
    # Loading an element of a `Vector{Any}`, or of the `Memory{Any}` behind a `Dict{String, Any}`,
    # hands back a reference to an object that is already boxed: nothing is allocated. A walk that
    # narrows every value before using it boxes nothing and dispatches nothing, and both tiers say so.
    function walk_vec(x::Vector{Any})
        n = 0
        for y in x
            if y isa Int
                n += y
            elseif y isa Float64
                n += round(Int, y)
            elseif y isa String
                n += ncodeunits(y)
            elseif y isa Bool
                n += Int(y)
            elseif y isa Nothing
                n += 0
            elseif y isa Vector{Any}
                n += walk_vec(y)
            elseif y isa Dict{String, Any}
                n += walk_dict(y)
            end
        end
        return n
    end
    function walk_dict(d::Dict{String, Any})
        n = 0
        for (k, v) in d
            n += ncodeunits(k)
            if v isa Int
                n += v
            elseif v isa Float64
                n += round(Int, v)
            elseif v isa String
                n += ncodeunits(v)
            elseif v isa Bool
                n += Int(v)
            elseif v isa Nothing
                n += 0
            elseif v isa Vector{Any}
                n += walk_vec(v)
            elseif v isa Dict{String, Any}
                n += walk_dict(v)
            end
        end
        return n
    end
    first_isa(x::Vector{Any}) = x[1] isa Int
    getindex_isa(x::Vector{Any}) = (@noinline getindex(x, 1)) isa Int
    iterate_empty(x::Vector{Any}) = (y = @noinline iterate(x); y === nothing)
    lookup_asserted(d::Dict{String, Any}) = d["a"]::Int + 1
    D = Dict{String, Any}("a" => 1, "b" => Any[2, "xy", 1.0, true, nothing], "c" => Dict{String, Any}("d" => nothing))
    @test walk_dict(D) == 11
    for (f, T) in (
            (walk_dict, (Dict{String, Any},)), (walk_vec, (Vector{Any},)), (first_isa, (Vector{Any},)),
            (getindex_isa, (Vector{Any},)), (iterate_empty, (Vector{Any},)), (lookup_asserted, (Dict{String, Any},)),
        )
        @test !StrictMode._failed(only(findings(f, T; guarantees = (:noboxing,))))
        @test isnothing(StrictMode._alloc_signals(f, T; mode = :boxing).abscontainer)
        @test !StrictMode._failed(only(proof_findings(f, T; guarantees = (:noboxing,))))
    end
    # Iterating the containers inlines, so no `(element, state)` tuple survives to be allocated.
    for (f, T) in ((walk_dict, (Dict{String, Any},)), (walk_vec, (Vector{Any},)))
        @test !StrictMode._failed(only(findings(f, T; guarantees = (:noalloc,))))
        @test !StrictMode._failed(only(proof_findings(f, T; guarantees = (:noalloc,))))
    end
    @test (@test_logs @assert_noboxing walk_dict(D)) == 11
    @test all(
        f -> f.status === :pass,
        test_signatures([(walk_dict, (Dict{String, Any},)), (walk_vec, (Vector{Any},))]; guarantees = (:typestable, :noboxing))
    )
end

@testitem ":noboxing still fails the boxing and dispatch a reader of Any elements does itself" begin
    using StrictMode, StrictModeTest
    store_int!(x::Vector{Any}, n::Int) = (x[1] = n; nothing)
    build_ints(n::Int) = (v = Any[]; push!(v, n); v)
    build_strings(s::String) = (v = Any[]; push!(v, s); v)
    # Four methods: more than `max_methods`, so a call on an un-narrowed element is looked up at run time.
    kind(::Int) = 1
    kind(::Float64) = 2
    kind(::String) = 3
    kind(::Nothing) = 4
    dispatch_elem(x::Vector{Any}) = kind(x[1])
    add_elem(x::Vector{Any}) = x[1] + 1
    dispatch_value(d::Dict{String, Any}) = kind(d["a"])
    return_elem(x::Vector{Any}) = x[1]
    return_getindex(x::Vector{Any}) = @noinline getindex(x, 1)
    return_value(d::Dict{String, Any}) = d["a"]
    return_iterated(x::Vector{Any}) = (y = @noinline iterate(x); y === nothing ? 0 : y[1])
    return_asserted(x::Vector{Any}) = x[1]::Number
    return_barrier(x::Vector{Any}) = Base.inferencebarrier(x[1])
    function captured(n::Int)
        s = 0
        f = () -> (s += n)
        f()
        return s
    end
    for (f, T) in (
            (store_int!, (Vector{Any}, Int)), (build_ints, (Int,)), (build_strings, (String,)),
            (dispatch_elem, (Vector{Any},)), (add_elem, (Vector{Any},)), (dispatch_value, (Dict{String, Any},)),
            (return_elem, (Vector{Any},)), (return_getindex, (Vector{Any},)), (return_value, (Dict{String, Any},)),
            (return_iterated, (Vector{Any},)), (return_asserted, (Vector{Any},)), (return_barrier, (Vector{Any},)),
            (captured, (Int,)),
        )
        scan = only(findings(f, T; guarantees = (:noboxing,)))
        @test StrictMode._failed(scan)
        @test scan.code === :SM0003
    end
    # A container the function allocates is still named as the cause.
    @test StrictMode._alloc_signals(build_strings, (String,); mode = :boxing).abscontainer === Any
end

@testitem ":noboxing fails run-time dispatch on the elements of a container read from a field" begin
    using StrictMode, StrictModeTest
    # Reading the container is a load; what the Base callee does with each element is a dynamic call,
    # and both tiers find it there.
    struct RealHolder
        v::Vector{Real}
    end
    struct AnyHolder
        d::Dict{String, Any}
    end
    total(h::RealHolder) = sum(h.v)
    show_all(h::RealHolder) = foreach(println, h.v)
    total_values(h::AnyHolder) = sum(values(h.d))
    for (f, T) in ((total, (RealHolder,)), (show_all, (RealHolder,)), (total_values, (AnyHolder,)))
        @test StrictMode._failed(only(findings(f, T; guarantees = (:noboxing,))))
        @test StrictMode._failed(only(proof_findings(f, T; guarantees = (:noboxing,))))
    end
end

@testitem "the scan still reports a read from an inline isbits-union slot" begin
    using StrictMode
    # An isbits union is stored inline, so the element is copied out rather than handed back as a
    # reference; the scan reports such a load whatever is done with it. The proof does not report
    # these two shapes.
    first_union(v::Vector{Union{Int, Float64}}) = v[1]
    first_maybe(m::Memory{Union{Nothing, Int}}) = m[1]
    for (f, T) in ((first_union, (Vector{Union{Int, Float64}},)), (first_maybe, (Memory{Union{Nothing, Int}},)))
        @test StrictMode._failed(only(findings(f, T; guarantees = (:noboxing,))))
    end
end

@testitem "the scan fails an isbits value merged with a loaded element into a reference" begin
    using StrictMode, StrictModeTest
    # A value that is `Any` on one path and an `Int` or a `Float64` on another is carried as a
    # reference, so the isbits path allocates a box for it: 32 bytes per call of `acc_float` on
    # `Any[1.0, 2.0, 3]`, 16 of `best`. The load of the element itself allocates nothing.
    function acc_float(x::Vector{Any})
        s = x[1]
        for y in x
            y isa Float64 && (s = y + 1.0)
        end
        return s isa Float64
    end
    function best(d::Dict{String, Any})
        b = d["a"]
        for (k, v) in d
            v isa Int && (b = v * 2)
        end
        return b isa Int
    end
    @noinline sinkany(@nospecialize(t)) = t isa Tuple
    phi_invoke(x::Vector{Any}, n::Int) = sinkany(n > 0 ? x[1] : n)
    get_default(d::Dict{String, Any}, n::Int) = sinkany(get(d, "a", n))
    get_default_f(d::Dict{String, Any}, y::Float64) = sinkany(get(d, "a", y * 2))
    # `get` is compiled for an `Int` default whose value it does not see, and boxes it to return it;
    # a small integer takes its box from a table at run time, which the code does not show.
    get_const(d::Dict{String, Any}) = sinkany(get(d, "a", 0))
    narrow_isa(x::Vector{Any}, n::Int) = (v = n > 0 ? x[1] : n; v isa Int)
    any_local(c::Bool, n::Int, r::Base.RefValue{Any}) = sinkany(c ? r[] : n)
    @noinline pick(x::Vector{Any}, n::Int) = n > 0 ? x[1] : n
    f_pick(x::Vector{Any}, n::Int) = pick(x, n) isa Int
    @noinline pickd(d::Dict{String, Any}, n::Int) = n > 0 ? d["a"] : n
    f_pickd(d::Dict{String, Any}, n::Int) = pickd(d, n) isa Int
    @noinline pickt(x::Vector{Any}, n::Int) = (n > 0 ? x[1] : n, n)
    f_pickt(x::Vector{Any}, n::Int) = pickt(x, n)[1] isa Int
    @noinline pickr(r::Base.RefValue{Any}, n::Int) = n > 0 ? r[] : n
    f_pickr(r::Base.RefValue{Any}, n::Int) = pickr(r, n) isa Int
    x = Any[1.0, 2.0, 3]
    acc_float(x)
    @test @allocated(acc_float(x)) > 0
    for (f, T) in (
            (acc_float, (Vector{Any},)), (best, (Dict{String, Any},)), (phi_invoke, (Vector{Any}, Int)),
            (get_default, (Dict{String, Any}, Int)), (get_default_f, (Dict{String, Any}, Float64)),
            (f_pick, (Vector{Any}, Int)), (f_pickd, (Dict{String, Any}, Int)), (f_pickt, (Vector{Any}, Int)),
            (f_pickr, (Base.RefValue{Any}, Int)),
            (get_const, (Dict{String, Any},)), (narrow_isa, (Vector{Any}, Int)),
            (any_local, (Bool, Int, Base.RefValue{Any})),
        )
        for g in (:noboxing, :noalloc)
            @test StrictMode._failed(only(findings(f, T; guarantees = (g,))))
            @test StrictMode._failed(only(proof_findings(f, T; guarantees = (g,))))
        end
    end
end

@testitem "a merge of loaded elements with references and constants boxes nothing" begin
    using StrictMode, StrictModeTest
    # Every path of these merges carries a reference that already exists: another element, a `String`,
    # a constant, a singleton, or a `Bool`, whose box is one of two constants.
    @noinline sinkany(@nospecialize(t)) = t isa Tuple
    two_elems(x::Vector{Any}, n::Int) = sinkany(n > 0 ? x[1] : x[2])
    elem_string(x::Vector{Any}, s::String, n::Int) = sinkany(n > 0 ? x[1] : s)
    elem_const(x::Vector{Any}, n::Int) = sinkany(n > 0 ? x[1] : 0)
    elem_bool(x::Vector{Any}, n::Int) = sinkany(n > 0 ? x[1] : n < -3)
    get_nothing(d::Dict{String, Any}) = sinkany(get(d, "a", nothing))
    @noinline pick_const(x::Vector{Any}, n::Int) = n > 0 ? x[1] : 0
    callee_const(x::Vector{Any}, n::Int) = pick_const(x, n) isa Int
    for (f, T) in (
            (two_elems, (Vector{Any}, Int)), (elem_string, (Vector{Any}, String, Int)),
            (elem_const, (Vector{Any}, Int)), (elem_bool, (Vector{Any}, Int)),
            (get_nothing, (Dict{String, Any},)), (callee_const, (Vector{Any}, Int)),
        )
        for g in (:noboxing, :noalloc)
            @test !StrictMode._failed(only(findings(f, T; guarantees = (g,))))
            @test !StrictMode._failed(only(proof_findings(f, T; guarantees = (g,))))
        end
    end
end
