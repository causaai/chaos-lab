#!/bin/bash
# =============================================================================
# Seed the benchmark schema into the SCLorg PostgreSQL image.
#
# Why this wrapper exists:
#
# The official postgres image auto-runs any *.sql dropped into
# /docker-entrypoint-initdb.d. The SCLorg image used here does not - its
# run-postgresql only *sources* files matching '*.sh' from
# ${APP_DATA}/src/postgresql-start/ (see process_extending_files() in
# /usr/share/container-scripts/postgresql/common.sh). A .sql file mounted
# there is silently ignored, and the database would come up empty with the
# benchmark's /fruits endpoint failing.
#
# So run-benchmark.sh mounts this script alongside create-postgres-data.sql
# in the same ConfigMap, and this feeds the SQL to psql.
#
# This file is SOURCED, not executed: never call 'exit' here, or the database
# startup itself would be terminated.
# =============================================================================

_seed_dir="${APP_DATA:-/opt/app-root}/src/postgresql-start"
_seed_sql="${_seed_dir}/create-postgres-data.sql"
_seed_db="${POSTGRESQL_DATABASE:-fruits}"

if [ ! -f "${_seed_sql}" ]; then
    echo "[postgres-seed] ERROR: ${_seed_sql} not found - schema NOT loaded" >&2
elif psql -tAc "SELECT to_regclass('public.fruits')" "${_seed_db}" 2>/dev/null | grep -q '^fruits$'; then
    # The data volume is an emptyDir, so this normally only triggers if the
    # start scripts run more than once for the same postgres instance.
    echo "[postgres-seed] 'fruits' table already present in ${_seed_db}, skipping seed"
else
    echo "[postgres-seed] seeding database '${_seed_db}' from create-postgres-data.sql"
    if psql -v ON_ERROR_STOP=1 -d "${_seed_db}" -f "${_seed_sql}"; then
        echo "[postgres-seed] seed complete: $(psql -tAc 'SELECT count(*) FROM fruits' "${_seed_db}" 2>/dev/null | tr -d ' ') rows in fruits"
    else
        echo "[postgres-seed] ERROR: seeding failed - the benchmark will not have data" >&2
    fi
fi

unset _seed_dir _seed_sql _seed_db

# Made with Bob
