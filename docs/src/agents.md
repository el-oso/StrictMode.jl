# Agentic feedback

[`audit`](@ref) is StrictMode's one-shot, structured reporting path — the same checks as
everywhere else, returned as a `Vector{StrictFinding}`. It never throws on a violation and prints
nothing, so an agent or a CI script filters and renders what it needs.

## `audit`

```@example agents
using StrictMode
fs = audit(:registered)      # returns Vector{StrictFinding}, prints nothing
nfailures(fs)                # 0 = clean
```

`audit` never throws on a violation and never sets an exit status. It returns the findings, the
same `Vector{StrictFinding}` you get from [`findings`](@ref), and leaves rendering to
[`format_findings`](@ref):

```julia
print(format_findings(fs; format = :json))              # the whole list
print(format_findings(fs; format = :text, only_failures = true))
```

Why the two steps are separate: a module sweep can reach several hundred findings, whose `:json`
rendering runs past 100 kB. A session that formats on every call pushes that through a log or a
tool-result channel that then truncates it, and the useful work — `filter`, `nfailures`,
[`findings_diff`](@ref) — happens on the value either way.

For a loop, [`audit_changed`](@ref) reports what MOVED rather than everything that is wrong:
`audit_changed(MyPkg)` against the previous run in this session, or
`audit_changed(MyPkg; baseline = "strict.bin")` against a saved one another session can also read.

**It is a discovery tool, not a gate.** Its verdicts come from StrictMode's value-free engine,
whose allocation findings are structural guesses — a tool that reports is allowed to be wrong, a
tool that gates is not. To gate, add `StrictModeTest` to the test environment and call
`test_compiled(MyPkg)` / `test_registered()` / `test_signatures([...])`, which run AllocCheck, JET,
and TrimCheck and throw a `StrictViolation` collecting every failure.

```bash
# report — one run in a new process, for a script or a hook
julia --project -e 'using MyPkg, StrictMode; print(format_findings(audit(MyPkg); format = :json))'

# gate — for CI
julia --project=test -e 'using MyPkg, StrictMode, StrictModeTest; test_compiled(MyPkg)'
```

- `target` is `:registered` (the mark-once registry — "check what I promised") or a `Module` (the
  *declared* signatures whose method it wrote by default, a method it adds to `Base.getproperty`
  among them; add `sweep = true` to also sweep everything it compiled).
- A whole-module sweep can be noisy when hot and cold code mix — scope it with `only` / `exempt`
  (functions or name `Symbol`s), e.g. `audit(MyPkg; sweep = true, exempt = [:_plan_helper])`.
- `format_findings(fs; format)` renders `:json`, `:jsonlines`, `:github`, or `:text`.
- [`nfailures`](@ref)`(fs)` gives the count programmatically.

## In a session that stays open

Run `audit` in a Julia process that stays open between edits, not in a new `julia -e` for each check:
a new process loads the package and compiles the analysis again every time. An agent gets such a
session from an MCP server that evaluates Julia code, for example
[JuliaMCP](https://github.com/julia-vscode/JuliaMCP.jl) (`julia_create_session`, then
`julia_eval_code`). StrictMode needs no server of its own, because `audit` has to run where the
package is already loaded. A REPL with Revise works the same way.

```julia
# once per session
using MyPkg, StrictMode
assert_enabled()                              # with checks off, an audit checks nothing
workload() = MyPkg.kernel!(zeros(8), 2.0)     # calls the code to check, with concrete arguments
workload()
audit_changed(MyPkg; sweep = true)            # the starting point

# after each edit
workload()
d = audit_changed(MyPkg; sweep = true)
print(format_findings(d.introduced; only_failures = true))
```

**Run the workload again after every edit.** A sweep checks compiled specializations, and an edited
method has none until it is called. Without the call, the sweep leaves the edited method out, and
`audit_changed` lists its earlier findings as `fixed`. When nothing at all is compiled, `audit` warns
`no compiled method specializations matched`; read that warning as "not checked", never as clean.

A new process is still the right choice for CI, for a hook, and after changing `checks_enabled`,
which is fixed when the package precompiles.

## A baseline of accepted findings

A package that adopts StrictMode partway through its life usually starts with findings it is not
going to fix today. Reporting all of them on every run is unreadable, and the thing you actually
want to know is whether *this* edit made anything worse. Record the accepted set once, then compare
against it:

```julia
using MyPkg, StrictMode

# once: everything currently reported becomes the accepted baseline
audit_changed(MyPkg; baseline = "test/strict_baseline.bin", update = true, sweep = true)
```

