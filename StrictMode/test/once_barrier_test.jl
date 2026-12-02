@testitem "OncePerProcess-memoized calibrator passes @test_noalloc (issue #14 acceptance)" begin
    using StrictMode, StrictModeTest
    # The `ger!` DRAM-path repro shape: a per-process calibration measured once via
    # Base.OncePerProcess, alloc-free on every steady-state call thereafter.
    _measure_np() = length(rand(4))
    const _NP_ONCE = Base.OncePerProcess{Int}(_measure_np)
    @inline _ger_np() = _NP_ONCE()
    steady(x::Int) = x + _ger_np()

    sig = StrictMode._alloc_signals(steady, (Int,))
    @test sig.barrier
    @test !sig.alloc
    @test !sig.boxing

    val = @test_noalloc steady(1)
    @test val == 5
end

@testitem "set_ignore_barrier!(false) reverts to strict AllocCheck (barrier no longer exempted)" begin
    using StrictMode, StrictModeTest
    _measure_np2() = length(rand(4))
    const _NP_ONCE2 = Base.OncePerProcess{Int}(_measure_np2)
    steady2(x::Int) = x + _NP_ONCE2()

    old = StrictModeTest.ignore_barrier()
    StrictModeTest.set_ignore_barrier!(false)
    try
        @test_throws StrictViolation (@test_noalloc steady2(1))
    finally
        StrictModeTest.set_ignore_barrier!(old)
    end
    # restored: exemption active again
    @test (@test_noalloc steady2(2)) == 6
end

@testitem "register_alloc_barrier! exempts a hand-rolled memoization pattern" begin
    using StrictMode, StrictModeTest
    # The allocated buffer ESCAPES into a global sink. Without that, its only use is `length`, and
    # both Julia versions' optimizers elide the allocation entirely (measured 0 B) — AllocCheck then
    # correctly reports nothing to flag and the "reds like any allocating steady state" premise below
    # is vacuous. Escaping it keeps the cold path a real, provable allocation on 1.12 and 1.13 alike.
    const _SINK = Ref{Any}(nothing)
    const _HANDROLLED = Ref{Union{Nothing, Int}}(nothing)
    @noinline function _handrolled_calibrator()
        v = _HANDROLLED[]
        v === nothing || return v
        a = rand(4)
        _SINK[] = a
        v2 = length(a)
        _HANDROLLED[] = v2
        return v2
    end
    hr(x::Int) = x + _handrolled_calibrator()

    # Not registered yet — reds like any other allocating steady state.
    @test_throws StrictViolation (@test_noalloc hr(1))

    memoized = _handrolled_calibrator()   # warm it up so the expected value is known
    StrictMode.register_alloc_barrier!(_handrolled_calibrator)
    try
        @test (@test_noalloc hr(1)) == 1 + memoized
    finally
        empty!(StrictMode._ALLOC_BARRIERS)
        StrictMode.clear_cache!()
    end
end

@testitem "a genuinely-allocating steady state (no barrier involved) still fails unconditionally" begin
    using StrictMode, StrictModeTest
    # Same escape trick: `length(rand(4))` alone is elided by both optimizers (0 B measured).
    _sink2 = Ref{Any}(nothing)
    really_allocates(x::Int) = (a = rand(4); _sink2[] = a; x + length(a))
    # The fixture must still BE bad. An optimizer that learns to elide this allocation turns every
    # assertion below into a tautology, and nothing else here would notice — that is how the
    # escaping-sink shape had to be introduced in the first place.
    really_allocates(1)                                   # compile before measuring
    @test @allocated(really_allocates(1)) > 0
    @test_throws StrictViolation (@test_noalloc really_allocates(1))

    sig = StrictMode._alloc_signals(really_allocates, (Int,))
    @test !sig.barrier
    @test sig.alloc
end

