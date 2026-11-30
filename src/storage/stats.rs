//! `pgrdf.stats()` — cross-backend observability surface.
//!
//! Phase 3 step 1 (LLD §4.1 acceptance): exposes cumulative shmem
//! dict cache counters so the perf regression on `synth-100` can
//! assert that a second load lands the bulk of its term references
//! in shmem rather than the dictionary table.
//!
//! Counters are cumulative since postmaster start. Tests compare
//! deltas rather than absolutes.

use crate::query::plan_cache;
use crate::storage::shmem_cache;
use pgrx::prelude::*;
use serde_json::json;

/// Cumulative cache snapshot as JSONB:
/// ```json
/// {
///   "shmem_ready":           true,
///   "shmem_slots":           16384,
///   "shmem_hits":            1234,
///   "shmem_misses":           567,
///   "shmem_inserts":          600,
///   "shmem_evictions":          0,
///   "plan_cache_hits":         42,
///   "plan_cache_misses":        7,
///   "plan_cache_inserts":       7,
///   "plan_cache_local_size":    7,
///   "path_depth_truncations":   0
/// }
/// ```
///
/// `path_depth_truncations` (Phase E group E1, LLD v0.4 §7.2) counts
/// SPARQL property-path solutions truncated at `pgrdf.path_max_depth`.
/// Always 0 in v0.4.5 (the recursive CTE that would truncate lands
/// with the `+` operator in Phase E group E2); `pgrdf.shmem_reset()`
/// zeroes it.
/// `shmem_ready: false` means the .so was not loaded via
/// `shared_preload_libraries`; the shmem counters are all zero in
/// that case and `put_term_full` runs without the cross-backend
/// cache. The `plan_cache_*` fields come from the per-backend
/// prepared-statement cache (LLD §4.2); `plan_cache_local_size`
/// is THIS backend's cache size — the other plan_cache counters
/// are cumulative across all backends in shmem.
///
/// SQL: `pgrdf.stats() -> JSONB`.
#[search_path(pgrdf, pg_temp)]
#[pg_extern]
fn stats() -> pgrx::JsonB {
    let s = shmem_cache::snapshot();
    let p = plan_cache::snapshot();
    pgrx::JsonB(json!({
        "shmem_ready":          s.ready,
        "shmem_slots":          s.slots,
        "shmem_hits":           s.hits,
        "shmem_misses":         s.misses,
        "shmem_inserts":        s.inserts,
        "shmem_evictions":      s.evictions,
        "plan_cache_hits":      p.hits,
        "plan_cache_misses":    p.misses,
        "plan_cache_inserts":   p.inserts,
        "plan_cache_local_size": p.local_size,
        // Phase E group E1 (LLD v0.4 §7.2): property-path depth-guard
        // scaffold. Always 0 in E1 (the recursive CTE that would
        // truncate lands in group E2); the field is present so
        // tooling can rely on its shape from v0.4.5 onward.
        "path_depth_truncations": s.path_depth_truncations,
        // #114: clauses a translation path refused to silently drop
        // (group-level constructs alongside UNION). The fail-closed
        // counterpart of path_depth_truncations: non-zero means some
        // caller's query shape hits the refusal — or a future path is
        // dropping clauses and must be fixed.
        "filter_clauses_dropped": s.filter_clauses_dropped,
    }))
}

/// Bump the shmem dict cache generation so every previously-cached
/// term reads as cold on next lookup. Idempotent. Cheap (atomic
/// increment).
///
/// Call after `DROP EXTENSION pgrdf; CREATE EXTENSION pgrdf;` if you
/// run that during a session — the new extension's dict id space is
/// fresh and unrelated to the cached one. Production workloads that
/// never drop the extension never need to call this.
///
/// SQL: `pgrdf.shmem_reset() -> void`.
#[search_path(pgrdf, pg_temp)]
#[pg_extern]
fn shmem_reset() {
    shmem_cache::reset();
}

