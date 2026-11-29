//! pgRDF custom GUCs.
//!
//! Phase E group E1 (LLD v0.4 §7.2) introduces the first pgRDF custom
//! GUC: `pgrdf.path_max_depth`. It bounds how far a recursive
//! property-path CTE will walk before the solution set is truncated
//! (truncated, NOT errored — a counter surfaces on `pgrdf.stats()` as
//! `path_depth_truncations`).
//!
//! E1 only **registers** the GUC and makes it readable
//! (`SHOW pgrdf.path_max_depth` / `current_setting(...)`); the depth
//! is not yet *enforced* anywhere because no recursive CTE exists
//! until Phase E group E2. A depth guard without recursion would be
//! dead code, so the read of [`path_max_depth`] only starts mattering
//! when E2 wires `+`.
//!
//! Registration must happen in `_PG_init` (both the postmaster
//! shared-preload path and the lazy backend-load path) — that is the
//! only place `DefineCustomIntVariable` may be called. pgrx's
//! `GucRegistry::define_int_guc` is the safe wrapper.

use pgrx::guc::{GucContext, GucFlags, GucRegistry, GucSetting, PostgresGucEnum};
use std::ffi::CString;

/// Default property-path recursion depth bound (LLD v0.4 §7.2:
/// "`$MAX_DEPTH` defaults to 64").
pub(crate) const DEFAULT_PATH_MAX_DEPTH: i32 = 64;
/// Minimum (LLD v0.4 §7.2 range `1..1024`). A depth of 0 would make
/// every recursive path empty — never useful.
pub(crate) const MIN_PATH_MAX_DEPTH: i32 = 1;
/// Maximum (LLD v0.4 §7.2 range `1..1024`).
pub(crate) const MAX_PATH_MAX_DEPTH: i32 = 1024;

/// `pgrdf.path_max_depth` — recursive property-path depth bound.
/// `Userset` context: any role may `SET` it per-session (it only
/// affects that session's query plans, never another backend).
pub(crate) static PATH_MAX_DEPTH: GucSetting<i32> = GucSetting::<i32>::new(DEFAULT_PATH_MAX_DEPTH);

/// `pgrdf.path_max_pairs` — the memory budget of one property-path walk
/// (SPEC 0.6.37 §3.2). `path_max_depth` bounds how FAR a walk goes, not
/// how WIDE: an unbound `?s p+ ?o` over a large predicate is the whole
/// transitive closure. The breadth-first walk counts every (start,
/// reached) pair it holds in backend memory — which `temp_file_limit`
/// does not cover — and refuses 54000 past this many, instead of
/// exhausting the backend. Bind an endpoint (the walk then seeds from
/// it) or raise the budget deliberately.
pub(crate) static PATH_MAX_PAIRS: GucSetting<i32> = GucSetting::<i32>::new(1_000_000);

/// `pgrdf.diff_max_rows` — the memory budget of `graph_diff` /
/// `graph_diff_summary` (SPEC 0.6.37 §3.5): the blank-node-bearing
/// triples read per graph and the difference rows held before return.
/// Past it the call refuses 54000 instead of exhausting the backend.
pub(crate) static DIFF_MAX_ROWS: GucSetting<i32> = GucSetting::<i32>::new(5_000_000);

/// `pgrdf.digest_max_bnode_quads`: the memory budget of the whole-graph
/// digests (`graph_digest`, `structural_digest`, and so `graph_manifest`).
/// They stream a graph's ground triples and hold only its distinct
/// blank-node-bearing triples, which blank-node labelling needs together.
/// Past this many the call refuses 54000 instead of exhausting the backend.
pub(crate) static DIGEST_MAX_BNODE_QUADS: GucSetting<i32> = GucSetting::<i32>::new(5_000_000);

/// `pgrdf.max_inmemory_triples`: a guard for the two functions that hold
/// a whole graph in backend memory by design, `materialize` (the reasoner)
/// and `validate` (the SHACL engine). 0, the default, is no limit. When
/// set, a call over more triples refuses 54000 before it reads the graph.
pub(crate) static MAX_INMEMORY_TRIPLES: GucSetting<i32> = GucSetting::<i32>::new(0);

/// `pgrdf.on_path_truncation` — what a query does when a recursive
/// property-path walk (`+` / `*`) actually hits `pgrdf.path_max_depth`
/// (issue #14, fail-closed truncation; detected by the per-`+`
/// truncation probe, so a cycle that terminates naturally never
/// triggers it):
///
/// * `count` — the pre-#14 behaviour: bump the cumulative
///   `pgrdf.stats().path_depth_truncations` counter and return the
///   (depth-limited) rows silently.
/// * `warn` (default) — `count` plus a client-visible WARNING per
///   truncated walk, so a partial result is never silent.
/// * `error` — fail the query with a stable-prefix error instead of
///   returning a partial result. The fail-closed mode for closure
///   queries (e.g. an un-materialised `rdfs:subClassOf*` type-closure
///   walk feeding a carve) where under-collection would silently
///   propagate into a curated slice.
///
/// #71: a native enum GUC — an unrecognised value is refused AT SET
/// by postgres itself, naming the valid values. It can no longer be
/// set wrong and read differently.
pub(crate) static ON_PATH_TRUNCATION: GucSetting<OnPathTruncation> =
    GucSetting::<OnPathTruncation>::new(OnPathTruncation::Warn);