@testitem "a user function merely TAKING a once-guard as an argument is not itself a barrier" begin
    using StrictMode, StrictModeTest
    # `_mi_is_barrier` matches OncePerProcess/OncePerThread at parameter 2 because that's where
    # Base's OWN cold-path init closure carries it (init_perprocesss(closure, once, state)) — but
    # a USER function with that exact parameter shape (a once-guard as its own 2nd argument) is
    # NOT that closure, and must not be silently treated as one: this function genuinely allocates
    # on every call, real bug this test pins down (a prior version wrongly reported it clean via
    # `mi.def.module` not being checked).
    const _NPBP_ONCE = Base.OncePerProcess{Int}(() -> 1)
    const _NPBP_SINK = Ref{Any}(nothing)
    # The allocation ESCAPES into a sink. Without that it feeds only `length`, LLVM removes it, and
    # the call measures 0 bytes — so "the callee's own allocation is not hidden" would be asserted
    # against a callee that does not allocate, and the assertion would hold for the wrong reason.
    @noinline function helper(o::Base.OncePerProcess{Int}, n::Int)
        v = Vector{Float64}(undef, n)
        _NPBP_SINK[] = v
        return o() + length(v)
    end
    caller(n::Int) = helper(_NPBP_ONCE, n)

    caller(4)                 # compile before measuring
    @test @allocated(caller(4)) > 0

    sig = StrictMode._alloc_signals(caller, (Int,))
    @test sig.barrier         # the OncePerProcess call inside `caller` is still correctly recognized
    @test sig.alloc           # but `helper`'s OWN allocation must NOT be hidden by that recognition

    @test_throws StrictViolation (@test_noalloc caller(4))
end

@testitem "a barrier call that ALSO takes an abstract-eltype container from a callee is not exempted (the proof must not be laxer than the scan)" begin
    using StrictMode, StrictModeTest
    # Without also checking `abscontainer`, the exemption gate would pass :full while :fast's own
    # `_findings_fast` correctly fails via `sig.abscontainer !== nothing` (check.jl) — a barrier
    # call with an UNRELATED abstract-container risk must still be caught by :full.
    _measure_ac() = length(rand(4))
    const _AC_ONCE = Base.OncePerProcess{Int}(_measure_ac)
    struct AbsContainerHolder
        v::Vector{Real}
    end
    # A container a callee returns is counted: the scan cannot tell whether the callee made it. A
    # container read from a field of the argument is not (`_reads_container`).
    @noinline ac_vec(h::AbsContainerHolder) = h.v
    lenplus(h::AbsContainerHolder) = length(ac_vec(h)) + _AC_ONCE()

    sig = StrictMode._alloc_signals(lenplus, (AbsContainerHolder,))
    @test sig.barrier
    @test !sig.alloc
    @test !sig.boxing
    @test sig.abscontainer !== nothing

    @test_throws StrictViolation (@test_noalloc lenplus(AbsContainerHolder(Real[1, 2])))
end

@testitem "OncePerThread is also recognized end-to-end (not just the bare type predicate)" begin
    using StrictMode, StrictModeTest
    # Exercise the REAL detection path (_alloc_signals -> _mi_is_barrier), not just
    # _is_base_barrier_type in isolation — a bare type-predicate pass doesn't prove the :invoke
    # scan actually recognizes it (this gap is exactly what let OncePerTask ship un-detected
    # despite `_is_base_barrier_type` trivially returning true for it).
    _measure_pt() = length(rand(4))
    const _PT_ONCE = Base.OncePerThread{Int}(_measure_pt)
    pt_steady(x::Int) = x + _PT_ONCE()

    sig = StrictMode._alloc_signals(pt_steady, (Int,))
    @test sig.barrier
    @test !sig.alloc
    @test !sig.boxing
    @test (@test_noalloc pt_steady(1)) == 1 + _PT_ONCE()
end