/// TA-D2 spike — pre-warm the shmem dict cache from
/// `_pgrdf_dictionary` so a fresh backend's first ingest can hit
/// the cache for any term already known to the dictionary.
///
/// Walks `_pgrdf_dictionary` ordered by `id` (oldest first — most-
/// likely-shared, e.g. core RDF/RDFS/OWL predicates) and calls
/// `shmem_cache::insert_committed` for each row, up to `limit` rows.
///
/// Returns the number of rows pre-warmed (clipped to actual rows in
/// the dictionary if smaller than `limit`).
///
/// **Use cases:**
///
/// - Boot a fresh backend connecting to a database that already has
///   `_pgrdf_dictionary` populated by prior sessions. Without
///   pre-warm, the new backend's per-ingest path hits SPI for every
///   term despite the dict already knowing them.
/// - After `pgrdf.shmem_reset()` (e.g. post `DROP/CREATE EXTENSION`),
///   re-establish cache contents in one call instead of bleeding
///   through ingest-by-ingest.
///
/// **Measurement scope (TA-D2 spike):**
///
/// 1. Cold ingest LUBM-1 (records baseline shmem_cache_hits).
/// 2. `shmem_reset()` to drop cache contents (dict survives).
/// 3. `shmem_cache_prewarm(100000)` to refill from
///    `_pgrdf_dictionary` (now populated).
/// 4. Ingest LUBM-1 into a different graph — expect
///    shmem_cache_hits dominant, dict_db_calls → near-zero.
///
/// The spike measurement informs the TA-D1 decision (combine with
/// TA-D3 batch path; pre-warm complements but does not replace).
///
/// SQL: `pgrdf.shmem_cache_prewarm(limit BIGINT DEFAULT 100000) -> BIGINT`.
#[search_path(pgrdf, pg_temp)]
#[pg_extern]
fn shmem_cache_prewarm(limit: default!(i64, 100000)) -> i64 {
    shmem_cache_prewarm_impl(limit)
}

/// E2 (SPEC.pgRDF.LIB.v0.6.34) — per-call completeness figures for the
/// most recent pgrdf query verb (`sparql`/`construct`/`describe`) in
/// THIS session. Backend-local and reset at every query-verb entry, so
/// another session's truncation cannot appear here — the property the
/// cumulative `stats()` counters structurally cannot offer (they are
/// instance-global; differencing them across a call is unsound under
/// concurrency, measured both as cross-session delta pollution and as
/// this suite's own parallel-run flake).
///
/// `complete` is derivable as: both figures zero for the call just
/// made. A caller that never ran a query verb this session reads
/// zeros — pair with the query, never consult in isolation.
#[search_path(pgrdf, pg_temp)]
#[pg_extern]
fn last_call_stats() -> pgrx::JsonB {
    let (truncations, filter_drops) = shmem_cache::call_stats();
    pgrx::JsonB(json!({
        "path_depth_truncations": truncations,
        "filter_clauses_dropped": filter_drops,
        // The import report of the loader call just made, in this
        // session: read, stored, made asserted, dropped. null when the
        // most recent call was not a load. A client that shares
        // connections reads the loader's return value or the act record
        // instead: this is per backend.
        "load": shmem_cache::last_load(),
    }))
}