// ─────────────────────────────────────────────────────────────────────
// TA-7 — dict-path GUCs
// ─────────────────────────────────────────────────────────────────────
//
// TA-D1's USER APPROVED decision: combine TA-D3 (batched dict
// resolution) + TA-D2 (shmem cache prewarm) into the default
// `parse_turtle` ingest path. These three GUCs gate the rollout so
// the legacy single-term SPI path stays callable for parity testing.

/// Default dict batch size — terms per `put_terms_batch` chunk in
/// the `combined` / `batched` paths. 500 balances per-SPI roundtrip
/// amortisation against the deferred latency between parsing a term
/// and seeing it in the quad buffer.
pub(crate) const DEFAULT_DICT_BATCH_SIZE: i32 = 500;
/// Minimum `dict_batch_size`. `0` is reserved as an alias for the
/// legacy single-term path; the int-range minimum stays at 1.
pub(crate) const MIN_DICT_BATCH_SIZE: i32 = 0;
/// Maximum `dict_batch_size`. Beyond ~10k the memory footprint of
/// the defer queue starts to matter on small-RAM hosts.
pub(crate) const MAX_DICT_BATCH_SIZE: i32 = 10_000;

/// Default `pgrdf.bulk_defer_index_min` — the parallel bulk loader
/// (`load_turtle(..., bulk_load => true)`) only defers + rebuilds the
/// hexastore + dict-hash indexes when the parsed triple count reaches
/// this threshold. 100k sits well above any unit-test fixture and below
/// the smallest benchmark scale (LUBM-10 = 1.32M), so tiny loads —
/// including the parallel pgrx test suite — never trigger the global
/// ACCESS-EXCLUSIVE index DDL.
pub(crate) const DEFAULT_BULK_DEFER_INDEX_MIN: i32 = 100_000;

/// `pgrdf.ingest_dict_path` — selects which dict-resolution path
/// `parse_turtle` + `load_turtle` (and verbose variants) dispatch
/// through. Valid values:
///
/// * `baseline` — legacy single-term `put_term_full` SPI per term.
///   What v0.5.36 and earlier defaulted to. Kept for parity tests.
/// * `batched`  — TA-D3 path: 2-pass (materialise all triples, then
///   bulk resolve via `put_terms_batch`). Validated as the v0.5.27
///   spike (-17% e2e at LUBM-1).
/// * `shmem_warm` — TA-D2 path: hot-cache check first, fallback to
///   per-term SPI on miss. No batching. Validated as the v0.5.28
///   spike (-54% e2e at LUBM-1 with prewarm).
/// * `combined` — production target: single-pass streaming with
///   hot-cache check first, defer queue for misses, bulk-resolve at
///   `dict_batch_size` or quad-flush boundary. The TA-7 production
///   landing. Default since v0.5.37.
///
/// `Userset` context (per-session override is safe — the path is
/// idempotent w.r.t. the resulting `_pgrdf_quads` rows; only the
/// per-term SPI shape differs).
pub(crate) static INGEST_DICT_PATH: GucSetting<IngestDictPath> =
    GucSetting::<IngestDictPath>::new(IngestDictPath::Combined);

/// `pgrdf.dict_batch_size` — terms per `put_terms_batch` chunk in
/// the `combined` / `batched` paths. `0` is interpreted as "fall
/// back to single-term SPI" (equivalent to selecting `baseline`).
pub(crate) static DICT_BATCH_SIZE: GucSetting<i32> =
    GucSetting::<i32>::new(DEFAULT_DICT_BATCH_SIZE);

/// `pgrdf.staged_temp_tablespaces` — when non-empty, the staged bulk
/// loader emits `SET LOCAL temp_tablespaces = '<value>'` in every
/// staged phase's session GUCs (STAGE/DICT/RESOLVE/INDEX), routing
/// that phase's temp-file spill — dominated by RESOLVE's forced
/// parallel 3-way hash join, which spilled ~3 TB at 8.2 B rows — off
/// the PGDATA disk and onto the named tablespace(s). Empty (the
/// default) emits nothing, so the server's own `temp_tablespaces`
/// default is inherited (the prior behaviour, unchanged).
///
/// The value is a tablespace-name list — a comma-separated list of
/// SQL identifiers — exactly like the core `temp_tablespaces` GUC. It
/// is validated as such before interpolation (see
/// [`crate::storage::staged::phases::temp_tablespaces_set_fragment`]);
/// anything carrying a quote, semicolon, or other non-identifier
/// character is rejected so the value can never break out of the
/// emitted `SET LOCAL` statement.
///
/// `Userset` context: an operator can `SET` it per session before a
/// staged load to steer that load's spill; it never affects another
/// backend.
pub(crate) static STAGED_TEMP_TABLESPACES: GucSetting<Option<CString>> =
    GucSetting::<Option<CString>>::new(None);