@testitem "OncePerTask is NOT auto-recognized (different Base implementation, no detectable :invoke)" begin
    using StrictMode, StrictModeTest
    # OncePerTask is implemented via the current task's `.storage` IdDict (jl_eqtable_get/put),
    # fully inlined into the caller — there is no non-inlined callee boundary for the :invoke-based
    # mechanism to detect, unlike OncePerProcess/OncePerThread's cold-path init closure. Pin this
    # down explicitly so a future "let's add OncePerTask to _BASE_BARRIER_TYPES" doesn't silently
    # ship a barrier that's never actually detected (that's exactly how it shipped wrong the first
    # time — the only prior test checked the bare `_is_base_barrier_type` predicate, not real
    # detection through `_alloc_signals`).
    _measure_ptk() = length(rand(4))
    const _PTK_ONCE = Base.OncePerTask{Int}(_measure_ptk)
    ptk_steady(x::Int) = x + _PTK_ONCE()

    @test !StrictMode._is_base_barrier_type(Base.OncePerTask{Int, typeof(_measure_ptk)})
    sig = StrictMode._alloc_signals(ptk_steady, (Int,))
    @test !sig.barrier
    # Documents the workaround: wrap it in a registered function instead.
    @noinline _ptk_wrapper() = _PTK_ONCE()
    ptk_wrapped(x::Int) = x + _ptk_wrapper()
    StrictMode.register_alloc_barrier!(_ptk_wrapper)
    try
        @test (@test_noalloc ptk_wrapped(1)) == 1 + _PTK_ONCE()
    finally
        empty!(StrictMode._ALLOC_BARRIERS)
        StrictMode.clear_cache!()
    end
end

@testitem "OncePerProcess/OncePerThread type predicate; Int is not a barrier type" begin
    using StrictMode
    @test StrictMode._is_base_barrier_type(Base.OncePerProcess{Int, typeof(identity)})
    @test StrictMode._is_base_barrier_type(Base.OncePerThread{Int, typeof(identity)})
    @test !StrictMode._is_base_barrier_type(Int)
end

@testitem "the founding runtime-tuple-index boxing trap still flags (getfield exemption is index-const-only)" begin
    using StrictMode
    # t[i] with a RUNTIME i on a heterogeneous Tuple lowers to Core.getfield(t, i, ...) with a
    # non-constant field argument — must NOT be caught by the getfield-is-always-safe exemption
    # added for OncePerProcess's named-field reads (a compile-time-constant field argument).
    boxy(t::Tuple{Int, Float64, Float32}) = (
        s = 0.0; for i in 1:3
            s += t[i]
        end; s
    )
    sig = StrictMode._alloc_signals(boxy, (Tuple{Int, Float64, Float32},))
    @test sig.boxing
end

@testitem "the barrier exemption is consistent across every noalloc entry point" begin
    using StrictMode, StrictModeTest
    # The barrier exemption lives in one place (`_checked_allocs`), and every entry point that runs
    # AllocCheck must route through it: a `@test_noalloc` gate, the drivers, and `divergence_report`'s
    # diagnostic signal labels (an auxiliary raw-AllocCheck call, not the `.diverged` comparison
    # itself). Otherwise a barrier-exempted function passes one entry point while reding at another,
    # or shows a phantom "proof:alloc-sites=N" label in a report that no longer actually diverges.
    _measure_cc() = length(rand(4))
    const _CC_ONCE = Base.OncePerProcess{Int}(_measure_cc)
    steady_cc(x::Int) = x + _CC_ONCE()

    @strict_function steady_cc2(x::Int) = x + _CC_ONCE()
    @test steady_cc2(1) == 1 + _CC_ONCE()

    d = divergence_report(steady_cc, (Int,); guarantees = (:noalloc,))
    @test isempty(d)
    @test !any(l -> startswith(l, "proof:alloc-sites="), d.proof_signals)
end

