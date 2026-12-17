#!/usr/bin/env bash
# Runs ON THE PI. Loads a backup from backup.sh into a new database.
#
#   ./restore.sh ~/exactextract-backup restore-check
#
# The first argument is a checkout of your private backup repo; for an older
# night, `git checkout <commit>` there first. The target database must not
# exist yet, so this can never overwrite the live `exactextract`. Documents
# keep their revisions (new_edits=false), so the copy is the same documents,
# not new edits of them. It passes only if the document counts match.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck disable=SC1091
. ./.env
DIR=${1:?usage: restore.sh <backup checkout> <new database name>}
DB=${2:?usage: restore.sh <backup checkout> <new database name>}
B=http://127.0.0.1:5984
admin() { printf 'user = "admin:%s"\n' "$COUCHDB_ADMIN_PASSWORD" | curl -s -K - -H 'Content-Type: application/json' "$@"; }

code=$(admin -o /dev/null -w '%{http_code}' -X PUT "$B/$DB")
[ "$code" = 201 ] || { echo "database $DB could not be created (HTTP $code); it must not exist yet"; exit 1; }

umask 077
body=$(mktemp)
trap 'rm -f "$body" "$body.n"' EXIT
python3 - "$DIR" >"$body" 2>"$body.n" <<'PY'
import glob, json, os, sys
docs = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(sys.argv[1], "*", "*.json")))]
json.dump({"new_edits": False, "docs": docs}, sys.stdout)
print(len(docs), file=sys.stderr)
PY
want=$(cat "$body.n")

code=$(admin -o /dev/null -w '%{http_code}' -X POST "$B/$DB/_bulk_docs" --data-binary @"$body")
[ "$code" = 201 ] || { echo "load failed (HTTP $code)"; exit 1; }
got=$(admin "$B/$DB" | python3 -c 'import json,sys; print(json.load(sys.stdin)["doc_count"])')
echo "backup $want documents, restored $got into $DB"
[ "$want" = "$got" ]
