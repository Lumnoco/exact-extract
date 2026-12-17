#!/usr/bin/env python3
"""Two simulated devices syncing through CouchDB's plain HTTP API.

A throwaway probe for the sync-server decision, not product code. It treats
CouchDB as a document store with a change feed: the app would keep ShotStore
and only PUT/GET docs, using `_changes?since=` as its cursor. CouchDB's own
replication protocol is not used.

Needs a running CouchDB 3 container. The admin password is read from a file
so it never appears on a command line or in output:

    COUCH_URL=http://127.0.0.1:5984 COUCH_PW_FILE=/path/to/pw \
        python3 tools/couchdb_sync_probe.py

It creates (and first deletes) the database `probe` and two device
users, `device-a` and `device-b`.
"""

import base64
import gzip
import json
import os
import secrets
import sys
import urllib.error
import urllib.request
import uuid

URL = os.environ.get("COUCH_URL", "http://127.0.0.1:5984")
DB = "probe"


def request(method, path, auth, body=None, raw=None, ctype="application/json"):
    data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
    req = urllib.request.Request(URL + path, data=data, method=method)
    req.add_header("Authorization", "Basic " + base64.b64encode(auth.encode()).decode())
    if data is not None:
        req.add_header("Content-Type", ctype)
    try:
        with urllib.request.urlopen(req) as resp:
            payload = resp.read()
            status = resp.status
    except urllib.error.HTTPError as err:
        payload, status = err.read(), err.code
    try:
        return status, json.loads(payload)
    except ValueError:
        return status, payload


class Device:
    """One phone or iPad: its own identity, credentials and change cursor."""

    def __init__(self, name, auth):
        self.name, self.auth = name, auth
        self.device_id = str(uuid.uuid4())
        self.since = "0"
        self.seen = {}  # doc id -> latest doc pulled from other devices

    def put(self, doc):
        return request("PUT", f"/{DB}/{doc['_id']}", self.auth, doc)

    def get(self, doc_id):
        return request("GET", f"/{DB}/{doc_id}", self.auth)

    def attach(self, doc_id, rev, name, data, ctype):
        return request("PUT", f"/{DB}/{doc_id}/{name}?rev={rev}", self.auth, raw=data, ctype=ctype)

    def pull(self):
        """Read the change feed from the cursor; skip this device's own writes."""
        status, feed = request(
            "GET", f"/{DB}/_changes?since={self.since}&include_docs=true&limit=100", self.auth)
        assert status == 200, feed
        kept, own = [], 0
        for row in feed["results"]:
            doc = row.get("doc") or {}
            if doc.get("device_id") == self.device_id:
                own += 1
                continue
            kept.append(row)
            self.seen[row["id"]] = doc
        self.since = feed["last_seq"]
        return kept, own


def shot_doc(device, note):
    return {"_id": str(uuid.uuid4()), "type": "shot", "device_id": device.device_id,
            "modified_at": 0.0, "note": note, "dose_g": 18.0, "yield_g": 36.4}


def push_shot(device, note, modified_at):
    doc = shot_doc(device, note)
    doc["modified_at"] = modified_at
    status, body = device.put(doc)
    assert status == 201, body
    samples = json.dumps([[t / 10, 9.0, t * 0.2] for t in range(300)]).encode()
    blob = gzip.compress(samples)
    status, body = device.attach(doc["_id"], body["rev"], "samples.json.gz", blob, "application/gzip")
    assert status == 201, body
    return doc["_id"], len(samples), len(blob)


def setup(admin):
    # A fresh single-node CouchDB has no system databases until they are made.
    for system_db in ("_users", "_replicator"):
        request("PUT", f"/{system_db}", admin)
    request("DELETE", f"/{DB}", admin)
    status, body = request("PUT", f"/{DB}", admin)
    assert status == 201, body
    devices = []
    for name in ("device-a", "device-b"):
        password = secrets.token_urlsafe(16)
        uid = f"org.couchdb.user:{name}"
        status, old = request("GET", f"/_users/{uid}", admin)
        doc = {"_id": uid, "name": name, "type": "user", "roles": [], "password": password}
        if status == 200:
            doc["_rev"] = old["_rev"]
        status, body = request("PUT", f"/_users/{uid}", admin, doc)
        assert status in (201, 202), body
        devices.append(Device(name, f"{name}:{password}"))
    status, body = request("PUT", f"/{DB}/_security", admin,
                           {"admins": {"names": [], "roles": []},
                            "members": {"names": ["device-a", "device-b"], "roles": []}})
    assert status == 200, body
    return devices


