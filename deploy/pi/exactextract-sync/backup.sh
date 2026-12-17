#!/usr/bin/env bash
# Runs ON THE PI, nightly from cron, in ~/exactextract-sync.
#
# Dumps the whole `exactextract` database into your private backup repo
# (EXACTEXTRACT_DATA_URL in .env), one JSON file per document (shots/, beans/,
# profiles/), and pushes. "Delete all" on one device deletes on every device,
# so this is the copy that survives it, and it survives the Pi's card too.
#
# One file per document, not one archive per night, so git stores only what
# changed and its history is the retention: every past night is a commit.
# The repo is kept apart from the app's so it can be shared on its own.
#
# Pushes with a deploy key that can write to that one repo only.
#
#   ./backup.sh            # prints one line: "backup ok", "no changes", or fails
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck disable=SC1091
. ./.env

REPO=${EXACTEXTRACT_DATA_DIR:-$HOME/exactextract-backup}
URL=${EXACTEXTRACT_DATA_URL:?set EXACTEXTRACT_DATA_URL in .env: the ssh URL of your private backup repo}
export GIT_SSH_COMMAND="ssh -i $HOME/.ssh/exactextract_data -o IdentitiesOnly=yes"

if [ ! -d "$REPO/.git" ]; then
    git clone -q "$URL" "$REPO" 2>/dev/null
    # An empty repo clones with no branch; name it main, as GitHub expects.
    git -C "$REPO" symbolic-ref HEAD refs/heads/main
    git -C "$REPO" config core.sshCommand "$GIT_SSH_COMMAND"
    git -C "$REPO" config user.name "exactextract backup"
    git -C "$REPO" config user.email "exactextract-backup@pi.local"
fi
# Only this script writes here, but the README may be edited on GitHub.
git -C "$REPO" pull -q --ff-only 2>/dev/null || true

umask 077
dump=$(mktemp)
trap 'rm -f "$dump"' EXIT
# The admin password goes through a curl config on stdin, never argv.
printf 'user = "admin:%s"\n' "$COUCHDB_ADMIN_PASSWORD" |
    curl -sf -K - "http://127.0.0.1:5984/exactextract/_all_docs?include_docs=true&attachments=true" >"$dump"

# Rebuild the folders from the dump, so a deleted shot shows as a removed
# file. A dump that doesn't parse, or is empty, fails before anything is
# touched, so a bad night never commits an empty library.
count=$(python3 - "$dump" "$REPO" <<'PY'
import json, os, shutil, sys
rows = json.load(open(sys.argv[1]))["rows"]
if not rows:
    sys.exit("backup FAILED: the database returned no documents")
repo = sys.argv[2]
folders = {"shot": "shots", "bean": "beans", "profile": "profiles"}
for name in list(folders.values()) + ["other"]:
    shutil.rmtree(os.path.join(repo, name), ignore_errors=True)
for row in rows:
    doc = row["doc"]
    folder = os.path.join(repo, folders.get(doc.get("type"), "other"))
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, doc["_id"] + ".json"), "w") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
        f.write("\n")
print(len(rows))
PY
)

if [ ! -f "$REPO/README.md" ]; then
    cat >"$REPO/README.md" <<'EOF'
# Exact Extract data

Shot, coffee and profile history from the Exact Extract app, backed up every
night from the sync server on the Pi. One JSON file per record:

* `shots/`: each shot, with its samples as a gzip attachment (base64)
* `beans/`: the coffees
* `profiles/`: the brew profiles

Every night is a commit, so an older state is a `git checkout` away. To load
a copy back into CouchDB, see `deploy/pi/exactextract-sync/restore.sh` in the
app repo.
EOF
fi

git -C "$REPO" add -A
if git -C "$REPO" diff --cached --quiet; then
    echo "$(date -Is) backup ok: no changes ($count documents)"
    exit 0
fi
git -C "$REPO" commit -q -m "Backup $(date +%Y-%m-%d): $count documents"
git -C "$REPO" push -q origin HEAD
echo "$(date -Is) backup ok: $count documents pushed ($(git -C "$REPO" rev-parse --short HEAD))"