/// Inner SPI body of `shmem_cache_prewarm`, exposed so the loader's
/// lazy-prewarm latch (gated by `pgrdf.shmem_prewarm_on_init` or
/// `pgrdf.ingest_dict_path = 'shmem_warm'`) can call it without
/// round-tripping through the UDF dispatcher.
///
/// **Why `stage_for_commit` not `insert_committed`** — when run
/// inside a transaction that has UNCOMMITTED `_pgrdf_dictionary`
/// rows (e.g. an earlier `parse_turtle` call in the same outer
/// transaction whose path was `baseline` or `batched` and then a
/// later call switched to `shmem_warm` and triggered the auto-
/// prewarm), the `SELECT * FROM _pgrdf_dictionary` here sees those
/// uncommitted rows via MVCC. If we published them to shmem
/// IMMEDIATELY via `insert_committed`, a subsequent ABORT of the
/// outer transaction would leave shmem holding (fingerprint, id)
/// entries pointing to dict rows that no longer exist — a future
/// backend's `shmem_cache::lookup` then returns those stale ids,
/// the per-call cache binds them, the quad gets written with a
/// dict_id whose row was rolled back, and downstream `SELECT FROM
/// _pgrdf_dictionary WHERE lexical_value = ...` returns 0 rows
/// because the dict row never made it past commit. Symptom: tests
/// 20-load-turtle, 21-typed-literals, 22-lang-tags, 130-ingest-
/// dict-paths-parity, every SPARQL-FILTER-LITERAL test below the
/// 130 sequence in the regression suite turns red.
///
/// `stage_for_commit` ties the publish to the same commit/abort
/// callback set the loader uses elsewhere, so the prewarm becomes
/// transactional: on COMMIT the entries land in shmem, on ABORT
/// they're discarded along with the dict rows they reference. The
/// direct-publish form (`insert_committed`) survives only as the
/// commit-callback's drain path, which is correct by construction.
pub(crate) fn shmem_cache_prewarm_impl(limit: i64) -> i64 {
    use pgrx::Spi;
    let mut count: i64 = 0;
    Spi::connect(|client| {
        let table = client
            .select(
                "SELECT id, term_type, lexical_value, datatype_iri_id, language_tag
                 FROM pgrdf._pgrdf_dictionary
                 ORDER BY id
                 LIMIT $1",
                None,
                &[limit.into()],
            )
            .expect("shmem_cache_prewarm: select failed");
        for row in table {
            let id: i64 = row.get(1).expect("id").expect("id NULL");
            let term_type: i16 = row.get(2).expect("term_type").expect("term_type NULL");
            let value: String = row.get(3).expect("value").expect("value NULL");
            let datatype_id: Option<i64> = row.get(4).expect("datatype");
            let language: Option<String> = row.get(5).expect("language");
            shmem_cache::stage_for_commit(term_type, &value, datatype_id, language.as_deref(), id);
            count += 1;
        }
    });
    count
}

