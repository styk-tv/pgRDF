# tests/w3c-sparql

Hand-authored W3C-shape SPARQL conformance tests. Each subdirectory
is one test:

```
01-basic-bgp/
  data.ttl       — Turtle input loaded into a fresh graph
  query.rq       — SPARQL query executed via pgrdf.sparql
  expected.jsonl — one JSONB result row per line, lexicographically sorted
  description.md — optional prose explaining the W3C spec section exercised
  setup.sql      — optional per-test SQL run BEFORE data.ttl (slice 111+);
                   used by §13.3 GRAPH fixtures that need MULTIPLE named
                   graphs. When present, data.ttl MAY be empty.
  kind           — optional one-word entry-point selector (slice 51+).
                   Absent (default) → query.rq runs through pgrdf.sparql
                   (SELECT / ASK / UPDATE solution-row shape).
                   `construct` → query.rq runs through pgrdf.construct
                   (CONSTRUCT triple-row shape `{subject,predicate,
                   object}`; pgrdf.sparql only translates SELECT / ASK).
```

Phase 6 step 2 (v0.3) shipped the runner + 5 starter tests; the
suite has since grown to **55 hand-authored fixtures**: SELECT / ASK
(01-23), GRAPH (24-26), UPDATE (27-29), CONSTRUCT (30-35), property
paths (36-41), OPTIONAL / VALUES / BIND / aggregates (42-45), DESCRIBE
(46), type-aware ORDER BY (47), RDFS and OWL 2 RL reasoning profiles
(48-49), TriG and N-Quads loads queried by GRAPH (50-51), and
expression functions and aggregates over expressions (52-53), and
`langMatches` with a range and with `"*"` (54-55). They are
written by hand in the W3C test layout; none is copied from the W3C
suite. The **actual W3C SPARQL 1.1 manifest
runner** — reading
`https://w3c.github.io/rdf-tests/sparql/sparql11/manifest.ttl`,
materialising each test from `mf:QueryEvaluationTest`, comparing
SRX / SRJ result graphs — is later v0.4 work; we don't yet parse
SRX/SRJ.

## Runner

```bash
bash tests/w3c-sparql/run.sh                  # all tests
bash tests/w3c-sparql/run.sh 01-basic-bgp     # one test
ACCEPT=1 bash tests/w3c-sparql/run.sh         # regenerate expected.jsonl
```

The runner:
1. `DROP EXTENSION IF EXISTS pgrdf CASCADE; CREATE EXTENSION pgrdf;`
   (fresh dictionary each test — no cross-test pollution).
2. Picks a graph id from the test name so tests stay isolated.
3. Loads `data.ttl` via `pgrdf.parse_turtle`.
4. Runs `query.rq` via `pgrdf.sparql`.
5. Sorts both expected and actual JSONL lexicographically (so the
   comparison is bag-equivalent — SPARQL solution sequences are
   un-ordered unless ORDER BY is present).
6. `diff -u` reports any mismatch.

## Adding a new test

```bash
mkdir tests/w3c-sparql/06-new-name
$EDITOR tests/w3c-sparql/06-new-name/data.ttl
$EDITOR tests/w3c-sparql/06-new-name/query.rq
ACCEPT=1 bash tests/w3c-sparql/run.sh 06-new-name   # write expected.jsonl
# Hand-verify the output against the W3C spec — never trust
# ACCEPT=1 blind.
git add tests/w3c-sparql/06-new-name
```

`ACCEPT=1` captures what the engine emits today; verifying it
against the W3C spec is the load-bearing part.

## Scope

