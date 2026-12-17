#!/usr/bin/env python3
"""Seed the iOS Simulator's Exact Extract database with realistic sample data.

For clicking around the app without a machine. Writes directly to the app's
SQLite file, so **no demo-data code ships in the product** — the alternative
was a debug seeding path inside the app, which would then have to be kept out
of release builds forever.

Deterministic: the same library and the same shots every run.

Assumes schema v6. Build, install and launch the app once first so
the migrations have run, then quit it — SQLite is not safe to write underneath
a live reader.

    xcrun simctl terminate <UDID> com.lumnoco.exactextract
    DB=$(xcrun simctl get_app_container <UDID> com.lumnoco.exactextract data)
    python3 tools/seed_simulator.py "$DB/Library/Application Support/ExactExtract/shots.sqlite"

⚠️ It DELETES every existing shot and coffee first. That is the point — the
demo driver generates a new shot every ~40 s while the app is open, so a
seeded library accumulates junk rows around it. Re-run this to get back to a
clean set.

What it produces, chosen to exercise the states the UI actually has:

  * 5 coffees with generated bag photos, at different days off roast
  * 28 shots over ~3 weeks
  * ~1 in 4 with no preparation recorded, so "same as last time" has
    something to reach back past
  * ~1 in 3 entirely unrated, and rated ones mostly 0 on the axes, so the
    nil-vs-0 distinction is visible rather than theoretical
  * ~1 in 6 with no scale, so the "absence is normal" paths are on screen
"""

import math
import os
import random
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import zlib

DB = sys.argv[1]
random.seed(20260902)  # deterministic, so re-running gives the same library

# --- bag photos ---------------------------------------------------------------
# Real JPEGs, generated rather than shipped: a flat colour band with a darker
# stripe, which is enough to tell four bags apart at a glance in a list.


def png(width, height, rgb, stripe):
    def chunk(tag, data):
        c = tag + data
        return struct.pack(">I", len(data)) + c + struct.pack(">I", zlib.crc32(c))

    # Whole rows at a time — a per-pixel loop at 900x900 is ~800k iterations
    # per bag and takes longer than the rest of this script put together.
    base = b"\x00" + bytes(rgb) * width
    band = b"\x00" + bytes(stripe) * width
    raw = b"".join(
        band if (height * 0.45 < y < height * 0.62) else base
        for y in range(height))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )


def jpeg(rgb, stripe, size):
    with tempfile.TemporaryDirectory() as d:
        p, j = os.path.join(d, "a.png"), os.path.join(d, "a.jpg")
        open(p, "wb").write(png(size, size, rgb, stripe))
        subprocess.run(
            ["sips", "-s", "format", "jpeg", p, "--out", j],
            check=True, capture_output=True)
        return open(j, "rb").read()


# --- the library --------------------------------------------------------------
# roast_level is the RoastLevel rawValue; 0..4 on a 5-point scale.
BEANS = [
    ("Ethiopia Guji",   "Square Mile",  "Ethiopia", "Washed",   1, 12, (198, 132, 74),  (120, 72, 40)),
    ("Kenya Nyeri AA",  "Workshop",     "Kenya",    "Washed",   2, 5,  (176, 62, 58),   (96, 30, 28)),
    ("Brazil Cerrado",  "Assembly",     "Brazil",   "Natural",  3, 26, (92, 122, 84),   (48, 68, 44)),
    ("Colombia Huila",  "Origin",       "Colombia", "Honey",    2, 3,  (74, 108, 158),  (36, 60, 96)),
    ("Decaf Sumatra",   "Square Mile",  "Indonesia","Swiss Water", 3, 41, (128, 108, 148), (72, 58, 88)),
]

DAY = 86400.0
now = time.time()

db = sqlite3.connect(DB)
cur = db.cursor()

version = cur.execute("PRAGMA user_version").fetchone()[0]
if version != 6:
    sys.exit(f"expected schema v6, found v{version} — build and launch the app first")

# Clear the demo-driver noise. Samples cascade, but this database was opened by
# a build that may predate the cascade, so be explicit.
cur.execute("DELETE FROM scale_sample")
cur.execute("DELETE FROM sample")
cur.execute("DELETE FROM shot")
cur.execute("DELETE FROM bean")

bean_ids = []
for name, roaster, origin, process, roast, days_off, rgb, stripe in BEANS:
    cur.execute(
        """INSERT INTO bean (name, roaster, origin, process, roast_level,
                             roasted_on, notes, created_at, thumbnail, photo)
           VALUES (?,?,?,?,?,?,?,?,?,?)""",
        (name, roaster, origin, process, roast,
         now - days_off * DAY, "", now - (days_off + 1) * DAY,
         jpeg(rgb, stripe, 240), jpeg(rgb, stripe, 900)))
    bean_ids.append(cur.lastrowid)

# --- shots --------------------------------------------------------------------
# A plausible pull: pre-infusion ramp, a plateau, a declining tail. Values are
# invented but the *shapes* are right, so the charts and the feature extractor
# have something meaningful to work on.