@testitem "a callable object is a barrier by its type, and registered as the type" begin
    using StrictMode

    module CallableBarrier
    struct Table
        n::Int
    end
    @noinline (t::Table)() = zeros(t.n)
    @noinline (t::Table)(k::Int; scale::Int = 1) = zeros(t.n * k * scale)
    use4() = Table(4)()[1]
    use5() = Table(5)()[1]
    useany(t::Table) = t()[1]
    usekw(t::Table) = t(2; scale = 3)[1]
    @noinline singleton() = zeros(3)
    usesingleton() = singleton()[1]
    end
    C = CallableBarrier
    status(f, T = ()) = only(findings(f, T; guarantees = (:noalloc,))).status

    # The scan sees the callee's type and no value, so one instance cannot be registered apart
    # from the others. Asking for that is refused, and the message says what can be registered.
    @test_throws "a barrier is matched on the callee's type, so it would cover every `Table`" register_alloc_barrier!(C.Table(4))
    @test_throws "register_alloc_barrier!(Table)" register_alloc_barrier!(C.Table(4))
    captured = let n = 3
        () -> zeros(n)
    end
    @test_throws "would cover every" register_alloc_barrier!(captured)
    @test isempty(filter(g -> g isa C.Table, StrictMode._barrier_functions()))
    @test StrictMode._failed(only(findings(C.use4, (); guarantees = (:noalloc,))))

    # The type is every instance, and says so at the call.
    @test isnothing(register_alloc_barrier!(C.Table))
    @test status(C.use4) !== :fail
    @test status(C.use5) !== :fail
    @test status(C.useany, (C.Table,)) !== :fail
    @test status(C.usekw, (C.Table,)) !== :fail
    # Building one is not calling one.
    build(n) = CallableBarrier.Table(n)
    @test status(build, (Int,)) === :pass

    # A function is its own type's one instance.
    @test StrictMode._failed(only(findings(C.usesingleton, (); guarantees = (:noalloc,))))
    @test isnothing(register_alloc_barrier!(C.singleton))
    @test status(C.usesingleton) !== :fail

    for f in (C.Table, C.singleton)
        delete!(StrictMode._ALLOC_BARRIERS, f)
        store = StrictMode._store_for(Base.moduleroot(parentmodule(C)), StrictMode._LOCAL_BARRIERS)
        isnothing(store) || filter!(g -> g !== f, store)
    end
    StrictMode._BARRIER_GEN[] += 1
    StrictMode.clear_cache!()
end

@testitem "a callable object is a barrier through its keyword body" begin
    using StrictMode, StrictModeTest

    module KwBarrier
    struct KwTable
        n::Int
    end
    # Large enough not to inline, and without `@noinline`: the keyword sorter then inlines into the
    # caller, and what survives is the keyword body, which lowering names `#_#N`.
    function (t::KwTable)(k::Int; s::Int = 1)
        v = zeros(t.n * k * s)
        for i in eachindex(v), j in 1:k
            v[i] += sin(i * j)
        end
        return sum(v)
    end
    u(t::KwTable) = t(2; s = 3)
    # Another callable's keyword body that takes a `KwTable` argument is not the barrier.
    struct Other end
    function (o::Other)(t::KwTable; s::Int = 1)
        v = zeros(t.n * s)
        for i in eachindex(v)
            v[i] += sin(i)
        end
        return sum(v)
    end
    w(o::Other, t::KwTable) = o(t; s = 2)
    end
    K = KwBarrier
    T = (K.KwTable,)
    @test StrictMode._failed(only(findings(K.u, T; guarantees = (:noalloc,))))
    register_alloc_barrier!(K.KwTable)
    try
        @test only(findings(K.u, T; guarantees = (:noalloc,))).status !== :fail
        @test !StrictMode._failed(only(proof_findings(K.u, T; guarantees = (:noalloc,))))
        @test StrictModeTest._barrier_frame_name(StrictModeTest._raw_allocs(K.u, T)) === :KwTable
        @test StrictMode._failed(only(findings(K.w, (K.Other, K.KwTable); guarantees = (:noalloc,))))
    finally
        delete!(StrictMode._ALLOC_BARRIERS, K.KwTable)
        store = StrictMode._store_for(Base.moduleroot(parentmodule(K)), StrictMode._LOCAL_BARRIERS)
        isnothing(store) || filter!(g -> g !== K.KwTable, store)
        StrictMode._BARRIER_GEN[] += 1
        StrictMode.clear_cache!()
    end
end
