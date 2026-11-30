# tests/w3c-shacl — W3C SHACL conformance harness

LLD v0.5 §6 (shipped in
v0.5.0). The third correctness gate, alongside
[`tests/w3c-sparql/`](../w3c-sparql/) (W3C SPARQL-shape) and
`tests/regression/` (pg_regress). Wired into `ci.yml` on every PG
major and runnable locally via `just test-shacl-manifest`.

## Layout

    tests/w3c-shacl/
    ├── README.md                       (this file)
    ├── run.sh                          (the harness)
    └── fixtures/
        ├── NOTICE.md                   (source commit + W3C license notice)
        ├── core/                       (SHACL Core — the `native` gate)
        │   ├── <name>.w3c.ttl          (unmodified W3C test file)
        │   ├── <name>.ttl              (the same file without its manifest)
        │   ├── <name>.data.ttl         (two-file tests: the W3C data file)
        │   ├── <name>.shapes.ttl       (two-file tests: the W3C shapes file)
        │   └── <name>.expected.json    ({conforms}, from the W3C mf:result)
        ├── sparql/                     (SHACL-SPARQL, gated — same three files)
        └── sparql-pending/             (SHACL-SPARQL, measured, not gated)

The `.ttl` fixtures are a curated, **vendored** subset of the W3C
`data-shapes-test-suite` SHACL Core tests
(<https://github.com/w3c/data-shapes>, `gh-pages`). They are checked
into the repo — the harness never fetches at test time, so CI is
hermetic (same discipline as the w3c-sparql shape fixtures). The
pinned source commit and the W3C license notice are in
[`fixtures/NOTICE.md`](fixtures/NOTICE.md).

Each test ships as THREE files: `<name>.w3c.ttl` (the **unmodified**
W3C source, kept for provenance + to derive the expected from its
`mf:result`), `<name>.ttl` (the data + shapes split — the W3C suite
roots its `mf:Manifest` at the empty relative IRI `<>`, which oxttl
rejects without a base; the SHACL engine never needs the manifest
triples, so the harness loads the `<>`-free split) and
`<name>.expected.json`. The harness skips the `*.w3c.ttl` provenance
copies.

Eight W3C tests name separate files instead of `<>`
(`sht:dataGraph <x-data.ttl>`, `sht:shapesGraph <x-shapes.ttl>`). Seven
of them ship as the two-file form: the test file as `<name>.w3c.ttl`,
the data and shapes files unmodified as `<name>.data.ttl` and
`<name>.shapes.ttl`, and `<name>.expected.json`. The harness loads the
two files into two graphs and calls `pgrdf.validate(data, shapes)`.
The eighth, `complex/shacl-shacl`, names one file
(`shacl-shacl-data-shapes.ttl`) as both graphs, so that file is its
`<name>.ttl`, unmodified, and it runs in the one-graph form.

The split removes exactly two top-level statements — the `<>`
`mf:Manifest` statement and the `<test>` `sht:Validate` entry — and
keeps every other statement as it is, including a labelled
blank-node statement that follows the entry (in `node/datatype-001`
that statement is a focus node of the test). A fixture is named after
its W3C path: `node/and-001.ttl` → `node-and-001`,
`property/datatype-001.ttl` → `prop-datatype-001`,
`path/path-inverse-001.ttl` → `path-inverse-001`,
`targets/targetClass-001.ttl` → `target-targetClass-001`,
`misc/severity-001.ttl` → `misc-severity-001`,
`complex/personexample.ttl` → `complex-personexample`,
`validation-reports/shared.ttl` → `report-shared`.

**Status:** all **98** W3C SHACL **Core** tests are vendored in
`fixtures/core/` and gated in all three modes (`'native'`, `'pgrdf'`,
`'sparql'`), and all 98 pass in each.
A pass means pgRDF returns the same `sh:conforms` boolean as the
test's W3C `mf:result` — what the W3C suite calls *partial
compliance*. *Full compliance* (a validation report isomorphic to
the expected one) is not graded; see ERRATA E-013 for why `conforms`,
not violation count, is the gate. No fixture is excluded for
failing: `prop-nodeKind-001` is graded in `fixtures/core/` and passes
with the W3C-authoritative `conforms:false` result.

Each vendored W3C test is a self-contained `.ttl`: data triples +
`sh:` shapes + an `mf:Manifest` whose `mf:result` carries the spec-authoritative
`sh:ValidationReport`. Per the W3C suite convention
`sht:dataGraph <>` and `sht:shapesGraph <>` both point at the file
itself, so the harness loads the split into ONE pgRDF graph and
validates it against itself (`pgrdf.validate(g, g)`). pgRDF raises a
`WARNING` on every such call (data and shapes are the same graph);
that is expected here. The two-file form uses two graphs and raises
no such warning.

## Coverage

Vendored fixtures per W3C directory, of the 98 `sht:Validate` tests
under `data-shapes-test-suite/tests/core/` at the pinned commit:

| Area | W3C tests | Vendored |
|---|---|---|
| `node/` | 32 | 32 |
| `property/` | 38 | 38 |
| `path/` | 13 | 13 |
| `targets/` | 7 | 7 |
| `misc/` | 5 | 5 |
| `complex/` | 2 | 2 |
| `validation-reports/` | 1 | 1 |
| **total** | **98** | **98** |

The suite was vendored in three steps. The first 25 fixtures cover
value-type, range, string, cardinality and logical constraints and
the `sh:targetClass` / `sh:targetNode` targets. The 31 added in
0.6.41 take one test for each constraint component, path form and
target form those 25 did not reach, plus `sh:deactivated`,
`sh:severity` and the W3C person example. The remaining 42 (#187)
are further tests of components already covered, `sh:message`,
and the eight tests whose data and shapes are separate files, which
needed the two-file form. Before they were vendored, those 42 were
graded once by hand against 0.6.40, and none differed from the W3C
verdict.

## Comparison invariant — `{conforms}` (ERRATA.v0.5 E-013)

`run.sh` compares the validator's **`sh:conforms` boolean** against the
committed `expected.json` (`{"conforms":true|false}`), read from each
fixture's W3C `mf:result` `sh:conforms` (the spec-authoritative
answer) — never from pgRDF's output. Never auto-blessed — `ACCEPT=1`
refuses to overwrite an existing `expected.json`.

`conforms` is the W3C suite's *partial compliance* criterion: the
implementation "produces the same boolean value for `sh:conforms` as
required by the expected report". The suite's *full compliance*
criterion — a report isomorphic to the expected one — is not checked
here. 94 of the 98 tests expect `false`, so for those the verdict
alone does not show that the *right* results were reported. The violation **count** is printed for diagnostics but
is **not** a gate criterion: the W3C fixtures use blank-node focus
nodes whose identity does not survive pgRDF's dictionary-encoded
N-Triples rehydrate byte-stable, so a blank-node-focus violation can
be relabelled/coalesced and the count drift by ±1 *without* a
conformance error (the same blank-node-relabel reason focus-node
IRIs are excluded). A genuinely missed or spurious constraint flips
`conforms` (caught); a serialization artifact does not (tolerated).
Full rationale: `specs/ERRATA.v0.5.md` **E-013**.

Measured on pgRDF 0.6.40, for information only: for the 56 fixtures
vendored then, the printed count equals the number of `sh:result` entries in
the W3C expected report. Five node fixtures (`node-datatype-001`,
`node-maxInclusive-001`, `node-maxLength-001`, `node-minLength-001`,
`node-pattern-001`) used to print one fewer: their split had dropped
the blank-node focus statement that follows the manifest entry. It is
restored; the verdicts did not change.

## Modes

| Invocation | Mode | Fixtures | Gate |
|---|---|---|---|
| `just test-shacl-manifest` | `pgrdf.validate(g,g)` — `'native'` | `fixtures/core/` | **hard gate** — every vendored Core fixture matches its W3C `sh:conforms` |
| `just test-shacl-manifest --pgrdf` | `pgrdf.validate(g,g,'pgrdf')` | `fixtures/sparql/` | **hard gate** — SHACL-SPARQL through the pgRDF-native handler, matched against `expected.json` |
| `just test-shacl-manifest --sparql` | `pgrdf.validate(g,g,'sparql',false)` | `fixtures/sparql/` | contract only — `conforms` is a real Boolean |
| `just test-shacl-manifest --pgrdf --core` | `pgrdf.validate(g,g,'pgrdf')` | `fixtures/core/` | **hard gate**: the Core suite in `'pgrdf'` mode, graded on `sh:conforms` |
| `just test-shacl-manifest --sparql --core` | `pgrdf.validate(g,g,'sparql')` | `fixtures/core/` | **hard gate**: the same in `'sparql'` mode (strict default) |

`--measure` added to any of these prints every result, exits 0 and
names the failing fixtures: a measurement before a gate.
| `just test-shacl-manifest --pgrdf --pending` | `pgrdf.validate(g,g,'pgrdf')` | `fixtures/sparql-pending/` | **none** — every result is printed, the run exits 0, and a pending test that passes is named |

`--pgrdf` is the SHACL-SPARQL conformance gate: the fixtures under
`fixtures/sparql/` run through pgRDF's own `sh:sparql` handler and the
`sh:conforms` verdict is compared with the W3C one, exactly as in the
default mode.

`--sparql` runs the same SHACL-SPARQL fixtures through the upstream
(rudof) `SparqlEngine`. ERRATA.v0.5 **E-012** (the engine was an
upstream stub, so `'sparql'` returned `conforms:null`) was resolved by
`shacl 0.3.2`: the mode now dispatches into the engine. Its
`sh:sparql` evaluation is upstream-incomplete (ERRATA.v0.6 **E-014**),
so this sub-run does **not** compare against the W3C verdict. It
asserts only the pgRDF-side contract: the call completes and
`conforms` is `true` or `false`, not JSON `null`. It passes
`strict => false`. That was needed while the fail-closed guard
refused `sh:sparql` under `'sparql'`. Since 0.6.35 the guard has
nothing to refuse there, and `strict => false` only selects the
in-band report form for an engine failure (`conforms: null` plus
`error`, #103).

Vendoring under `fixtures/sparql/` is incremental; each sub-run gates
only on the fixtures present in the directory.

### SHACL-SPARQL: gated and pending

The W3C suite has 23 SHACL-SPARQL tests, all vendored (#189), in the
same three-file layout. **10 are gated** in `fixtures/sparql/`. The
other **13 are pending** in `fixtures/sparql-pending/`: CI measures them
on every run with `--pgrdf --pending` but does not gate on them. When
a pending test passes, it moves to `fixtures/sparql/` and is gated from
then on. Every pending test fails on an engine gap tracked in its own
issue.

Measured in `'pgrdf'` mode on CI runs 46372076410 and 46376673373, after
`sh:prefixes` (#190), `langMatches` (#194) and `$PATH` (#193):

| W3C test | W3C expects | pgRDF | Set | Gap |
|---|---|---|---|---|
| `node/prefixes-001`, `pre-binding/pre-binding-005` | `conforms false` | `conforms false`, same result count as W3C | gated | |
| `node/sparql-001`, `-002`, `-003`, `property/sparql-001` | `conforms false` | `conforms false`, each result reported twice | gated | #168 |
| `pre-binding/unsupported-sparql-003` | `sht:Failure` | refused: `SERVICE` is unsupported | gated | |
| `pre-binding/unsupported-sparql-002` | `sht:Failure` | refused, incidentally: `empty BGP` | gated | #192, #195 |
| `pre-binding/unsupported-sparql-005` | `sht:Failure` | refused, incidentally: parse error after `$this` is substituted | gated | #192 |
| `pre-binding/pre-binding-006` | `sht:Failure` | refused, incidentally: `empty BGP` | gated | #192, #195 |
| `component/` (4 tests) | `conforms false` | `conforms true`, no results | pending | #191 |
| `pre-binding/unsupported-sparql-006` | `sht:Failure` | `conforms true` | pending | #191 |
| `pre-binding/unsupported-sparql-001`, `-004` | `sht:Failure` | evaluated (`MINUS`, nested `SELECT`), `conforms true` | pending | #192 |
| `pre-binding/pre-binding-001`, `-003`, `-004`, `-007` | `conforms false` | error: `empty BGP` | pending | #195 (`-007` then #196) |
| `pre-binding/pre-binding-002` | `conforms false` | error: the `$this` pre-binding next to a `UNION` is refused (#114) | pending | #196 |
| `pre-binding/shapesGraph-001` | `conforms false` | `conforms true`: `$shapesGraph` is unbound | pending | #193 |

A refusal marked *incidentally* passes on the W3C criterion: the
validator does report a failure, but the error it gives is not the
rule the test is about. These tests stay gated on purpose: a change
that removes the incidental cause turns them red, unless the real fix
(#192) is in by then.

Seven of the 23 expect `mf:result sht:Failure`: the validator must
refuse the shapes graph, for example a `sh:select` that uses `MINUS`
or pre-binds `$this` inside a nested `SELECT`. Their expected file is
`{"failure":true}`. Such a test passes only when `validate` refuses
after the loads succeeded. With the strict default, that means raising
an error. With `strict => false`, which `--sparql` uses, it means the
in-band form: `conforms: null` plus an `error` field. Under `--sparql`,
whose contract is only that `conforms` is never a bare null, a Boolean
verdict passes too.

## Runner

```bash
bash tests/w3c-shacl/run.sh                   # Core, native (the gate)
bash tests/w3c-shacl/run.sh --pgrdf           # SHACL-SPARQL, pgRDF-native (gate)
bash tests/w3c-shacl/run.sh --sparql          # SHACL-SPARQL, upstream engine (contract)
bash tests/w3c-shacl/run.sh --pgrdf --pending # SHACL-SPARQL not yet gated (measured, exits 0)
bash tests/w3c-shacl/run.sh node-datatype-001 # one fixture
```

Exit 0 iff every selected fixture matches its expected.
