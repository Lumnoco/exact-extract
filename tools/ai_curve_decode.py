#!/usr/bin/env python3
"""Reference decoder for the vendor's on-device AI curve-generator output.

The model in ``flutter_assets/assets/tflite/curve_generator_model.tflite`` emits
**60 floats**. This module turns those 60 floats into the stage list the vendor
app builds from them, reproducing ``AiService._createAiGeneratedRow``.

Evidence is the official app's own behaviour -- there is no readable twin for
the AI module, unlike the Modbus layer (see ``a tool that is not in the public release``).

The layout, and the whole point of this file::

    60 outputs = 20 stages x 3 values, stride 3

    stage k reads  out[3k]      -> time   (x time_scale, then water-budget trimmed)
                   out[3k + 1]  -> bar    (stored raw)
                   out[3k + 2]  -> flow   (x flow_scale, capped 12, floored 0.1)

The 20-stage cap (``cmp x1, #0x14`` at 0x173ce40) is exactly ``60 / 3``, which is
itself corroboration for the triple reading: the vendor's own guard and the
buffer length agree.

Standard library only. Nothing here talks to a model, a machine or a file --
given the 60 floats it is a pure function, which is what makes it testable
without TensorFlow.
"""

from __future__ import annotations

__all__ = [
    "Stage",
    "DecodeParameters",
    "STRIDE",
    "MAX_STAGES",
    "FLOW_CAP",
    "FLOW_FLOOR",
    "FLOOR_EPSILON",
    "TERMINATION_THRESHOLD",
    "decode_stages",
]


#: Values per stage. ``out[3k]``, ``out[3k+1]``, ``out[3k+2]``.
STRIDE = 3

#: Hard stage cap (``cmp x1, #0x14``, 0x173ce40). Equal to ``60 / STRIDE``.
MAX_STAGES = 20

#: Flow is capped here, and time is scaled up by the ratio so that the stage's
#: water volume is conserved (``fmul``/``fdiv`` by 12.0 at 0x173cf14).
FLOW_CAP = 12.0

#: Flow below this is snapped *up* to it (0x173cf48)...
FLOW_FLOOR = 0.1

#: ...unless it is at or below this, in which case it is left alone (0x173cf38).
#: The gap means flows in (0.001, 0.1) become 0.1 while a true zero stays zero.
FLOOR_EPSILON = 0.001

#: A stage ends the list when *both* its time and flow elements are at or below
#: this. See ``_stage_is_terminal`` for why it is "both" and not "either".
TERMINATION_THRESHOLD = 0.01


class Stage:
    """One decoded stage.

    ``await_time`` carries the vendor's field name and the vendor's value, which
    do not agree: what is written into it is the stage's **water-volume
    increment** (``time * flow``), not a time. That is either a vendor bug or a
    field whose name outlived its meaning; this decoder reproduces the behaviour
    and refuses to guess which. Do not build anything on ``await_time`` without
    resolving it first.
    """

    __slots__ = ("time", "bar", "flow", "await_time")

    def __init__(self, time, bar, flow, await_time):
        self.time = time
        self.bar = bar
        self.flow = flow
        self.await_time = await_time

    def as_dict(self):
        return {
            "time": self.time,
            "bar": self.bar,
            "flow": self.flow,
            "awaitTime": self.await_time,
        }

    def __eq__(self, other):
        if not isinstance(other, Stage):
            return NotImplemented
        return self.as_dict() == other.as_dict()

    def __repr__(self):
        return "Stage(time=%r, bar=%r, flow=%r, await_time=%r)" % (
            self.time, self.bar, self.flow, self.await_time)


