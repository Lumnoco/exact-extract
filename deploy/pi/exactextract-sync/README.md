# Exact Extract sync server (the Pi)

CouchDB 3.5.3 at `http://<pi-address>:5984`, or the Pi's Tailscale
address on port 5984. Database `exactextract`, readable only by the
logins `device-iphone` and `device-ipad`. The Pi sync server; the reasoning is in
A research note that is not in the public release.

On the Pi it lives in `~/exactextract-sync/`.

## Passwords

Generated on the Pi by `setup.sh` into `~/exactextract-sync/.env`
(mode 600). They are never in this repo or in chat. To pair a device, read its
password on the Pi:

```bash
grep DEVICE_IPHONE ~/exactextract-sync/.env
```

The admin page (Fauxton) is `http://<pi-address>:5984/_utils`, logged in as
`admin` with `COUCHDB_ADMIN_PASSWORD` from the same file.

## Changing the setup

* `compose.yml` and `setup.sh`: `scp` them over, then run `./setup.sh` on the
  Pi. It is safe to re-run, and it keeps the existing `.env`.
* `local.ini`: the image's entrypoint takes ownership of it at start, so `scp`
  gets "Permission denied". Write it through the container, then restart:

  ```bash
  ssh pi@<pi-address> 'docker exec -i exactextract-sync sh -c "cat > /opt/couchdb/etc/local.d/exactextract.ini"' < deploy/pi/exactextract-sync/local.ini
  ```

## Known limits

* **It listens on every interface.** Keeping it off the internet depends on
  the router not forwarding 5984 (unverified). Every request except `/_up`
  needs a login.
* **Plain HTTP.** On home Wi-Fi the device login travels unencrypted; over
  Tailscale it is encrypted. HTTPS is to be decided with the app wiring.
* **No memory cap.** `mem_limit` is discarded because the Pi's kernel has the
  memory cgroup off.
* **It survives a Pi reboot** (verified 2026-11-16). CouchDB was running about
  30 s after boot with 0 restarts, and the database and both device logins
  were intact, and the Pi's other containers came back too.

## Backups

* **Nightly, on the Pi:** cron runs `backup.sh` at 2:30. It writes the whole
  database into your private backup repo, one JSON file per record (`shots/`, `beans/`, `profiles/`), commits and
  pushes. It logs to `backup.log`. A night with no changes makes no commit,
  and a dump that doesn't parse fails before anything is touched.
* **Retention is git history:** every night is a commit, so an older state is
  a `git checkout` in `~/exactextract-backup`. It lives off the Pi,
  so a dead card loses nothing.
* **Push access:** a deploy key (`~/.ssh/exactextract_data` on the Pi) that
  can write to that one repo only.
* **Setup:** create an empty private git repo, add the deploy key to it with
  write access, and put its ssh URL in the Pi's `~/exactextract-sync/.env`:

  ```bash
  EXACTEXTRACT_DATA_URL=git@github.com:<you>/<backup-repo>.git
  ```

  `backup.sh` refuses to run without it. The clone lives in
  `~/exactextract-backup` unless `EXACTEXTRACT_DATA_DIR` says otherwise.
* **Restore check:** `./restore.sh ~/exactextract-backup <new-db>`
  loads a checkout into a database that must not exist yet, so it can't
  overwrite `exactextract`. It passes only if the counts match. Verified
  2026-11-24: 203 documents pushed, and all 203 restored.
* ⚠️ **Not yet a one-step undo of "delete all".** The backup holds every
  shot, but getting them back onto the devices after a delete-all is
  unverified: the devices hold their own deletion records. Ask before
  attempting it.

## Checks

```bash
tools/sync_acceptance_pi.sh
```

Runs the two-device acceptance against this server, in a throwaway database
with throwaway logins, all removed on exit.

## Rollback

```bash
ssh pi@<pi-address> 'cd ~/exactextract-sync && docker compose down'
```

Then delete the folder. `data/` is owned by the container's user, so deleting
it needs `sudo`.