```julia
# thereafter, in the suite: anything NEW fails, the accepted set does not
d = audit_changed(MyPkg; baseline = "test/strict_baseline.bin", sweep = true)
isempty(d.introduced) || error(
    sprint(io -> format_findings(io, d.introduced; format = :text))
)
```

Pass the same selection on every run — `sweep = true` here, which checks the concrete signatures the
package actually compiled. `audit_changed` forwards its keywords to [`audit`](@ref), and `audit`
with no selection reports on the declaration registry alone: for a package with no declarations yet
that is zero findings, so a baseline built without `sweep` records nothing and the gate never fires.

`audit_changed` returns `(; fixed, introduced, changed, unchanged)`, keyed per
`(module, function, signature, guarantee)`, so a finding keeps its identity across runs even as its
text changes. `introduced` is the gate; `fixed` is what to delete from the baseline once you are
sure, by re-running with `update = true`.

Without `baseline` it compares against the previous run **in this session**, which is the form for a
Revise loop: edit, re-run, see what your edit moved rather than the whole report.

This is the same shape as a hand-maintained baseline file — a text list of accepted violations that
a lint fails against when a new one appears — with the library's own findings in place of the text,
and identity that survives a reworded message.

!!! note
    `audit_changed` reads StrictMode's own engine, whose allocation verdicts are structural
    guesses, so a baseline built from it records *reports* rather than proofs. Gate the properties
    you care about with `StrictModeTest`, and use the baseline to stop the report drifting upward.

## The JSON schema

Each finding is one object (here pretty-printed):

```json
{
  "module": "Kernels",
  "function": "dot3",
  "signature": "(Tuple{Int64, Float64, Float32})",
  "guarantee": "noboxing",
  "status": "fail",
  "tier": "report",
  "code": "SM0003",
  "policy": "@strict_policy at src/Kernels.jl:14",
  "file": "kernels.jl",
  "line": 42,
  "reason": "boxing / dynamic dispatch",
  "suggestion": "boxing / runtime tuple index: use @unroll for fixed-size loops, or dispatch the size into a Val{N} type parameter.",
  "exempt_by": []
}
```

`exempt_by` is empty except on the allocation proof's SM0018 result, where it lists the functions
exempt from `:noalloc` by a declaration in their own module that account for every allocation,
as `{"function": …, "reason": …}`.

`guarantee` is one of `typestable | noalloc | noboxing | owned | inlined | vectorized |
no_scalar_loops | no_spill | trim_compatible | trusted | noescape | no_threadid_state |
concurrency_safe` (the members of `StrictMode._GUARANTEES`); the advisory passes also emit
`dispatch` (on by default), `coverage`, `inline_suggestion` and `static_ownership`, and an
advisory pass that errored on a signature emits `advisory` with status `info`. `status` is one of
`fail | pass | info`:

| status | meaning | counts as a failure? |
|---|---|---|
| `pass` / `fail` | a verdict to act on | `fail` does |
| `info` | advisory ([`inline_suggestions`](@ref)/[`static_ownership_suggestions`](@ref)) | no |

A guarantee the analysis could not evaluate is `fail`, carrying the error text in `reason` — "could
not check" and "is fine" must not render the same.

**`tier` says what a `fail` is worth.** `report` is `audit`'s value-free scan; `proof` is
`StrictModeTest`'s AllocCheck/JET/TrimCheck, through `proof_audit` or a `test_*` driver. The two
build the same record, so a saved `:jsonlines` file read by another process — or another session —
has no other way to tell a guess from a proof.

A `report`-tier `noalloc` or `noboxing` verdict comes from the scan, which reads typed IR and still
sees allocations LLVM later deletes.

Both directions have been measured over 120 compiled specializations from two real packages, with
AllocCheck as the oracle. On that corpus the scan currently agrees on all 120. Earlier releases did
not: **8.1%** of findings were false, every one measuring 0 bytes, and in the other direction the scan
missed **23 of the 91** signatures AllocCheck flags, a recall of 75%. The gap is structural, so it can
return on code the corpus does not cover.

So treat them as "investigate". Re-run the same signatures through `StrictModeTest`'s `test_*`
drivers before acting as though a finding were proved. It is the same reason
[`@strict_function`](@ref) warns: it runs during your package's own precompile, where the proof
cannot be loaded, and a guess must not decide a build.

The `suggestion` field is
the structured version of what [`@explain`](@ref) would tell a person, so an agent can act on it
as-is. All of it comes from the [`StrictFinding`](@ref) record, which you can also gather
directly with [`findings`](@ref).

