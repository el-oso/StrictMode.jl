# API Reference

```@meta
CurrentModule = StrictMode
```

```@index
```

```@docs
StrictMode.StrictMode
```

## Per-call guarantees

These go at a call site. Each one evaluates its arguments once and hands back the call's value, so
you can wrap an expression and leave the rest of your code alone. With checks disabled they expand
to the bare call.

An option is written `name = value` before the call, as in `@assert_noalloc types = (Vector{Float64},) f(x)`.
A name the macro does not have is an error at macro expansion that lists the accepted ones, so a
misspelled or removed option is never dropped with the call left to run at its defaults. The same
holds for a guarantee name in `guarantees = (…)`, which is checked before a sweep starts.

An `only` or `exempt` entry that matches no function with a method in the module raises too, and so
does a `stop` entry the walk of `reach_report` never meets: a misspelled `only` scopes a sweep to
nothing and returns the clean result of a module with nothing wrong in it. A predicate function is
taken as given.

```@docs
@assert_noalloc
@assert_noboxing
@assert_typestable
@assert_inlined
@assert_owned
@assert_vectorized
@assert_no_scalar_loops
@assert_no_spill
@assert_effects
@strict
@kernel
```

## Performance diagnostics

Non-failing diagnostics that help you understand why a kernel is fast or slow. `kernel_report`
and `register_report` read the compiled output (LLVM IR and native assembly respectively) and
report intensity, register pressure, and signals like alignment, masking, and serial dependencies.
`descend` drops you into an interactive code inspector. `scalar_fp_loops` is the programmatic
version of `@assert_no_scalar_loops`; `spill_report` is the programmatic version of
[`@assert_no_spill`](@ref). `mca_report`/`@assert_mca` go one step further and estimate
steady-state throughput/IPC via `llvm-mca` (an optional, ~680MiB `LLVM_full_jll` weak dependency —
see [`mca_available`](@ref)); unlike every other guarantee here `@assert_mca` never
fails on its own, only on an explicit `max_rthroughput=`/`min_ipc=` bound you supply, since a
naive whole-function `llvm-mca` run can disagree with ground truth (see its docstring).

```@docs
kernel_report
register_report
spill_report
SpillReport
scalar_fp_loops
descend
mca_report
McaReport
@assert_mca
```

## Static-binary compatibility

Tools for checking compatibility with `juliac --trim=safe`. `@assert_trim_compatible` **reports**;
`StrictModeTest`'s `@test_trim_compatible` gates, running juliac's own `verify_typeinf_trim`
verifier — against **stock** Base by default, and against the patched Base juliac itself compiles
once `StrictModeTest.set_juliac_patches!(true)` is on. A rejection says which of the two it came
from, because only the second is a juliac verdict. The reactive `explain_trim` translates a real build log.

The static-scan path has one known coverage gap it can't heuristically close without
false-positiving on safe code: N simultaneous small-`Union` arguments whose specialization count
can exceed juliac's reachability limit on a large/opaque callee. A PASS reached only via the
static scan logs a one-time session note about this — in a session, not while generating output,
so a package asserting at precompile does not hand the note to every consumer who builds it. See
[`@assert_trim_compatible`](@ref)'s docstring for why, and use
`StrictModeTest.@test_trim_compatible` when it matters.

```@docs
@assert_trim_compatible
explain_trim
```

## Memory safety

[`@assert_memsafe`](@ref)/`memsafe_report` catch out-of-bounds array reads/writes in unsafe SIMD
kernels **deterministically** instead of flakily, via a guard-page (electric-fence style) harness:
`Array` arguments are copied into `mmap`-backed buffers flush against a trailing `PROT_NONE` guard
region, so an access one element past the intended bounds faults on every run rather than only when
the next page happens to be unmapped. The probe always runs in a subprocess, so a fatal
out-of-bounds *read* (otherwise uncatchable) is detected from how the child died
instead of crashing your session; a *write* is localized by a poisoned canary read back before the
child touches the guard pages. Needs no extra dependency (`Serialization`, used for subprocess
argument marshaling, is a core dep), and is scoped to `Array` arguments —
arguments it cannot guard are listed in the report's `unguarded` field, and `@assert_memsafe`
rejects the ones the caller can materialize. See the docstring for the full scope/limits.

```@docs
@assert_memsafe
memsafe_report
MemsafeReport
steady_state_report
SteadyStateReport
StrictMode.steady
StrictMode.inconclusive
gc_pause_report
GcPauseReport
latency_report
LatencyReport
allocated_bytes
AllocatedBytes
threaded_speedup_report
ThreadedSpeedupReport
StrictMode.speedup
StrictMode.efficiency
threadcount_invariant_report
ThreadcountInvariantReport
StrictMode.invariant
StrictMode.witnessed
```

