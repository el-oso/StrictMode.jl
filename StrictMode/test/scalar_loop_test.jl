# F20: scalar_fp_loops / @assert_no_scalar_loops

@testitem "F20 scalar loop scan — positive and negative" tags = [:f20] begin
    using StrictMode, StrictModeTest

    # Positive case: a scalar FP accumulator loop. The loop-carried `phi double` survives
    # even after unrolling, and no `<N x double>` vector ops are emitted (no @simd, no Vec).
    # @noinline keeps the function body from being absorbed into a caller's IR.
    @noinline function scalar_sum(x::Vector{Float64}, n::Int)
        s = 0.0
        i = 1
        while i <= n          # while + explicit index: harder for LLVM to auto-vectorize
            s += x[i]
            i += 1
        end
        return s
    end

    # Negative case: explicit Vec SIMD emits <N x double> regardless of CPU target.
    using SIMD: Vec, vload, vstore
    @noinline function vec_scale!(y::Vector{Float64}, x::Vector{Float64})
        @inbounds for i in 1:8:length(x)
            vstore(vload(Vec{8, Float64}, x, i) * 2.0, y, i)
        end
        return y
    end

    # Warm both so IR is compiled.
    A = rand(64)
    scalar_sum(A, 64)
    vec_scale!(zeros(64), A)

    # scalar_sum: loop-carried phi double + scalar fadd → true.
    @test scalar_fp_loops(scalar_sum, (Vector{Float64}, Int)) == true

    # vec_scale!: explicit Vec → vectorized → false.
    @test scalar_fp_loops(vec_scale!, (Vector{Float64}, Vector{Float64})) == false

    # @assert_no_scalar_loops reports the scalar case (a heuristic, so it warns).
    @test_logs (:warn,) match_mode = :any (@assert_no_scalar_loops scalar_sum(A, 64))

    # @assert_no_scalar_loops passes on the vectorized case.
    y = zeros(64)
    @test (@assert_no_scalar_loops vec_scale!(y, A)) === y

    # Batch path: :no_scalar_loops is a first-class guarantee in `findings` (value-free).
    fs = findings(scalar_sum, (Vector{Float64}, Int); guarantees = (:no_scalar_loops,))
    @test only(fs).status === :fail
    gs = findings(vec_scale!, (Vector{Float64}, Vector{Float64}); guarantees = (:no_scalar_loops,))
    @test only(gs).status === :pass
    @test_throws StrictViolation test_signatures([(scalar_sum, (Vector{Float64}, Int))]; guarantees = (:no_scalar_loops,))
end

@testitem "F20 scalar loop scan — hand-written tail vs. LLVM epilogue (issue #22)" tags = [:f20] begin
    using StrictMode
    using SIMD: Vec, vload, vstore

    # A hand-vectorized SIMD.jl main loop followed by a hand-written *scalar* cleanup loop for
    # the n % 8 remainder — the defect this check exists to catch: the scalar tail runs at
    # native speed for at most 7 elements, but nothing stops it from running unbounded scalar
    # work if the width assumption is wrong elsewhere.
    @noinline function body_plus_scalar_tail!(p::Ptr{Float64}, n::Int, a::Float64)
        V = Vec{8, Float64}
        i = 0
        while i + 8 <= n
            vstore(muladd(vload(V, p + i * 8), V(a), vload(V, p + i * 8)), p + i * 8)
            i += 8
        end
        while i < n
            unsafe_store!(p, muladd(a, unsafe_load(p, i + 1), unsafe_load(p, i + 1)), i + 1)
            i += 1
        end
        nothing
    end

    # Same kernel, but the remainder is a masked SIMD store instead of a scalar loop — the fix
    # for the case above. No scalar loop should be reported.
    @noinline function body_plus_masked_tail!(p::Ptr{Float64}, n::Int, a::Float64)
        V = Vec{8, Float64}
        i = 0
        while i + 8 <= n
            vstore(muladd(vload(V, p + i * 8), V(a), vload(V, p + i * 8)), p + i * 8)
            i += 8
        end
        if i < n
            m = Vec((1, 2, 3, 4, 5, 6, 7, 8)) <= (n - i)
            vstore(muladd(vload(V, p + i * 8, m), V(a), vload(V, p + i * 8, m)), p + i * 8, m)
        end
        nothing
    end

    # A plain `@simd` loop with no hand-vectorized code anywhere in the function. LLVM's own
    # vectorizer wraps it in a scalar remainder loop (bounded to under one vector width); that
    # remainder is not a defect and firing on it would make `true` carry no information, since
    # essentially every `@simd` loop gets one.
    @noinline function vector_kernel!(y::Vector{Float64}, a::Float64)
        @inbounds @simd for i in eachindex(y)
            y[i] = muladd(a, y[i], 1.0)
        end
        nothing
    end

    p = Base.unsafe_convert(Ptr{Float64}, Libc.malloc(64 * sizeof(Float64)))
    body_plus_scalar_tail!(p, 64, 2.0)
    body_plus_masked_tail!(p, 64, 2.0)
    Libc.free(p)
    vector_kernel!(zeros(64), 2.0)

    # False negative (issue #22): a hand-written scalar tail alongside a hand-vectorized main
    # loop must now be flagged, even though the function also contains vector ops.
    @test scalar_fp_loops(body_plus_scalar_tail!, (Ptr{Float64}, Int, Float64)) == true

    # The masked-tail fix must not be flagged.
    @test scalar_fp_loops(body_plus_masked_tail!, (Ptr{Float64}, Int, Float64)) == false

    # False positive (issue #22): LLVM's own `@simd` scalar epilogue must not be flagged.
    #
    # Coupled to the compiled output rather than guarded on it. Forced bounds checks and coverage
    # instrumentation each suppress vectorization — and where they do, this loop really IS a scalar
    # one, so the detector must say so. Asserting that the two agree holds in every configuration
    # and checks more than asserting `false` where the loop happens to vectorize; skipping the other
    # configuration would leave it unchecked, and a skip counts as green.
    @test scalar_fp_loops(vector_kernel!, (Vector{Float64}, Float64)) ==
        !StrictMode._vectorized(vector_kernel!, (Vector{Float64}, Float64))