/// `pgrdf.staged_resolve_strategy` — selects the planner join strategy
/// the staged loader's RESOLVE phase forces. RESOLVE joins the staged
/// rows against the dictionary; the join OUTPUT is identical for any
/// join method, so this is purely a PERFORMANCE knob (it does not change
/// the rows written).
///
/// One of `auto` | `hash` | `index`:
/// * `auto` — emit no `enable_*` forcing; let the planner choose using
///   the adaptive `work_mem` + the dict resolve index + the parallel
///   reloption already in place. Still bumps `hash_mem_multiplier`.
/// * `hash` — force the all-hash-join (the historical behaviour:
///   `enable_hashjoin = on`, everything else off). Identical output, but
///   at 8.2 B rows the hash build spills multi-TB to temp.
/// * `index` (default) — force the low-spill index-nested-loop path
///   (`enable_nestloop = on` + index scans on, hash/merge off). The
///   at-scale-validated default: an out-of-the-box 8.2 B-triple
///   Wikidata-truthy load on E64ads_v7 completes with no multi-TB hash
///   spill / no ENOSPC.
///
/// #71: a native enum GUC — an unrecognised value is refused AT SET.
///
/// `Userset` context: an operator can `SET` it per session before a
/// staged load to steer that load's RESOLVE plan.
pub(crate) static STAGED_RESOLVE_STRATEGY: GucSetting<StagedResolveStrategy> =
    GucSetting::<StagedResolveStrategy>::new(StagedResolveStrategy::Index);

/// `pgrdf.staged_resolve_strategy` values (#71). The join output is
/// identical for any choice — a performance knob, not a correctness
/// one — which is exactly why a typo must not silently pick one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PostgresGucEnum)]
pub(crate) enum StagedResolveStrategy {
    #[name = c"auto"]
    Auto,
    #[name = c"hash"]
    Hash,
    #[name = c"index"]
    Index,
}

impl StagedResolveStrategy {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Hash => "hash",
            Self::Index => "index",
        }
    }
}

/// `pgrdf.shmem_prewarm_on_init` — when on, the shmem dict cache
/// is auto-prewarmed from `_pgrdf_dictionary` once per backend
/// before the first ingest call observes it. Default off because
/// the prewarm cost (~one SPI scan of the full dict) is paid
/// up-front and rarely amortises in short-lived workloads.
pub(crate) static SHMEM_PREWARM_ON_INIT: GucSetting<bool> = GucSetting::<bool>::new(false);

/// `pgrdf.auto_analyze` — when on (default), `pgrdf.materialize` runs
/// `ANALYZE pgrdf._pgrdf_quads` after writing inferred triples so the
/// planner has fresh statistics for the inference-inflated table. The
/// closure of an `owl:TransitiveProperty` (e.g. LUBM `subOrganizationOf`)
/// inflates join cardinalities; without stats the planner mis-plans
/// complex multi-pattern queries on a freshly materialized graph (LUBM
/// Q2: 180 s → 1 s). `ANALYZE` is sample-based (fixed sub-second cost),
/// so this is on by default; set off to manage `ANALYZE` externally.
pub(crate) static AUTO_ANALYZE: GucSetting<bool> = GucSetting::<bool>::new(true);

/// `pgrdf.bulk_defer_index_min` — triple-count threshold at/above which
/// `load_turtle(..., bulk_load => true)` drops the hexastore (SPO/POS/
/// OSP) + dict `_pgrdf_dict_val_idx` indexes before loading and rebuilds
/// them after, skipping per-row index maintenance during a fresh bulk
/// load. The drop/rebuild takes ACCESS EXCLUSIVE on the global tables,
/// so it is gated above this threshold (default 100k). Only consulted on
/// the empty-dict fast path.
pub(crate) static BULK_DEFER_INDEX_MIN: GucSetting<i32> =
    GucSetting::<i32>::new(DEFAULT_BULK_DEFER_INDEX_MIN);

/// `pgrdf.ingest_dict_path` as a NATIVE ENUM GUC (#71). Postgres
/// itself refuses an unrecognised value AT SET, listing the valid
/// ones — the previous string GUC silently fell back to `Combined`
/// at read, so an operator could set a typo, get no error, and run
/// in a different mode than the one they asked for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PostgresGucEnum)]
pub(crate) enum IngestDictPath {
    #[name = c"baseline"]
    Baseline,
    #[name = c"batched"]
    Batched,
    #[name = c"shmem_warm"]
    ShmemWarm,
    #[name = c"combined"]
    Combined,
}

