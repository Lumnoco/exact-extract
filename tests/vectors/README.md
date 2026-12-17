# Golden vectors — and where each fact came from

These files are the shared source of truth for the codecs. Both the Swift
implementation and the Python reference in `tools/` are pinned to them, which is
what makes "the two agree" a meaningful statement rather than two copies of the
same guess.

This note covers the one convention that is not obvious from reading a file:
**every claim says how we know it.**

---

## Why provenance is a field and not a comment

Until the prior-art review there were only two kinds of evidence in this project — something
we read out of the vendor app, and something we inferred — and the difference
was carried in prose. The prior-art review added a third kind we had no way to
express: **something a third party measured on their own machine.**

That tier genuinely sits between the other two. It beats our inference, because
somebody actually watched the hardware do it. It does **not** beat our own
capture, because the Lita line shares a firmware but not every per-device cloud
flag, and a value that is true of their machine may not be true of ours.

Register 1422 is the case that forced this: the only field measurement
we have contradicts our `isFastSpeed` default. Which of the two wins is decided
entirely by which tier each sits in, so the tier has to be machine-readable and
per-fact — not a sentence at the top of a file that a reader may or may not
apply to the line they are looking at.

There is also an obligation behind it. Some of these facts came from projects
whose code we may not copy (`docs/07-legal-safety.md` §Third-party prior art).
Citing the observation is what keeps "we used their *facts*, not their code" a
checkable claim rather than an assertion.

---

## The four tiers

Use these exact strings.

| `evidence_source` | Meaning |
| -- | -- |
| `our-live-capture` | Observed by us, on our hardware. The highest authority for our machine. Still thin — the hardware capture sessions is what fills this in. |
| `our-static-analysis` | Read out of the vendor app by us. The default for most of this corpus. |
| `third-party-live` | Measured on a third party's machine and published. Corroborating, not decisive. |
| `inference` | Neither read nor measured. Say so plainly. |

⚠️ **`our-static-analysis` is not a measurement.** Static analysis of a *client*
can only tell you what that client does — never what the machine does. The telemetry-semantics work
is the standing example: register 1417 is real and useful, and the vendor app
never reads it, so no amount of reading the app would ever have found it. A
register marked `confirmed-unused` was a true statement about the app and a
false one about the machine.

---

## How to write it

Two keys, side by side, at the level of the individual fact:

```json
{
  "name": "tflow",
  "evidence_source": "third-party-live",
  "confidence": "contested",
  "evidence": "the prior-art review — observed on their machine; contradicts our is_fast_speed default. See the flow-register scaling question."
}
```

- **`evidence_source`** — one of the four strings above. Which *kind* of
  evidence. ⚠️ Not `source`: that key already means something else in this
  corpus — *where a value comes from*, as in
  `"source": "DeviceDataRows.device.is_fast_speed"` on the flags in
  `telemetry-057c.json`. One key with two meanings in one file is precisely the
  kind of quiet ambiguity these vectors exist to prevent, so the evidence tier
  gets its own name.
- **`evidence`** — free text. The specific citation: a file and line for static
  analysis, an issue and section for a third-party report, a capture reference
  for our own.
- **`confidence`** — how sure we are of the *conclusion*, which is a separate
  axis. A `third-party-live` fact can be `confirmed`; an `our-static-analysis`
  one can be `contested`. Do not collapse the two.

A file whose facts are overwhelmingly one tier may state it once at the top
(`generated_from`), but any fact that differs from the file default **must**
carry its own `evidence_source`. The default is the thing readers forget; the exception
is the thing that matters.

Copy the `evidence_tiers` block from `telemetry-057c.json` into any file that
starts carrying mixed tiers, or point at this README.

---

## The same idea in a tool that is not in the public release