end

@testitem "a latch that names its loop header first is a loop" begin
    using StrictMode
    # `br i1 %c, label %HEADER, label %EXIT`: LLVM lists the back edge first as often as last.
    first_ = "L5:\n  %a = fadd double %x, %y\n  br i1 %c, label %L5, label %L9\nL9:\n  br label %L9"
    last_ = "L5:\n  %a = fadd double %x, %y\n  br i1 %c, label %L9, label %L5\nL9:\n  br label %L9"
    @test length(StrictMode._loop_regions(first_)) == 2
    @test length(StrictMode._loop_regions(last_)) == 2
    @test StrictMode._scalar_fp_loops(first_)
    @test StrictMode._scalar_fp_loops(last_)
end

@testitem "a loop that only counts is not a scalar hot loop" begin
    using StrictMode
    fn(body) = """
    define i64 @julia_f_1(i64 signext %value_phi69) {
    L57.preheader:
      br label %L178.us

    L178.us:                                          ; preds = %L178.us, %L57.preheader
      %value_phi4.us = phi i64 [ %11, %L178.us ], [ 0, %L57.preheader ]
    $(body)  %.not50.us = icmp eq i64 %value_phi4.us, %value_phi69
      br i1 %.not50.us, label %L189, label %L178.us

    L189:                                             ; preds = %L178.us
      ret i64 0
    }
    """
    step = "  %11 = add i64 %value_phi4.us, 6\n"
    @test length(StrictMode._loop_regions(fn(step))) == 1
    @test !StrictMode._scalar_fp_loops(fn(step))
    @test !StrictMode._scalar_fp_loops(fn("  %11 = add nuw nsw i64 %value_phi4.us, 6\n"))
    # Any work makes it a scalar loop: a loaded value added up, or an add of two loop values.
    sum_ = "  %s = phi i64 [ %s2, %L178.us ], [ 0, %L57.preheader ]\n"
    @test StrictMode._scalar_fp_loops(fn(sum_ * step * "  %v = load i64, ptr %p, align 8\n  %s2 = add i64 %s, %v\n"))
    @test StrictMode._scalar_fp_loops(fn(sum_ * step * "  %s2 = add i64 %s, %value_phi4.us\n"))
    for work in (
            "  %x = mul i64 %value_phi4.us, 3\n", "  store i64 %value_phi4.us, ptr %p, align 8\n",
            "  call void @g(i64 %value_phi4.us)\n", "  %q = getelementptr i8, ptr %p, i64 %value_phi4.us\n",
        )
        @test StrictMode._scalar_fp_loops(fn(step * work))
    end
end