## Trusted data

`Untrusted(x)` marks data that came from outside the program — a socket, a file, `ARGS`, a device.
Wrapping is free (same layout as `x`, nothing allocated) and it changes the *type*, so no method
written for the payload matches it: an accidental use raises a `MethodError` rather than quietly
succeeding, and it does so in a shipped build too, because the type is never checked away. The one
way to the value is [`unsafe_trust`](@ref), and [`@assert_trusted`](@ref) fails on every function
that reads a payload outside a validating boundary registered with [`trust_boundary!`](@ref).

This is the Linux kernel's `__user` pointer annotation, in Julia. There the type records that a
pointer came from userspace, `__force` is the one cast that crosses the line, and an external
checker reports where that cast appears — which helps only when somebody runs it. Here the type
does the same work, `unsafe_trust` is the cast, and the check rides the same registry sweep as
every other guarantee.

```@docs
Untrusted
unsafe_trust
trust_boundary!
@assert_noescape
register_scoped!
@assert_noalias
@assert_trusted
unsafe_report
```

## Dynamic dispatch

`dispatch_report` lists where a module dispatches at run time, and where a call sits at
`max_methods` matching methods — static today, dynamic as soon as one more method is defined
anywhere. A module or function that raises the limit with `Base.Experimental.@max_methods` is honored
per call site. The [dynamic dispatch](@ref dynamic-dispatch) page has the measured cost and the fixes
that work.

```@docs
dispatch_report
DispatchReport
dispatch_suggestions
```

## Concurrency safety

`@assert_concurrency_safe` checks that a function treats its plan/workspace argument as read-only
(no write of, or through, it) — the precondition for sharing one plan object safely across
concurrent tasks. `@assert_no_threadid_state` fails on mutable state indexed by
`Threads.threadid()` that is still in use after a point where the task can be suspended: only there
can the task move threads, or another run on its thread and reach the same state. `pool_balance_report` is the companion diagnostic for
thread-pool balance questions. `spin_wait_report` reads how the tasks a call spawns wait, and
reports a migratable one that spins without ever blocking. It enters a Base call handed a user
value, so a `show` that spins behind `repr` is read; an argument typed `Any` is counted as not
followed.

```@docs
@assert_concurrency_safe
@assert_no_threadid_state
pool_balance_report
spin_wait_report
SpinWaitReport
SpinWaitFinding
```

## Route parity

Two entry points to one operation — a native method and its C-ABI wrapper, a keyword method and
the positional one behind it — can each pass every per-call guarantee and still take different
routes, when one of them calls a shared core with its defaults. `reach_report` lists the functions
a call reaches after optimization, `@assert_reaches` checks one named target, and `route_parity`
compares two entries and names what only one of them reaches.

The walk does not enter Base. A Base call on concrete Base types stays in Base and costs nothing;
one with an argument typed abstractly (`Any`, `AbstractVector{Float64}`) may run a user type's
methods at run time, so it is counted in `dynamic` and the graph is not complete. Type parameters
count at every depth: a concrete container of abstract elements (`Vector{Any}`,
`Dict{Symbol, Any}`, `Vector{Vector{Any}}`) holds values of any type, so `sum` of one is counted
too. `fetch(t)` returns `Any`, so a route that fetches a task and computes with the result is
incomplete: there `@assert_reaches` warns about an absent target instead of throwing, and `route_parity` reports
`:incomplete` rather than `:agree`.

A Base method compiled for `Any` (`@nospecialize`) that is handed a value of a type defined outside
Base is read at the type it is handed. Base's default `show` of a struct is called this way,
through a compiler barrier, and the walk reads the barrier's operand, so the `show` of each field
is reached. When that type would select another method, as an explicit
`invoke(show, Tuple{IO, Any}, io, x)` does for a type with its own `show`, reading it at that type
would read the other method, so the call is counted in `dynamic` instead.

```@docs
@assert_reaches
reach_report
ReachReport
ReachedFunction
StrictMode.reaches
StrictMode.complete
route_parity
RouteParity
StrictMode.status
```

## Process history

A result can depend on what ran earlier in the same process: a workspace created on first use, a
tuning knob another call moved. `history_report` runs a call, then calls that move such state, then
the call again, and compares the results bit for bit. `state_branch_report` lists the methods of a
module with a branch whose condition reads mutable global state the package owns, which is where
such a dependence can start. The gating form of the first is
[`test_history_invariant`](@ref StrictModeTest.test_history_invariant).

```@docs
history_report
HistoryReport
state_branch_report
```

## Testing

Golden-file regression for numeric kernels: record exact or ULP-tolerant reference outputs and
assert on them in future runs. See the [SIMD kernel workflow](cookbook.md) in the cookbook.

```@docs
@golden
```

