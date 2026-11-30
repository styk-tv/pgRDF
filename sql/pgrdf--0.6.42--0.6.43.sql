-- pgrdf 0.6.42 -> 0.6.43: no SQL-surface change. This release moves the
-- build to pgrx 0.20.1 (PostgreSQL 15 to 19) and current dependencies. The
-- install script pgrx 0.20.1 generates holds the same statements as 0.6.42's,
-- in a different order, and every C symbol it names is in this library, so
-- the catalog objects are identical. This script exists so ALTER EXTENSION
-- pgrdf UPDATE walks the chain without a gap.
SELECT 1;