def main():
    with open(os.environ["COUCH_PW_FILE"]) as handle:
        admin = "admin:" + handle.read().strip()
    a, b = setup(admin)
    print("== setup: one database, one CouchDB user per device, members-only")
    status, _ = request("GET", f"/{DB}/_all_docs", "nobody:wrong")
    print(f"   unauthenticated read -> HTTP {status}")

    print("\n== 1. each device pushes a shot (gzip samples attachment); A pushes a bean photo")
    shot_a, raw_len, gz_len = push_shot(a, "A's shot", 1000.0)
    shot_b, _, _ = push_shot(b, "B's shot", 1001.0)
    print(f"   samples {raw_len} B raw -> {gz_len} B gzip")
    bean = {"_id": str(uuid.uuid4()), "type": "bean", "device_id": a.device_id,
            "modified_at": 1002.0, "name": "Test roast"}
    status, body = a.put(bean)
    photo = b"\x89PNG\r\n\x1a\n" + os.urandom(2048)
    status, body = a.attach(bean["_id"], body["rev"], "photo.png", photo, "image/png")
    print(f"   bean photo attachment -> HTTP {status}")

    print("\n== 2. each pulls the other's changes via _changes?since=")
    for device in (a, b):
        kept, own = device.pull()
        print(f"   {device.name}: {len(kept)} from the other device, {own} own skipped, "
              f"cursor now {device.since[:24]}...")
    status, blob = request("GET", f"/{DB}/{shot_a}/samples.json.gz", b.auth)
    print(f"   B fetches A's samples: HTTP {status}, gunzip ok = {len(gzip.decompress(blob)) == raw_len}")
    status, got = request("GET", f"/{DB}/{bean['_id']}/photo.png", b.auth)
    print(f"   B fetches A's bean photo: HTTP {status}, bytes match = {got == photo}")

    print("\n== 3. both devices edit the note on A's shot from the same revision")
    _, base_a = a.get(shot_a)
    _, base_b = b.get(shot_a)
    edit_a = dict(base_a, note="edited on A", modified_at=2000.0, device_id=a.device_id)
    edit_b = dict(base_b, note="edited on B", modified_at=2001.0, device_id=b.device_id)
    status, body = a.put(edit_a)
    print(f"   A saves first           -> HTTP {status} {body}")
    status, body = b.put(edit_b)
    print(f"   B saves with stale _rev -> HTTP {status} {body}")
    _, current = b.get(shot_a)
    if edit_b["modified_at"] > current["modified_at"]:
        edit_b["_rev"] = current["_rev"]
        status, body = b.put(edit_b)
        print(f"   B is newer (2001 > {current['modified_at']:.0f}): re-put on current _rev -> HTTP {status}")
    _, final = a.get(shot_a)
    print(f"   winner note = {final['note']!r}; samples attachment kept = "
          f"{'samples.json.gz' in final.get('_attachments', {})}")
    # Trap: a PUT without the _attachments stubs drops the attachment.
    bare = {k: v for k, v in final.items() if k != "_attachments"}
    bare["note"] = "edited without stubs"
    status, _ = a.put(bare)
    _, after = a.get(shot_a)
    print(f"   PUT that omits _attachments -> HTTP {status}; attachment kept = "
          f"{'samples.json.gz' in after.get('_attachments', {})}")

    print("\n== 4. A deletes B's shot; B pulls")
    _, doc = a.get(shot_b)
    status, _ = request("DELETE", f"/{DB}/{shot_b}?rev={doc['_rev']}", a.auth)
    print(f"   plain DELETE -> HTTP {status}")
    kept, _ = b.pull()
    for row in kept:
        if row["id"] == shot_b:
            print(f"   B sees: deleted={row.get('deleted')}, tombstone body={row['doc']}")
    print("   (plain DELETE keeps no device_id, so the deleting device cannot skip its own)")

    print("\n== 5. B pushes 3 shots, A pulls them, then A 'deletes all' in one _bulk_docs")
    ids = [push_shot(b, f"B shot {i}", 3000.0 + i)[0] for i in range(3)]
    a.pull()
    gone = []
    for doc_id in ids:
        _, doc = a.get(doc_id)
        gone.append({"_id": doc_id, "_rev": doc["_rev"], "_deleted": True,
                     "device_id": a.device_id, "modified_at": 4000.0})
    status, body = request("POST", f"/{DB}/_bulk_docs", a.auth, {"docs": gone})
    print(f"   _bulk_docs -> HTTP {status}, ok = {sum(1 for r in body if r.get('ok'))}/{len(gone)}")
    kept, own = b.pull()
    deleted = [r for r in kept if r.get("deleted")]
    print(f"   B pulls: {len(deleted)} deletions; tombstone keeps device_id = "
          f"{all(r['doc'].get('device_id') == a.device_id for r in deleted)}")
    kept, own = a.pull()
    print(f"   A pulls: {len(kept)} from others, {own} own skipped (its deletes carry device_id)")

    print("\nPROBE DONE")


if __name__ == "__main__":
    sys.exit(main())
