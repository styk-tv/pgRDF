-- pgrdf 0.6.43 -> 0.6.44: no SQL-surface change. This release changes how
-- validate and sparql behave inside existing functions (SHACL-SPARQL
-- sh:prefixes and $PATH, one result per sh:sparql violation in 'pgrdf'
-- mode, langMatches in FILTER) and adds tests; no function, type or
-- catalog object is added, removed or changed. This script exists so
-- ALTER EXTENSION pgrdf UPDATE walks the chain without a gap.
SELECT 1;