class DecodeParameters:
    """The scalars the decode is parameterised on.

    ``time_scale``, ``flow_scale`` and the two water limits are read from
    ``getCurveRecommendation``'s stack slots (fp-296, fp-288, fp-280, fp-0xd0).
    **Their provenance is not fully traced** -- they are per-recommendation
    locals mixing user targets with variant factors, and the AI curve-generator decode stopped short of
    unwinding that caller. They are parameters here rather than constants so the
    layout can be tested without pretending we know their origin.

    ``water_trigger`` and ``water_target`` are genuinely two different stack
    slots in the assembly (the ``>`` comparison at 0x173cf78 reads fp-280; the
    remaining-water subtraction at 0x173cf84 reads fp-0xd0). They may well hold
    the same number in practice. Modelled separately because the assembly does.
    """

    __slots__ = ("time_scale", "flow_scale", "water_trigger", "water_target", "max_stages")

    def __init__(
        self,
        time_scale=1.0,
        flow_scale=1.0,
        water_trigger=None,
        water_target=None,
        max_stages=MAX_STAGES,
    ):
        self.time_scale = time_scale
        self.flow_scale = flow_scale
        self.water_trigger = water_trigger
        self.water_target = water_trigger if water_target is None else water_target
        self.max_stages = max_stages


def _stage_is_terminal(time_element, flow_element):
    """Whether the stage list ends here.

    The assembly tests the two elements in sequence, each with a *forward branch
    into the build path* (0x173cdc0 and 0x173ce14 both jump to 0x173ce3c). Only
    falling through both reaches the exit at 0x173ce18. So a stage survives if
    **either** element clears the threshold, and the list ends only when
    **neither** does.

    That is easy to read backwards -- "stop when either is small" is the
    intuitive rule and the wrong one. A stage with a real flow but a
    near-zero time is kept, not dropped.
    """
    return time_element <= TERMINATION_THRESHOLD and flow_element <= TERMINATION_THRESHOLD


def _apply_flow_floor(flow):
    """Snap small-but-nonzero flow up to ``FLOW_FLOOR`` (0x173cf2c-0x173cf5c)."""
    if flow >= FLOW_FLOOR:
        return flow
    if flow <= FLOOR_EPSILON:
        return flow
    return FLOW_FLOOR


def decode_stages(outputs, parameters=None):
    """Decode the model's 60 floats into a stage list.

    :param outputs: the model output, a sequence of floats. Length need not be
        60 -- the loop is bounded by the buffer as well as by ``max_stages``,
        exactly as the assembly's two length checks are (0x173cd20, 0x173cd64).
    :param parameters: a :class:`DecodeParameters`, or ``None`` for unscaled,
        unbudgeted defaults.
    :returns: a list of :class:`Stage`.
    """
    parameters = parameters or DecodeParameters()

    stages = []
    consumed_water = 0.0
    position = 0

    while position + 2 < len(outputs) and len(stages) < parameters.max_stages:
        time_element = outputs[position]
        flow_element = outputs[position + 2]

        if _stage_is_terminal(time_element, flow_element):
            break

        # Negatives are clamped away before scaling (0x173cecc, 0x173cedc). The
        # output layer is linear, so negatives are entirely possible.
        time = max(0.0, time_element) * parameters.time_scale
        flow = max(0.0, flow_element) * parameters.flow_scale

        # Over the cap, flow is pinned and time stretched by the same ratio, so
        # the stage delivers the same water in longer (0x173cf0c-0x173cf24).
        if flow > FLOW_CAP:
            time = time * flow / FLOW_CAP
            flow = FLOW_CAP

        flow = _apply_flow_floor(flow)

        volume = time * flow

        # The water budget trims the stage that would overrun it. Note it
        # *trims* and does not *terminate*: once the budget is spent the loop
        # keeps emitting zero-length stages until a terminal triple or the cap.
        # Faithful to the assembly, and near-certainly not what was intended.
        if parameters.water_trigger is not None:
            if consumed_water + volume > parameters.water_trigger:
                remaining = max(0.0, parameters.water_target - consumed_water)
                time = remaining / flow if flow > 0.0 else 0.0
                volume = time * flow

        stages.append(
            Stage(
                time=time,
                # Raw, unclamped. The clamped copy -- max(out[3k+1], min_bar) --
                # goes to a different stack slot (fp-344) and is not what lands
                # in the row. Reproduced as-is; see the finding doc.
                bar=outputs[position + 1],
                flow=flow,
                await_time=volume,
            )
        )

        consumed_water += volume
        position += STRIDE

    return stages