| Pattern | W3C §       | Covered? |
|---|---|---|
| Basic BGP | §5 | ✅ 01 |
| DISTINCT semantics | §15.4 | ✅ 02 |
| UNION with disjoint variables (unbound → NULL) | §18.2.4 | ✅ 03 |
| Chained OPTIONAL with FILTER | §6 | ✅ 04 |
| MINUS no-shared-vars elision | §8.3.2 | ✅ 05 |
| `isIRI` term-type FILTER | §17.4.2.1 | ✅ 06 |
| `COUNT(?v)` + `GROUP BY` | §11 | ✅ 07 |
| `HAVING(?alias > c)` after SUM | §11.5 | ✅ 08 |
| `ORDER BY DESC(?v)` | §15.1 | ✅ 09 |
| `LIMIT` / `OFFSET` | §15.2 / §15.3 | ✅ 10 |
| `BIND(CONCAT(...) AS ?v)` | §10.1 + §17.4.3.2 | ✅ 11 |
| `ASK` → true | §16.2 | ✅ 12 |
| `ASK` → false | §16.2 | ✅ 13 |
| `REGEX(?v, "pat")` | §17.4.3.14 | ✅ 14 |
| `FILTER(?v IN (a, b, c))` | §17.4.1.9 | ✅ 15 |
| `STRLEN(?v)` | §17.4.3.3 | ✅ 16 |
| `LANG(?v)` | §17.4.2.4 | ✅ 17 |
| `UCASE(?v)` | §17.4.3.8 | ✅ 18 |
| `!BOUND(?v)` over OPTIONAL | §17.4.1.7 | ✅ 19 |
| `STR(?iri)` then string equality | §17.4.2.5 | ✅ 20 |
| Numeric FILTER on `xsd:integer` | §17.3 | ✅ 21 |
| Inline `HAVING(SUM(?v) > c)` | §11.5 | ✅ 22 |
| Type-aware `MIN`/`MAX` over `xsd:numeric` | §17.4 | ✅ 23 |
| `GRAPH <iri> { … }` literal-IRI form | §13.3 | ✅ 24 (lands with slice 114) |
| `GRAPH ?g { … }` variable form — projection | §13.3 | ✅ 25 (lands with slices 111 + 113) |
| `GRAPH ?g { … }` + `COUNT(*)` + `GROUP BY ?g` + `ORDER BY ?g` | §13.3 + §11 + §15.1 | ✅ 26 (lands with slices 111 + 113) |
| `INSERT DATA` (default + named graph) | §3.1.1 | ✅ 27 (Phase C) |
| `DELETE … WHERE { … }` | §3.1.3 | ✅ 28 (Phase C) |
| `WITH <iri> INSERT … WHERE …` graph-scoped UPDATE | §3.1.3 | ✅ 29 (Phase C) |
| `CONSTRUCT { ?s vcard:N _:v . _:v … }` (bnode + var + multi-triple) | §16.2.1 | ✅ 30 (Phase D 59 → 52) |
| `CONSTRUCT WHERE { ?s ?p ?o }` shorthand | §16.2.4 | ✅ 31 (Phase D slice 54) |
| `CONSTRUCT { const-template } WHERE { … }` — N-solution multiplicity | §16.2 | ✅ 32 (Phase D slice 59) |
| `CONSTRUCT { ?s ex:from ?g } WHERE { GRAPH ?g { … } }` — named-graph-only | §13.3 + §16.2 | ✅ 33 (Phase D slice 55) |
| CONSTRUCT typed (`xsd:integer`) + lang-tagged literal term shaping | §16.2 + RDF 1.1 §3.3 | ✅ 34 (Phase D slice 58) |
| CONSTRUCT round-trip via `pgrdf.put_construct_rows` | §16.2 + LLD v0.4 §6.3 | ✅ 35 (Phase D slice 53) |
| Property paths beyond `:a/:b` sequence | §9 | ❌ deferred — see v0.4 |
| VALUES / FROM NAMED / DESCRIBE | §10.2 / §13 / §16 | ❌ deferred — see v0.3 LLD §3 |

## See also

- v0.3 LLD `§5.4` Phase 6 (step 2) — `specs/SPEC.pgRDF.LLD.v0.3.md`
- v0.3 LLD coverage targets — `≥ 30 % → ≥ 70 % → ≥ 95 %`
- Roadmap — `docs/10-roadmap.md` Phase 6
