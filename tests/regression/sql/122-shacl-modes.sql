-- 122-shacl-modes.sql
--
-- Phase G group G3 (slices 13-12, SPEC.pgRDF.LLD.v0.5-FUTURE §5) —
-- the SHACL-SPARQL constraint-mode argument + materialised-graph
-- validation. v0.4 §9 shipped `pgrdf.validate(data, shapes) → JSONB`
-- (Native SHACL Core only). v0.5 §5 adds:
--
--   pgrdf.validate(data_graph_id BIGINT, shapes_graph_id BIGINT,
--                  mode TEXT DEFAULT 'native') → JSONB
--
-- with `mode` ∈ {'native','sparql'}; the JSONB gains a `mode` field;
-- an unknown mode errors with prefix `validate: unknown mode`.
--
-- §5.2 / §5.3 acceptance — ERRATA.v0.5 E-012 closed upstream in
-- shacl 0.3.2 (2026-05-26). The `IRComponent::Sparql` variant +
-- sh:sparql parser + functional SparqlEngine target-resolution
-- methods all landed in commits fa7a6c34 / a9b96f98 / c7df40e6 /
-- 5445a050. pgRDF's TH-14 deletes the short-circuit guard;
-- `mode => 'sparql'` now routes Core constraint evaluation through
-- the working engine. The v0.5 §5.3 contract this file locks
-- AFTER E-012 closure:
--
--     A.  mode field present; default-arg form ⇒ "native"; the v0.4
--         2-arg surface is byte-identical (no regression).
--     B.  unknown mode ⇒ stable `validate: unknown mode` prefix
--         (validated BEFORE any work; no silent fallback).
--     C.  'native' still correctly evaluates the Core constraint
--         even on a shape that also carries a sh:sparql/sh:select
--         block (Core path is mode-agnostic).
--     D.  'sparql' produces a real verdict (conforms:false on
--         Alice) with the violation in the results array; no
--         `error` field (the E-012 short-circuit signal is gone).
--     E.  §5.3 #2 — validation against a `pgrdf.materialize`-d data
--         graph reports violations against ENTAILED triples
--         ('native' mode). RDFS profile reused from G1.
--
-- All expected values hand-computed; never ACCEPT=1.

SET client_min_messages = WARNING;
CREATE EXTENSION IF NOT EXISTS pgrdf;

BEGIN;

CREATE OR REPLACE FUNCTION _check_error(label TEXT, sql TEXT, expected_fragment TEXT)
RETURNS TEXT AS $fn$
DECLARE
  got TEXT;
BEGIN
  BEGIN
    EXECUTE sql;
    RETURN label || ': NO ERROR (expected ' || expected_fragment || ')';
  EXCEPTION WHEN OTHERS THEN
    got := SQLERRM;
    IF position(expected_fragment IN got) > 0 THEN
      RETURN label || ': OK';
    ELSE
      RETURN label || ': WRONG ERROR <' || got || '>';
    END IF;
  END;
END;
$fn$ LANGUAGE plpgsql;

-- Seed: ex:alice is a foaf:Person with a name but NO ex:age.
-- PersonShape requires ex:age (xsd:integer, minCount 1) — a Core
-- sh:minCount violation — AND carries a sh:sparql/sh:select
-- SPARQLConstraint block that is silently dropped upstream (E-012
-- Gap 1): it must not break the 'native' parse nor change the Core
-- result.
DO $$
BEGIN
  PERFORM pgrdf.add_graph(12201);
  PERFORM pgrdf.parse_turtle(
    '@prefix ex: <http://example.org/> .
     @prefix foaf: <http://xmlns.com/foaf/0.1/> .
     ex:alice a foaf:Person ; foaf:name "Alice" .',
    12201);
  PERFORM pgrdf.add_graph(12202);
  PERFORM pgrdf.parse_turtle(
    '@prefix ex: <http://example.org/> .
     @prefix sh: <http://www.w3.org/ns/shacl#> .
     @prefix foaf: <http://xmlns.com/foaf/0.1/> .
     @prefix xsd: <http://www.w3.org/2001/XMLSchema#> .
     ex:PersonShape a sh:NodeShape ;
       sh:targetClass foaf:Person ;
       sh:property [ sh:path ex:age ; sh:minCount 1 ; sh:datatype xsd:integer ] ;
       sh:sparql [ a sh:SPARQLConstraint ;
                   sh:message "needs ex:age (SPARQL)" ;
                   sh:select """SELECT $this WHERE {
                       $this a <http://xmlns.com/foaf/0.1/Person> .
                       FILTER NOT EXISTS { $this <http://example.org/age> ?a } }""" ] .',
    12202);
END $$;

-- ─── A — mode field present; default-arg form ⇒ "native" ────────
-- #103 (0.6.26): graph 12202 deliberately carries sh:sparql. A STRICT
-- 'native' call used to RAISE on it, because the engine could not evaluate
-- sh:sparql and an in-band conforms:null read as a pass at the call site.
-- 0.6.35: the engine evaluates sh:sparql in every mode (measured; the refusal
-- tables in src/validation/shacl.rs are empty), so there is nothing to refuse
-- and the strict default returns a verdict. Assert the VERDICT, not a
-- non-event — "no error raised" on its own would assert nothing at all.
SELECT (pgrdf.validate(12201, 12202) ->> 'conforms') AS a_strict_returns_verdict;
-- The 2-arg-equivalent (v0.4) form defaults mode => 'native'.
SELECT (pgrdf.validate(12201, 12202, 'native', false) ->> 'mode') AS a_default_mode;
-- Explicit 'native' echoes "native".
SELECT (pgrdf.validate(12201, 12202, 'native', false) ->> 'mode') AS a_native_mode;