impl IngestDictPath {
    /// Canonical lowercase name of the path, matching the GUC enum
    /// values. Surfaced as the `path` field in the verbose-ingest
    /// JSONB (TA-5) so callers can confirm which route the dispatch
    /// actually selected for a given call.
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Baseline => "baseline",
            Self::Batched => "batched",
            Self::ShmemWarm => "shmem_warm",
            Self::Combined => "combined",
        }
    }
}

/// Longest value a declared-identity setting accepts, in bytes.
pub(crate) const DECLARED_MAX_BYTES: usize = 128;

/// The declared identity of the client: what it says about itself. The
/// act record and `graph_activity()` copy these as they stand when an act
/// starts. They are provenance and are never used to authorise anything.
/// A server that shares connections between clients sets all five on
/// every transaction (`SET LOCAL`, or `set_config(name, value, true)`).
pub(crate) static DECLARED_WORKSPACE: GucSetting<Option<CString>> =
    GucSetting::<Option<CString>>::new(None);
pub(crate) static DECLARED_AGENT: GucSetting<Option<CString>> =
    GucSetting::<Option<CString>>::new(None);
pub(crate) static DECLARED_THREAD: GucSetting<Option<CString>> =
    GucSetting::<Option<CString>>::new(None);
pub(crate) static DECLARED_ON_BEHALF_OF: GucSetting<Option<CString>> =
    GucSetting::<Option<CString>>::new(None);
pub(crate) static DECLARED_HARNESS: GucSetting<Option<CString>> =
    GucSetting::<Option<CString>>::new(None);

/// `pgrdf.graph_owner_enforce`: when on, the destructive graph acts belong
/// to the graph's recorded owner and to the storage owner. Superuser-set
/// (per database with `ALTER DATABASE ... SET`): a role the rule restricts
/// must not be able to switch it off.
pub(crate) static GRAPH_OWNER_ENFORCE: GucSetting<bool> = GucSetting::<bool>::new(false);

/// `pgrdf.notify_acts`: when on, each recorded act issues
/// `NOTIFY pgrdf_acts`. Superuser-set: transactions that notify are
/// serialised against each other at commit, across the whole server.
pub(crate) static NOTIFY_ACTS: GucSetting<bool> = GucSetting::<bool>::new(false);

/// Check hook of the five declared-identity settings: at most
/// [`DECLARED_MAX_BYTES`] bytes (22001), no control characters (22023).
/// A value is refused, never truncated or cleaned: a reader of the act
/// record must be able to trust that what it shows is what was set.
#[pgrx::pg_guard]
unsafe extern "C-unwind" fn check_declared(
    newval: *mut *mut std::ffi::c_char,
    _extra: *mut *mut std::ffi::c_void,
    _source: pgrx::pg_sys::GucSource::Type,
) -> bool {
    let value = unsafe {
        if newval.is_null() || (*newval).is_null() {
            return true;
        }
        std::ffi::CStr::from_ptr(*newval)
    };
    let bytes = value.to_bytes();
    if bytes.len() > DECLARED_MAX_BYTES {
        unsafe {
            pgrx::guc::GucCheckError::new(format!(
                "a declared-identity setting takes at most {DECLARED_MAX_BYTES} bytes, got {}",
                bytes.len()
            ))
            .with_errcode(
                pgrx::pg_sys::errcodes::PgSqlErrorCode::ERRCODE_STRING_DATA_RIGHT_TRUNCATION as i32,
            )
            .with_hint("Use a short slug or an id, never a filesystem path.")
            .apply();
        }
        return false;
    }
    if bytes.iter().any(|b| *b < 0x20 || *b == 0x7f) {
        unsafe {
            pgrx::guc::GucCheckError::new(
                "a declared-identity setting must not contain control characters",
            )
            .with_errcode(
                pgrx::pg_sys::errcodes::PgSqlErrorCode::ERRCODE_INVALID_PARAMETER_VALUE as i32,
            )
            .apply();
        }
        return false;
    }
    true
}