// #161: these three act on state shared by every database on the server
// (the shared term cache and its counters), so they are not PUBLIC. The
// installing role and superusers keep them; `stats()` is opened to a
// monitoring role with a plain `GRANT EXECUTE ON FUNCTION pgrdf.stats()`.
// `last_call_stats()` reports the caller's own last query and stays PUBLIC.
pgrx::extension_sql!(
    r#"
REVOKE EXECUTE ON FUNCTION shmem_reset() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION shmem_cache_prewarm(bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION stats() FROM PUBLIC;
"#,
    name = "shared_state_functions_not_public_v0_6_41",
    requires = [stats, shmem_reset, shmem_cache_prewarm],
);

#[cfg(any(test, feature = "pg_test"))]
#[pg_schema]
mod tests {
    use pgrx::prelude::*;

    #[pg_test]
    fn stats_returns_object() {
        let j: pgrx::JsonB = Spi::get_one("SELECT pgrdf.stats()").unwrap().unwrap();
        let v = &j.0;
        assert!(v.is_object(), "stats() must return a JSON object");
        assert!(v.get("shmem_ready").is_some());
        assert!(v.get("shmem_slots").is_some());
        assert!(v.get("shmem_hits").is_some());
    }

    /// `pgrdf.shmem_reset()` invalidates pre-reset cache entries.
    #[pg_test]
    fn shmem_reset_invalidates_slots() {
        use crate::storage::dict::term_type;
        use crate::storage::shmem_cache::{insert_committed, lookup};

        let key = "http://example.com/reset-victim";
        insert_committed(term_type::URI, key, None, None, 12345);
        assert_eq!(lookup(term_type::URI, key, None, None), Some(12345));

        Spi::run("SELECT pgrdf.shmem_reset()").unwrap();
        assert_eq!(
            lookup(term_type::URI, key, None, None),
            None,
            "reset must drop pre-reset entries"
        );
    }

    /// E2 (LIB C2-1/C2-3): the per-call figures are PER CALL — a
    /// truncating query reports non-zero, and the very next clean query
    /// reports zero. The negative control proves the figure CAN be
    /// non-zero (a metric only ever seen at zero is indistinguishable
    /// from one hard-coded to zero — K10).
    #[pg_test]
    fn last_call_stats_is_per_call() {
        Spi::run(
            "SELECT pgrdf.parse_turtle(
                '@prefix ex: <http://example.com/> .
                 ex:l1 ex:sub ex:l2 . ex:l2 ex:sub ex:l3 . ex:l3 ex:sub ex:l4 .',
                9209)",
        )
        .unwrap();
        Spi::run("SET pgrdf.path_max_depth = 2").unwrap();
        Spi::run("SET pgrdf.on_path_truncation = 'count'").unwrap();
        Spi::run(
            "SELECT count(*) FROM pgrdf.sparql(
                 'PREFIX ex: <http://example.com/> SELECT ?o WHERE { ex:l1 ex:sub+ ?o }')",
        )
        .unwrap();
        let t: i64 =
            Spi::get_one("SELECT (pgrdf.last_call_stats()->>'path_depth_truncations')::bigint")
                .unwrap()
                .unwrap();
        assert!(
            t >= 1,
            "truncating call must report non-zero per-call figure"
        );
        Spi::run("RESET pgrdf.path_max_depth").unwrap();
        Spi::run(
            "SELECT count(*) FROM pgrdf.sparql(
                 'PREFIX ex: <http://example.com/> SELECT ?o WHERE { ex:l1 ex:sub+ ?o }')",
        )
        .unwrap();
        let t2: i64 =
            Spi::get_one("SELECT (pgrdf.last_call_stats()->>'path_depth_truncations')::bigint")
                .unwrap()
                .unwrap();
        assert_eq!(
            t2, 0,
            "clean call reports zero — per-call, never cumulative"
        );
        Spi::run("RESET pgrdf.on_path_truncation").unwrap();
    }

    /// #161: the shared-cache maintenance functions and the instance-wide
    /// counters are not PUBLIC. One database's role could otherwise reset
    /// or read state every database on the server shares. `stats()` is
    /// opened with a plain GRANT; the per-call figures stay PUBLIC.
    #[pg_test]
    fn maintenance_functions_are_not_public() {
        // The GRANTs below rewrite the schema's catalog row; the
        // partition-DDL gate comes first, the outermost lock, so this test
        // never holds that row while waiting on a test creating a graph.
        crate::storage::partition::acquire_partition_ddl_gate();
        let public_may = |f: &str| -> bool {
            Spi::get_one_with_args::<bool>(
                "SELECT has_function_privilege('public', $1, 'EXECUTE')",
                &[f.into()],
            )
            .unwrap()
            .unwrap()
        };
        for f in [
            "pgrdf.shmem_reset()",
            "pgrdf.shmem_cache_prewarm(bigint)",
            "pgrdf.stats()",
        ] {
            assert!(!public_may(f), "{f} must not be executable by PUBLIC");
        }
        assert!(
            public_may("pgrdf.last_call_stats()"),
            "the per-call figures stay PUBLIC"
        );

        Spi::run("CREATE ROLE pgrdf_161_app NOLOGIN").unwrap();
        Spi::run("GRANT USAGE ON SCHEMA pgrdf TO pgrdf_161_app").unwrap();
        // Tried in a subtransaction, so a refusal leaves this one usable.
        Spi::run(
            "CREATE FUNCTION pg_temp.t1_try(q text) RETURNS text LANGUAGE plpgsql AS $$ \
             BEGIN \
               BEGIN \
                 SET LOCAL ROLE pgrdf_161_app; \
                 EXECUTE q; \
                 RESET ROLE; \
                 RETURN 'ok'; \
               EXCEPTION WHEN OTHERS THEN \
                 RETURN SQLSTATE; \
               END; \
             END $$",
        )
        .unwrap();
        let as_app = |q: &str| -> String {
            Spi::get_one_with_args::<String>("SELECT pg_temp.t1_try($1)", &[q.into()])
                .unwrap()
                .unwrap()
        };
        assert_eq!(as_app("SELECT pgrdf.stats()"), "42501");
        assert_eq!(as_app("SELECT pgrdf.shmem_reset()"), "42501");
        assert_eq!(as_app("SELECT pgrdf.shmem_cache_prewarm(1)"), "42501");
        assert_eq!(as_app("SELECT pgrdf.last_call_stats()"), "ok");
        Spi::run("GRANT EXECUTE ON FUNCTION pgrdf.stats() TO pgrdf_161_app").unwrap();
        assert_eq!(
            as_app("SELECT pgrdf.stats()"),
            "ok",
            "a GRANT opens stats()"
        );
    }
}