**Not in this list**: [`@assert_memsafe`](@ref)/`memsafe_report` and [`@assert_mca`](@ref)/
`mca_report` are deliberately outside the `findings`/`audit` pipeline — they need real
argument *values* (guard-page buffers, actual assembly) to run, and that pipeline is explicitly
value-free by design (it works from compiled *types*, so it can sweep an entire module without
calling anything). An agent that wants those checks calls them directly and reads the returned
[`MemsafeReport`](@ref)/[`McaReport`](@ref) struct's fields — there is no JSON formatter for them,
but every field is public and named, so `getproperty`/`propertynames` is enough for a script to
consume programmatically.

## Findings as a table

A findings vector is already a table, with no dependency and nothing to enable. `StrictFinding` is
flat — only `String`, `Symbol` and `Int` fields — which is the shape Tables.jl consumes through its
iterable-of-rows fallback, so the columns are the field names:

```julia
using DataFrames
df = DataFrame(audit(MyPkg; sweep = true))          # 12 columns, one row per finding
sort!(df, :guarantee)

using CSV
CSV.write("findings.csv", filter(f -> f.status === :fail, audit(MyPkg)))
```

`Tables.rowtable` and `Tables.columntable` work the same way. What is *not* declared is
`Tables.istable`, which is `false`, and `Tables.schema`, which is `nothing` — so a consumer that
checks `istable` before converting, or wants a typed schema to preallocate columns, is not served.
Neither DataFrames nor CSV does either of those, which is why this needs no extension.

## `:github` format for CI

```julia
print(format_findings(audit(MyPkg); format = :github))
# ::error file=kernels.jl,line=42::StrictMode @noboxing dot3(…) — boxing / dynamic dispatch
```

GitHub Actions renders these as inline annotations on the offending lines.

## Wiring it into a CI or agent loop

StrictMode provides the command; your harness decides when to run it. The gate belongs in the test
environment, where the proofs live:

```bash
julia --project=test -e 'using MyPkg, StrictMode, StrictModeTest; test_compiled(MyPkg)'
```

A thrown `StrictViolation` fails the run and names every failing signature at once. For GitHub
Actions annotations on a *reporting* pass, `format_findings(audit(MyPkg); format = :github)` emits them inline.

Guard the whole thing with [`assert_enabled`](@ref) as the first line of your strictmode test
or audit script. With checks disabled every `@assert_*` expands to the bare call and the run
passes **vacuously** — `assert_enabled()` turns that into a hard error under CI (any non-empty
`ENV["CI"]`) while still letting a local session skip. `test_registered()` calls it for you, and
`StrictModeTest` refuses to load at all when checks are off.

Pair it with the coverage gate — `audit(MyPkg; require = :public)` — so an agent adding a new
public function gets a failing `:coverage` finding (with the `register_strict!` snippet to
paste) until the function either declares its guarantees or is exempted visibly. See
[Automating checks](automating.md).

**Example: Claude Code Stop hook** — audits at the end of every agent turn that touched `src/`,
and blocks the stop until the findings are fixed. Naively re-running `julia -e 'audit(...)'` on
every stop costs a cold start each time; the template below skips unchanged source via a content
hash and only pays the audit when an edit actually happened.

`.claude/settings.json` (committed, so every agent session gets it):

```json
{
  "hooks": {
    "Stop": [
      { "hooks": [{ "type": "command", "command": "bash .claude/hooks/strictmode-stop.sh" }] }
    ]
  }
}
```

`.claude/hooks/strictmode-stop.sh` — point the `julia` line at your audit script (a file that
warms your kernels, runs `audit(MyPkg; ...)`, and errors on `nfailures > 0`):

```bash
#!/usr/bin/env bash
# StrictMode Stop hook: audit only when src/ changed this turn; block the stop on failures.
input=$(cat)
grep -q '"stop_hook_active":true' <<<"$input" && exit 0   # loop guard: don't re-block our own stop

cd "$(dirname "$0")/../.." || exit 0
hash=$(find src -name '*.jl' | sort | xargs cat | md5sum | cut -d' ' -f1)
stamp=.claude/hooks/.src-hash                              # gitignore this stamp file
[[ -f $stamp && $(cat "$stamp") == "$hash" ]] && exit 0    # src untouched → free

if ! out=$(julia --project=bench bench/strictmode_audit.jl 2>&1); then
    echo "StrictMode audit failed — fix these findings before stopping:" >&2
    tail -40 <<<"$out" >&2
    exit 2                                                 # blocks the stop, stderr reaches the agent
fi
echo "$hash" > "$stamp"                                    # only stamp a clean audit
```

The findings appear in the agent's context on exit 2; the agent fixes the violation and stops
again. It's the agent's version of a developer watching Revise, at Stop-hook granularity — a
cold `julia` run costs ~30–60 s once per source-touching turn. Keep `StrictModeTest` out of the
audit environment (plain `StrictMode`, no AllocCheck/JET) so that run stays as cheap as possible.