## Definition-level guarantees

Two macros answer "does this definition hold its contract?", and they differ in *when* the answer
is formed. [`@strict_function`](@ref) decides at the enclosing module's load, against the declared
argument types — so a non-concrete return type stops the module loading (an allocation verdict only
warns there). [`@strict_stable`](@ref) decides per
specialization, as each is compiled, which reaches instantiations a declaration cannot name at the
cost of failing later than load.

```@docs
@strict_function
@strict_stable
@strict_exempt
@strict_policy
```

## Automation

The function API, the mark-once registry, and the usage-driven sweep. See
[Automating checks](automating.md).

```@docs
findings
migration_report
register_strict!
registered_strict
watch
unwatch
```

## Agentic feedback

One-shot, structured reporting for AI agents and the dev loop. See
[Agentic feedback](agents.md).

```@docs
audit
inline_suggestions
static_ownership_suggestions
bang_report
specialization_report
throw_report
alias_guard_report
resource_leak_report
conversion_report
StrictFinding
StrictMode.Exemption
format_findings
nfailures
StrictMode.key
StrictMode.findings_diff
audit_changed
StrictMode.explain
StrictMode.codes
StrictMode.module_methods
StrictMode.module_policy
StrictMode.policy_sets
StrictMode.guarantee_names
StrictMode.clear_declarations!
StrictMode.declarations
StrictMode.method_declarations
StrictMode.exemptions
StrictMode._UnanalyzableSignature
```


## TypeContracts integration

```@docs
@strict_contract
@verify_strict
registered_strict_contracts
```

## Avoiding boxing

These make the fast path the easy one. `@unroll` fully unrolls a fixed-count loop and replaces
the loop variable with a literal on each pass, so a heterogeneous tuple gets indexed type-stably
without boxing. Unlike the asserts these are not gated — the unrolling always happens.

```@docs
@unroll
staticval
```

## Diagnostics

Where the assert macros report a verdict, `@explain` says why, without throwing. It gathers
`@code_warntype`, the inferred return type, and the typed-IR signals into a single `StrictReport`.

```@docs
@explain
StrictReport
```

## Failure type

```@docs
StrictViolation
```

## Configuration

Checks are gated behind a compile-time setting, on by default. Toggling it writes
`LocalPreferences.toml` and takes effect on the next Julia start. See
[Getting Started](getting_started.md) for the `Project.toml` pattern a shipped application wants.

`banner_enabled` reports the `banner` preference, which controls the tier banner printed at load.
Set `banner = false` to silence the banner. It silences nothing else: a preference key StrictMode
does not read is still reported at load.

The banner also only prints where StrictMode was chosen: `direct_dependency` asks whether an
environment this session loads from names StrictMode itself. A package that uses StrictMode inside
its own `src` is a dependency of projects that never named it, and loading such a package says
nothing about a tier its users can act on, so those sessions stay silent.

StrictMode reads two preference keys, `checks_enabled` and `banner`. Preferences.jl ignores any
other key without a word, so `check_enabled = false` leaves checks on. StrictMode names each such key
in a warning at load, with the file it is in, and `unknown_preferences` returns the same list. The
warning is given whatever `banner` is set to. A preference file that exists but cannot be read is
named in a warning of its own, once per session, rather than counted as setting nothing.

```@docs
enable_checks!
disable_checks!
checks_enabled
banner_enabled
StrictMode.direct_dependency
StrictMode.unknown_preferences
proofs_loaded
assert_enabled
mca_available
ignore_throw
set_ignore_throw!
```

### One-time-init allocation barriers

`Base.OncePerProcess`/`OncePerThread`-memoized lazy init allocates once, then reads a memoized
value forever after. The IR scan recognizes those two `Base` once-guard types automatically and
stops at them instead of counting the initializer, and `StrictModeTest` honors the same
recognition: on a call that reaches the barrier, `@test_noalloc` keeps AllocCheck's
all-paths proof and drops the allocation sites the barrier accounts for, rather than reporting the
initializer's one-time allocation as a violation. That exemption is logged once per session via
`@info`, never silently, and `StrictModeTest.set_ignore_barrier!(false)` turns it off.

`register_alloc_barrier!` extends the recognition to a hand-rolled memoization pattern that doesn't
use one of those two `Base` types (this includes `Base.OncePerTask`, which is **not**
auto-recognized — its implementation has no detectable non-inlined callee boundary; wrap it in your
own function and register that instead).

A callable object is registered as its type, `register_alloc_barrier!(Table)`, which covers a call
of every `Table`. One instance, `register_alloc_barrier!(Table(4))`, is refused: the scan reads the
type of the callee and cannot tell one instance from another.

```@docs
register_alloc_barrier!
```

### Incremental cache

```@docs
cache_stats
clear_cache!
```
