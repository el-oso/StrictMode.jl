# StrictMode with no proof tier installed: only the packages this environment lists directly are
# loadable. Two things can only be checked here. StrictMode must not load AllocCheck, JET, TrimCheck
# or StrictModeTest, however it reaches them; and a child process StrictMode starts must work with
# only an environment's direct dependencies, which the main test environment, listing many, hides.
using StrictMode
using Test

const BACKENDS = ("AllocCheck", "JET", "TrimCheck", "StrictModeTest")

@testset "StrictMode standalone (no proofs installed)" begin
    # The isolation is asserted first: without `JULIA_LOAD_PATH="@"` the global environment stays on
    # the load path, and the checks below would test the developer's machine rather than the repo.
    @test !any(p -> occursin(r"^@v#\.#$", p), LOAD_PATH)
    @test !any(p -> p == "@stdlib", LOAD_PATH)
    @test StrictMode.checks_enabled()
    @test !StrictMode.proofs_loaded()

    @testset "each kind of check runs without loading a proof backend" begin
        dot3(a, b) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
        A = (1.0, 2.0, 3.0)
        @test (@assert_noalloc dot3(A, A)) === 14.0
        @test (@assert_typestable dot3(A, A)) === 14.0
        @test (@strict dot3(A, A)) === 14.0
        @strict_function sf_ok(x::Float64, y::Float64) = x * y + 1.0
        @test sf_ok(2.0, 3.0) === 7.0
        @test all(f -> f.status === :pass, findings(dot3, (typeof(A), typeof(A))))
        @test audit(StrictMode; sweep = true, guarantees = (:typestable,)) isa Vector
    end

    @testset "memsafe probe runs in an environment that does not list Serialization" begin
        # The probe's child process loads only this environment. It must read its arguments through
        # StrictMode's own import, or every probe errors where `Serialization` is not a direct dep.
        include(joinpath(@__DIR__, "..", "memsafe_kernels.jl"))
        r = StrictMode.memsafe_report(memsafe_inbounds_kernel!, zeros(3), [1.0, 2.0, 3.0])
        @test isnothing(r.violation)
    end

    # Asked of the modules this process loaded, not of what the environment lists: a backend that
    # StrictMode's own [deps] pulls in is loaded here although no environment names it directly.
    @testset "no proof backend was loaded" begin
        loaded = Set(id.name for id in keys(Base.loaded_modules))
        # TypeContracts is a dependency of StrictMode and of nothing listed here, so finding it shows
        # the set holds what StrictMode itself loaded.
        @test "TypeContracts" in loaded
        for name in BACKENDS
            @test name ∉ loaded
        end
    end
end