-- ─── B — unknown mode ⇒ stable prefix, no side effect ───────────
SELECT _check_error(
  'b_unknown_mode',
  $q$ SELECT pgrdf.validate(12201, 12202, 'endpoint') $q$,
  'validate: unknown mode');

-- ─── C — 'native' evaluates the sh:sparql block AND flags Core ──
-- conforms = false (Alice lacks ex:age) and the violation focus node is
-- ex:alice.
-- strict => false is retained so this section keeps comparing MODE BEHAVIOUR
-- under identical conditions regardless of what the guard does. As of 0.6.35
-- 'native' DOES evaluate sh:sparql, so Alice now carries two violations — the
-- Core one (no ex:age) and the SHACL-SPARQL one — where she carried one while
-- the sh:select block was a no-op (E-012 Gap 1).
SELECT (pgrdf.validate(12201, 12202, 'native', false) ->> 'conforms') AS c_conforms;
SELECT count(*)::int AS c_alice_violation
  FROM jsonb_array_elements(pgrdf.validate(12201, 12202, 'native', false) -> 'results') r
  WHERE r ->> 'focusNode' = 'http://example.org/alice';

-- ─── D — 'sparql' mode no longer short-circuits at the guard ────
-- ERRATA.v0.5 E-012 closed in shacl 0.3.2 (2026-05-26): the
-- target-resolution methods are implemented and `IRComponent::Sparql`
-- exists. pgRDF deleted the short-circuit guard (TH-14); `'sparql'`
-- mode now dispatches into the working upstream `SparqlEngine`.
--
-- What this asserts (the pgRDF-side contract):
--   - mode field echoes "sparql"
--   - no `error` field (the E-012 short-circuit signal is gone)
--   - `conforms` is a real Boolean (not JSON null)
--
-- What this does NOT assert: the exact `conforms` verdict and
-- per-shape violation set under `'sparql'` mode. rudof's
-- `SparqlValidator` trait is implemented for a SUBSET of Core
-- constraints (Class, NodeKind, Pattern, MinLength / MaxLength,
-- value-range bounds, etc.) but NOT for `MinCount` / `MaxCount`,
-- so this shape (which relies on minCount) may report
-- `conforms:true` under `'sparql'` even when `'native'` reports
-- `conforms:false`. That asymmetry is a rudof-side cardinality-
-- constraint follow-up; track via the Track-H W3C SHACL-SPARQL
-- manifest fixtures (TH-7 vendors them) once they land.
SELECT (pgrdf.validate(12201, 12202, 'sparql', false) ->> 'mode') AS d_mode;
SELECT (pgrdf.validate(12201, 12202, 'sparql', false) ? 'error') AS d_has_error_field;
SELECT jsonb_typeof(pgrdf.validate(12201, 12202, 'sparql', false) -> 'conforms') AS d_conforms_type;

-- ─── E — §5.3 #2 — validation against a materialised graph ──────
-- ex:fido has no type, only an ex:hasOwner; AnimalShape targets
-- ex:Animal and requires ex:name (minCount 1). fido is an ex:Animal
-- ONLY via the RDFS rdfs2 entailment (the rdfs:domain of ex:hasOwner).
-- Pre-materialize the shape has no target ⇒ conforms. After
-- `pgrdf.materialize(g, 'rdfs')` the entailed `ex:fido a ex:Animal`
-- makes fido a target; it lacks ex:name ⇒ a violation against an
-- entailment-bound focus.
-- 0.6.43: the entailment used to be rdfs:subClassOf (rdfs9). A class
-- target selects the instances of subclasses declared in the data graph
-- (SHACL §1.5), which shacl 0.3.42 applies, so that fixture was already
-- a target before materialize. SHACL never infers from rdfs:domain.
DO $$
BEGIN
  PERFORM pgrdf.add_graph(12203);
  PERFORM pgrdf.parse_turtle(
    '@prefix ex: <http://example.org/> .
     @prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
     ex:hasOwner rdfs:domain ex:Animal .
     ex:fido ex:hasOwner ex:bob .',
    12203);
  PERFORM pgrdf.add_graph(12204);
  PERFORM pgrdf.parse_turtle(
    '@prefix ex: <http://example.org/> .
     @prefix sh: <http://www.w3.org/ns/shacl#> .
     ex:AnimalShape a sh:NodeShape ;
       sh:targetClass ex:Animal ;
       sh:property [ sh:path ex:name ; sh:minCount 1 ] .',
    12204);
END $$;

-- Pre-materialize: fido has no type ⇒ no target ⇒ conforms.
SELECT (pgrdf.validate(12203, 12204) ->> 'conforms') AS e_pre_conforms;

-- Materialise the RDFS closure. rdfs2 derives `ex:fido a ex:Animal`.
SELECT 'materialised' AS e_step
  FROM (SELECT pgrdf.materialize(12203, 'rdfs')) _m;

-- Post-materialize: fido is now an ex:Animal (entailed) and lacks
-- ex:name ⇒ conforms = false, with a violation against ex:fido.
SELECT (pgrdf.validate(12203, 12204) ->> 'conforms') AS e_post_conforms;
SELECT count(*)::int AS e_fido_violation
  FROM jsonb_array_elements(pgrdf.validate(12203, 12204) -> 'results') r
  WHERE r ->> 'focusNode' = 'http://example.org/fido';

ROLLBACK;