def registers(t, pressure, flow, weight, pump_s, water_ml):
    r = [0] * 22
    r[1] = int(t * 10)
    r[5] = 932
    r[6] = int(pressure * 10)
    r[7] = int(water_ml)
    r[11] = int(weight * 10)
    r[13] = int(pump_s)
    r[18] = int(flow * 10)
    return b"".join(struct.pack(">H", v) for v in r)


def make_shot(index):
    """One shot, varied enough to exercise every state the UI has."""
    age_days = index * 0.7 + random.uniform(0, 0.4)
    started = now - age_days * DAY
    duration = random.uniform(26, 34)
    peak = random.uniform(8.4, 9.3)
    dose = random.choice([17.5, 18.0, 18.0, 18.0, 18.5, 20.0])
    yield_g = dose * random.uniform(1.9, 2.4)

    # Roughly one shot in six has no scale attached, so the UI's "absence is
    # normal" paths are visible rather than theoretical.
    has_scale = index % 6 != 3
    first_drop = random.uniform(5.5, 9.0)

    samples, scale_samples = [], []
    water = 0.0
    for step in range(0, int(duration * 10) + 1):
        t = step / 10.0
        if t < 3:
            pressure = peak * (t / 3.0)
        elif t < duration * 0.45:
            pressure = peak
        else:
            pressure = peak * (1 - 0.42 * (t - duration * 0.45) / (duration * 0.55))
        flow = 0.0 if t < first_drop else min(2.6, 0.7 + 1.7 * (t - first_drop) / 6.0)
        weight = 0.0 if t < first_drop else min(yield_g, yield_g * (t - first_drop) / (duration - first_drop))
        water += (0.9 if t < first_drop else 2.1) * 0.1
        pump_s = t  # no dwell in these profiles
        samples.append((t, pressure, flow, weight, pump_s, water))
        if has_scale and step % 1 == 0:
            noise = random.uniform(-0.02, 0.02) if t > first_drop else 0.0
            scale_samples.append((t, max(0.0, weight + noise), flow))

    cur.execute(
        """INSERT INTO shot (started_at, ended_at, wall_clock_duration, peak_pressure,
                             final_weight, note, flag_fast_time, flag_fast_speed,
                             flag_has_scale, flag_cleaning, final_scale_weight,
                             bean_id, dose_g, grind_setting, grind_label,
                             rating_overall, rating_acidity, rating_bitterness,
                             rating_sweetness, rating_body, first_drop_scale_time)
           VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
        (started, started + duration, duration, peak, yield_g, "",
         1, 1, 1 if has_scale else 0, 0,
         yield_g if has_scale else None,
         *preparation(index), *rating(index),
         first_drop if has_scale else None))
    shot_id = cur.lastrowid

    cur.executemany(
        """INSERT INTO sample (shot_id, seq, time, pressure, flow, weight, brew_temp,
                               registers, pump_active_time, pumped_volume_ml)
           VALUES (?,?,?,?,?,?,?,?,?,?)""",
        [(shot_id, i, t, p, f, w, 93.2,
          registers(t, p, f, w, pump, ml), pump, ml)
         for i, (t, p, f, w, pump, ml) in enumerate(samples)])

    if scale_samples:
        cur.executemany(
            """INSERT INTO scale_sample (shot_id, seq, time, weight, flow_rate, raw)
               VALUES (?,?,?,?,?,?)""",
            [(shot_id, i, t, w, f, b"\x03\x0b") for i, (t, w, f) in enumerate(scale_samples)])


def preparation(index):
    """bean_id, dose, grind value, grind label.

    Every fourth shot is left unlabelled, so "same as last time" has something
    to reach back past and the history list shows both states.
    """
    if index % 4 == 3:
        return (None, None, None, None)
    bean = bean_ids[index % len(bean_ids)]
    dose = random.choice([17.5, 18.0, 18.0, 18.5])
    grind = round(random.uniform(9.0, 13.0), 1)
    label = random.choice([None, None, "2.5 turns", "just past the mark"])
    return (bean, dose, grind, label)


def rating(index):
    """overall + four deviation axes.

    A third are left entirely unrated, and among the rated ones the axes are
    mostly 0 with occasional deviations — which is what a real log looks like
    and what makes the nil-vs-0 distinction visible in the UI.
    """
    if index % 3 == 2:
        return (None, None, None, None, None)
    overall = random.choice([2, 3, 3, 4, 4, 5])
    axis = lambda: random.choice([0, 0, 0, -1, 1, -2, 2])
    return (overall, axis(), axis(), axis(), axis())


for i in range(28):
    make_shot(i)

db.commit()
print("beans:", cur.execute("SELECT count(*) FROM bean").fetchone()[0])
print("shots:", cur.execute("SELECT count(*) FROM shot").fetchone()[0])
print("rated:", cur.execute("SELECT count(*) FROM shot WHERE rating_overall IS NOT NULL").fetchone()[0])
print("with bean:", cur.execute("SELECT count(*) FROM shot WHERE bean_id IS NOT NULL").fetchone()[0])
print("with scale:", cur.execute("SELECT count(*) FROM shot WHERE final_scale_weight IS NOT NULL").fetchone()[0])
print("samples:", cur.execute("SELECT count(*) FROM sample").fetchone()[0])
db.close()