/// Register every pgRDF custom GUC. Called once from `_PG_init`.
pub fn register() {
    GucRegistry::define_int_guc(
        c"pgrdf.diff_max_rows",
        c"Memory budget of graph_diff / graph_diff_summary, in rows.",
        c"Blank-node-bearing triples read per graph, and difference rows held \
          before return. Past it the call refuses with SQLSTATE 54000 \
          instead of exhausting the backend; narrow the diff or raise this.",
        &DIFF_MAX_ROWS,
        1_000,
        i32::MAX,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_int_guc(
        c"pgrdf.digest_max_bnode_quads",
        c"Memory budget of graph_digest / structural_digest / graph_manifest, in \
          blank-node-bearing triples.",
        c"The whole-graph digests stream ground triples and hold only the distinct \
          triples that involve a blank node. Past this many the call refuses with \
          SQLSTATE 54000 instead of exhausting the backend; raise it deliberately.",
        &DIGEST_MAX_BNODE_QUADS,
        1,
        i32::MAX,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_int_guc(
        c"pgrdf.max_inmemory_triples",
        c"Largest graph materialize and validate will read into memory; 0 is no limit.",
        c"materialize and validate hold whole graphs in backend memory by design. \
          When this is above 0 and a call would read more triples (validate: the \
          data graph plus the shapes graph), it refuses with SQLSTATE 54000 before \
          reading anything. Usually set per database by the operator.",
        &MAX_INMEMORY_TRIPLES,
        0,
        i32::MAX,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_int_guc(
        c"pgrdf.path_max_pairs",
        c"Memory budget of one SPARQL property-path walk, in (start, reached) pairs.",
        c"A recursive property path (+, *) is walked breadth-first in backend \
          memory, which temp_file_limit does not cover. Past this many pairs \
          the query refuses with SQLSTATE 54000 instead of exhausting the \
          backend. Binding an endpoint makes the walk start there.",
        &PATH_MAX_PAIRS,
        1_000,
        i32::MAX,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_int_guc(
        c"pgrdf.path_max_depth",
        c"Maximum recursion depth for SPARQL property-path CTEs.",
        c"Recursive property-path operators (*, +) walk the graph up to \
          this many hops. Solutions whose path exceeds the bound are \
          truncated (not errored); the count surfaces on pgrdf.stats() \
          as path_depth_truncations. Depth enforcement lands with the \
          recursive operators in Phase E group E2; E1 only registers \
          the knob.",
        &PATH_MAX_DEPTH,
        MIN_PATH_MAX_DEPTH,
        MAX_PATH_MAX_DEPTH,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_enum_guc(
        c"pgrdf.on_path_truncation",
        c"Behaviour when a property-path walk hits pgrdf.path_max_depth.",
        c"One of 'count' | 'warn' | 'error'. 'count' silently bumps \
          pgrdf.stats().path_depth_truncations (the pre-#14 \
          behaviour); 'warn' (default) additionally raises a \
          client-visible WARNING per truncated walk so a partial \
          result is never silent; 'error' fails the query instead of \
          returning a depth-truncated result — the fail-closed mode \
          for closure queries feeding a carve. An unrecognised value \
          is refused at SET (#71).",
        &ON_PATH_TRUNCATION,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_enum_guc(
        c"pgrdf.ingest_dict_path",
        c"Dict-resolution path used by parse_turtle / load_turtle.",
        c"One of 'baseline' | 'batched' | 'shmem_warm' | 'combined'. \
          'baseline' is the pre-v0.5.37 single-term SPI path; \
          'batched' is the TA-D3 2-pass path; 'shmem_warm' is the \
          TA-D2 hot-cache-then-SPI path; 'combined' is the v0.5.37+ \
          production default that streams the parser with a defer \
          queue, falling back to put_terms_batch at \
          pgrdf.dict_batch_size or at quad-flush boundaries. An \
          unrecognised value is refused at SET (#71).",
        &INGEST_DICT_PATH,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_int_guc(
        c"pgrdf.dict_batch_size",
        c"Terms per put_terms_batch flush in the batched / combined paths.",
        c"500 by default. Higher values amortise the per-SPI cost \
          over more terms at the price of per-batch memory + latency \
          between parsing a term and writing the quad it appears in. \
          0 = fall back to single-term SPI (equivalent to selecting \
          ingest_dict_path = 'baseline').",
        &DICT_BATCH_SIZE,
        MIN_DICT_BATCH_SIZE,
        MAX_DICT_BATCH_SIZE,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_bool_guc(
        c"pgrdf.shmem_prewarm_on_init",
        c"Auto-prewarm the shmem dict cache before the first ingest.",
        c"When on, the first parse_turtle / load_turtle call in a \
          backend will run pgrdf.shmem_cache_prewarm() once before \
          its main work. Default off: the prewarm is one full SPI \
          scan of _pgrdf_dictionary and rarely amortises in \
          short-lived workloads.",
        &SHMEM_PREWARM_ON_INIT,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_bool_guc(
        c"pgrdf.auto_analyze",
        c"Run ANALYZE after materialize so the planner has fresh stats.",
        c"When on (default), pgrdf.materialize runs ANALYZE on \
          _pgrdf_quads after writing inferred triples. The inference \
          closure (e.g. owl:TransitiveProperty) inflates join \
          cardinalities; without fresh stats the planner mis-plans \
          complex multi-pattern queries on the materialized graph \
          (LUBM Q2: 180 s -> 1 s). ANALYZE is sample-based (sub-second), \
          so default on; set off to manage ANALYZE externally.",
        &AUTO_ANALYZE,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_string_guc(
        c"pgrdf.staged_temp_tablespaces",
        c"Tablespace(s) the staged bulk loader routes its temp spill to.",
        c"Empty by default (inherit the server's temp_tablespaces). When set \
          to a tablespace-name list (the same comma-separated identifier list \
          temp_tablespaces takes), the staged loader runs every phase \
          (STAGE/DICT/RESOLVE/INDEX) with SET LOCAL temp_tablespaces = '<value>', \
          routing temp files — dominated by RESOLVE's forced parallel 3-way hash \
          join, which spilled ~3 TB at 8.2 B rows — off the PGDATA disk onto the \
          named tablespace(s). The value must be a plain identifier list (no \
          quotes/semicolons); an unsafe value is rejected and the spill stays on \
          the server default.",
        &STAGED_TEMP_TABLESPACES,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_enum_guc(
        c"pgrdf.staged_resolve_strategy",
        c"Join strategy the staged loader's RESOLVE phase forces.",
        c"One of 'auto' | 'hash' | 'index'. 'auto' forces no \
          join method, letting the planner choose with the adaptive \
          work_mem + dict resolve index already in place (bumps \
          hash_mem_multiplier only). 'hash' forces the all-hash-join \
          (the historical behaviour; identical output but spills multi-TB \
          to temp at 8.2 B rows). 'index' (default) forces the low-spill \
          index-nested-loop path — the at-scale-validated default \
          (out-of-the-box 8.2 B-triple load, no ENOSPC). The join output \
          is identical for any method — this is a performance knob, not a \
          correctness one. An unrecognised value is refused at SET (#71).",
        &STAGED_RESOLVE_STRATEGY,
        GucContext::Userset,
        GucFlags::default(),
    );
    GucRegistry::define_int_guc(
        c"pgrdf.bulk_defer_index_min",
        c"Triple threshold above which bulk_load defers + rebuilds indexes.",
        c"load_turtle(..., bulk_load => true) on a fresh database drops the \
          hexastore (SPO/POS/OSP) and the dict _pgrdf_dict_val_idx index \
          before loading and rebuilds them afterwards, when the parsed \
          triple count is at least this value (default 100000). The \
          drop/rebuild takes ACCESS EXCLUSIVE on the global tables, so \
          small loads stay below it. Set very high to disable; 0 = always \
          defer (only safe with no concurrent writers on the tables).",
        &BULK_DEFER_INDEX_MIN,
        0,
        i32::MAX,
        GucContext::Userset,
        GucFlags::default(),
    );
    for (name, short, setting) in [
        (
            c"pgrdf.workspace",
            c"Declared identity: the workspace the client works in.",
            &DECLARED_WORKSPACE,
        ),
        (
            c"pgrdf.agent",
            c"Declared identity: the agent or seat acting.",
            &DECLARED_AGENT,
        ),
        (
            c"pgrdf.thread",
            c"Declared identity: the conversation or session thread.",
            &DECLARED_THREAD,
        ),
        (
            c"pgrdf.on_behalf_of",
            c"Declared identity: the person the client acts for.",
            &DECLARED_ON_BEHALF_OF,
        ),
        (
            c"pgrdf.harness",
            c"Declared identity: the client software, as <catalog-id>/<version>.",
            &DECLARED_HARNESS,
        ),
    ] {
        // SAFETY: the check hook is #[pg_guard]ed and only reads its argument.
        unsafe {
            GucRegistry::define_string_guc_with_hooks(
                name,
                short,
                c"Copied into the act record (pgrdf.graph_acts) and pgrdf.graph_activity as it \
                  stands when a graph-level act starts. Stated by the client and never used to \
                  authorise anything. At most 128 bytes, no control characters. A server that \
                  shares connections between clients must set all five on every transaction.",
                setting,
                GucContext::Userset,
                GucFlags::default(),
                Some(check_declared),
                None,
                None,
            );
        }
    }
    GucRegistry::define_bool_guc(
        c"pgrdf.graph_owner_enforce",
        c"Reserve the destructive graph acts for the graph's owner.",
        c"Off by default: privileges alone decide, as before graphs had a recorded owner. \
          When on, drop_graph, clear_graph, lock_graph, unlock_graph, dedup_graph and \
          set_graph_owner refuse 42501 unless the caller holds the privileges of the graph's \
          recorded owner or of the storage owner. A graph with no recorded owner stays \
          governed by privileges alone. Set by a superuser, usually per database.",
        &GRAPH_OWNER_ENFORCE,
        GucContext::Suset,
        GucFlags::default(),
    );
    GucRegistry::define_bool_guc(
        c"pgrdf.notify_acts",
        c"Issue NOTIFY pgrdf_acts for each recorded graph-level act.",
        c"Off by default. When on, each act row is followed by NOTIFY on channel pgrdf_acts \
          with the payload <act_id>:<graph_id>:<act>, delivered when the act commits. \
          PostgreSQL serialises the commits of transactions that notify, across every \
          database of the server, so this is set by a superuser.",
        &NOTIFY_ACTS,
        GucContext::Suset,
        GucFlags::default(),
    );
    // Every pgrdf.* setting is defined above. Reserving the prefix makes a
    // misspelt name an error instead of a silent new placeholder (PG 15+,
    // which is every major pgRDF builds for).
    unsafe {
        pgrx::pg_sys::MarkGUCPrefixReserved(c"pgrdf".as_ptr());
    }
}

/// The currently-effective `pgrdf.path_max_depth` for this session.
///
/// E1 has no caller that enforces this yet (no recursive CTE exists);
/// the accessor exists so E2 can guard its `WITH RECURSIVE` walk
/// (`WHERE depth < path_max_depth()`) the moment `+` lands, without
/// re-touching the GUC plumbing. `#[allow(dead_code)]` keeps clippy
/// quiet until E2 wires the first read.
#[allow(dead_code)]
pub(crate) fn path_max_depth() -> i32 {
    PATH_MAX_DEPTH.get()
}

/// Resolved `pgrdf.path_max_pairs` for this call.
pub(crate) fn path_max_pairs() -> i32 {
    PATH_MAX_PAIRS.get()
}

/// Resolved `pgrdf.diff_max_rows` for this call.
pub(crate) fn diff_max_rows() -> i32 {
    DIFF_MAX_ROWS.get()
}

/// Resolved `pgrdf.digest_max_bnode_quads` for this call.
pub(crate) fn digest_max_bnode_quads() -> usize {
    DIGEST_MAX_BNODE_QUADS.get().max(1) as usize
}

/// Resolved `pgrdf.max_inmemory_triples` for this call; `None` when the
/// guard is off.
pub(crate) fn max_inmemory_triples() -> Option<i64> {
    match MAX_INMEMORY_TRIPLES.get() {
        n if n > 0 => Some(n as i64),
        _ => None,
    }
}

/// The in-memory guard: refuse 54000 when `verb` would read more triples
/// into backend memory than `pgrdf.max_inmemory_triples` allows. `count`
/// (the triples `verb` would read from `what`) runs only when the guard is
/// on, so the default costs nothing. Call it before reading or changing
/// anything.
pub(crate) fn require_inmemory_limit(verb: &str, what: &str, count: impl FnOnce() -> i64) {
    let Some(limit) = max_inmemory_triples() else {
        return;
    };
    let n = count();
    if n > limit {
        crate::refuse_with_hint(
            pgrx::pg_sys::errcodes::PgSqlErrorCode::ERRCODE_PROGRAM_LIMIT_EXCEEDED,
            format!(
                "{verb}: {what} holds {n} triples, more than \
                 pgrdf.max_inmemory_triples={limit}; {verb} reads them all into backend memory"
            ),
            "Nothing was read or changed. Raise pgrdf.max_inmemory_triples (0 is no limit) \
             when the backend has the memory for it, or run on a smaller graph."
                .to_string(),
        );
    }
}

/// Resolved `pgrdf.ingest_dict_path` for this call, applying the
/// `dict_batch_size = 0` → baseline override so the two GUCs combine
/// in the obvious way. Since #71 the GUC is a native enum, so no
/// string parse and no fallback path exist here at all.
pub(crate) fn ingest_dict_path() -> IngestDictPath {
    if DICT_BATCH_SIZE.get() == 0 {
        return IngestDictPath::Baseline;
    }
    INGEST_DICT_PATH.get()
}

/// Resolved `pgrdf.auto_analyze` — whether `materialize` should run
/// `ANALYZE` after writing inferred triples (M1; default on).
pub(crate) fn auto_analyze() -> bool {
    AUTO_ANALYZE.get()
}

/// `pgrdf.on_path_truncation` policy (issue #14; native enum GUC
/// since #71 — an unrecognised value is refused at SET, so the
/// per-read warning fallback is gone by construction).
#[derive(Clone, Copy, PartialEq, Eq, Debug, PostgresGucEnum)]
pub(crate) enum OnPathTruncation {
    /// Bump `path_depth_truncations` only (silent; pre-#14 behaviour).
    #[name = c"count"]
    Count,
    /// Counter + a client-visible WARNING per truncated walk.
    #[name = c"warn"]
    Warn,
    /// Fail the query rather than return a depth-truncated result.
    #[name = c"error"]
    Error,
}

/// Resolved `pgrdf.on_path_truncation` for this session.
pub(crate) fn on_path_truncation() -> OnPathTruncation {
    ON_PATH_TRUNCATION.get()
}

/// Resolved `pgrdf.dict_batch_size` for this call. Returns at least
/// 1 (a 0 GUC routes to the baseline path before this is consulted).
pub(crate) fn dict_batch_size() -> usize {
    let n = DICT_BATCH_SIZE.get();
    if n <= 0 {
        DEFAULT_DICT_BATCH_SIZE as usize
    } else {
        n as usize
    }
}

/// Resolved `pgrdf.shmem_prewarm_on_init`. The lazy-prewarm latch in
/// `loader::ingest_dispatch` consults this on every ingest call.
pub(crate) fn shmem_prewarm_on_init() -> bool {
    SHMEM_PREWARM_ON_INIT.get()
}

/// Resolved `pgrdf.bulk_defer_index_min` — the triple threshold at/above
/// which the parallel bulk loader defers + rebuilds its indexes.
pub(crate) fn bulk_defer_index_min() -> i32 {
    BULK_DEFER_INDEX_MIN.get()
}

/// Resolved `pgrdf.staged_temp_tablespaces` for this session, trimmed.
/// `None`/blank → an empty string (the staged loader then emits no
/// `temp_tablespaces` override and inherits the server default). The
/// returned string is the operator's raw list; validation + SQL
/// fragment construction live in
/// [`crate::storage::staged::phases::temp_tablespaces_set_fragment`],
/// which the staged loader consults. Reads the GUC the same way as
/// [`ingest_dict_path`] (`.get()` → `Option<CString>` → `&str`).
pub(crate) fn staged_temp_tablespaces() -> String {
    let raw = STAGED_TEMP_TABLESPACES.get();
    raw.as_ref()
        .and_then(|c| c.to_str().ok())
        .map(str::trim)
        .unwrap_or("")
        .to_string()
}

/// Resolved `pgrdf.staged_resolve_strategy` for this session as its
/// canonical lowercase string, which is what the strategy →
/// SQL-fragment mapping in
/// [`crate::storage::staged::phases::resolve_join_strategy_sql`]
/// consumes. Since #71 the GUC is a native enum: an invalid value is
/// refused at SET, `RESET` restores the default `index`, and the
/// blank/typo fallback arms downstream are unreachable.
pub(crate) fn staged_resolve_strategy() -> String {
    STAGED_RESOLVE_STRATEGY.get().as_str().to_string()
}

#[cfg(any(test, feature = "pg_test"))]
#[pgrx::pg_schema]
mod tests {
    use pgrx::prelude::*;

    /// #71 — an unrecognised value is refused AT SET by postgres
    /// itself. Before the enum conversion this SET succeeded silently
    /// and the read fell back to 'combined': set wrong, run different.
    #[pg_test(error = "invalid value for parameter \"pgrdf.ingest_dict_path\": \"nonsense\"")]
    fn guc_ingest_dict_path_refuses_at_set() {
        Spi::run("SET pgrdf.ingest_dict_path = 'nonsense'").unwrap();
    }

    #[pg_test(error = "invalid value for parameter \"pgrdf.on_path_truncation\": \"whatever\"")]
    fn guc_on_path_truncation_refuses_at_set() {
        Spi::run("SET pgrdf.on_path_truncation = 'whatever'").unwrap();
    }

    #[pg_test(error = "invalid value for parameter \"pgrdf.staged_resolve_strategy\": \"fastest\"")]
    fn guc_staged_resolve_strategy_refuses_at_set() {
        Spi::run("SET pgrdf.staged_resolve_strategy = 'fastest'").unwrap();
    }

    /// Every documented value still accepted, reads back canonically,
    /// and RESET restores the default — the refusal must not have
    /// narrowed the valid set.
    #[pg_test]
    fn guc_enum_valid_values_roundtrip() {
        for v in ["baseline", "batched", "shmem_warm", "combined"] {
            Spi::run(&format!("SET pgrdf.ingest_dict_path = '{v}'")).unwrap();
            assert_eq!(
                Spi::get_one::<String>("SHOW pgrdf.ingest_dict_path").unwrap(),
                Some(v.to_string())
            );
        }
        for v in ["count", "warn", "error"] {
            Spi::run(&format!("SET pgrdf.on_path_truncation = '{v}'")).unwrap();
        }
        for v in ["auto", "hash", "index"] {
            Spi::run(&format!("SET pgrdf.staged_resolve_strategy = '{v}'")).unwrap();
        }
        Spi::run("RESET pgrdf.staged_resolve_strategy").unwrap();
        assert_eq!(
            Spi::get_one::<String>("SHOW pgrdf.staged_resolve_strategy").unwrap(),
            Some("index".to_string())
        );
    }
}

/// `pgrdf.graph_owner_enforce` for this session.
pub(crate) fn graph_owner_enforce() -> bool {
    GRAPH_OWNER_ENFORCE.get()
}

/// `pgrdf.notify_acts` for this session.
pub(crate) fn notify_acts() -> bool {
    NOTIFY_ACTS.get()
}
