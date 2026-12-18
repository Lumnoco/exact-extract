#!/usr/bin/env python3
"""Reference encoder/decoder for the Wendougee Lita brew-curve ("craft") register layout.

Primary evidence is the official app's own frame traffic, cross-checked against
captures of the machine.

Drives entirely off ``tests/vectors/curve-encoding.json``. Standard library only.

Output is a list of *Modbus operations* at the register level::

    {"fc": "10", "address": 2048, "quantity": 7, "registers": [1, 1, 1, 1, 36, 0, 0]}
    {"fc": "06", "address": 87, "value": 2}
    {"fc": "05", "address": 158, "value": True}

Frame assembly (slave id, byte count, CRC-16/MODBUS, ASCII-hex) is deliberately
*not* done here -- ``tools/crc16.py`` and the framing helper own that.

Two encoder paths exist, matching both implementations:

``mode`` "1"/"2"
    A stored-recipe *slot* selected by ``keyNum`` (1..4), 167 registers of
    reserved space at 2048 / 2560 / 3048 / 3560. Flat records: a 7-register
    header at the slot base, then one stage record every 9 registers from
    base+8, then a single FC06 at ``87 + (keyNum-1)``.

``mode`` "3"
    The free / hand-drawn curve at base 760, ``num`` 64. A genuine point
    series: 128 points de-interleaved column-major into 8 blocks of 64 --
    (bar, rflow, weight, flow) x (points 0-63, points 64-127) -- followed by a
    six-write trailer ending in a coil pulse on 158 + (keyNum-1).

See ``a research note that is not in the public release`` for the evidence.
"""

from __future__ import annotations

import json
import os

__all__ = [
    "CurveEncodingError",
    "EmptySlotError",
    "load_layout",
    "encode",
    "decode",
    "encode_slot_recipe",
    "decode_slot_recipe",
    "decode_slot_from_block",
    "slot_block_to_ops",
    "encode_free_curve",
    "decode_free_curve",
    "pad_points",
    "max_stages",
]

_DEFAULT_LAYOUT = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "tests",
    "vectors",
    "curve-encoding.json",
)


class CurveEncodingError(ValueError):
    """Raised when a curve cannot be encoded (bad mode, out-of-range value...)."""


class EmptySlotError(CurveEncodingError):
    """The block read back from a slot holds no recipe.

    Its own class because "this shortcut key has never been written" is a normal
    thing to find on a real machine, not a malformed input. A hardware capture read all four
    slots on a machine in daily use and found **three of them all-zero** (keys 1,
    3 and 4), so this is the common case, and a caller that walks every slot
    looking for recipes wants to skip these quietly rather than treat them as
    corruption.

    It also matters that this is *refused* rather than decoded. An all-zero
    header is not neutral: offset 0 reads as "scale present", offset 2 as
    "direct extraction" and offset 5 as a 0 g target, so decoding it would hand
    back a plausible-looking brew-by-weight direct-extraction recipe with a zero
    target -- which is exactly the profile the zero-target header question says the machine accepts and
    then silently refuses to brew. Empty must not be able to masquerade as
    authored.
    """


def load_layout(path: str | None = None) -> dict:
    """Load the JSON layout spec. Defaults to tests/vectors/curve-encoding.json."""
    with open(path or _DEFAULT_LAYOUT, "r", encoding="utf-8") as fh:
        return json.load(fh)


# --------------------------------------------------------------------------- #
# coercions -- these mirror the app's own `Number(...)` / `_getIntValue` chains
# --------------------------------------------------------------------------- #


def _as_str(value, default="0") -> str:
    if value is None:
        return default
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    return str(value)


def _as_int(value, default=0) -> int:
    """Mirror of Number(x) / BleCommandGenerator._getIntValue: parse, round, fall back."""
    if value is None:
        return default
    if isinstance(value, bool):
        return int(value)
    if isinstance(value, int):
        return value
    if isinstance(value, float):
        return int(round(value))
    try:
        return int(round(float(str(value).strip())))
    except (TypeError, ValueError):
        return default


def _as_float(value, default=0.0) -> float:
    if value is None:
        return default
    if isinstance(value, bool):
        return float(int(value))
    if isinstance(value, (int, float)):
        return float(value)
    try:
        return float(str(value).strip())
    except (TypeError, ValueError):
        return default


def _unwrap(value):
    """The app accepts either a bare number or a `{value: n}` envelope."""
    if isinstance(value, dict) and "value" in value:
        return value["value"]
    return value


def _scaled(value, scale: int) -> int:
    return int(round(_as_float(_unwrap(value)) * scale))


def _check_range(name: str, value, low, high) -> None:
    value = _unwrap(value)
    if value is None:
        raise CurveEncodingError("%s is missing" % name)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        try:
            value = float(value)
        except (TypeError, ValueError):
            raise CurveEncodingError("%s is not numeric: %r" % (name, value))
    if value < low or value > high:
        raise CurveEncodingError(
            "%s out of range: %r not in [%s, %s]" % (name, value, low, high)
        )


def _check_registers(registers, layout) -> None:
    low, high = layout["ranges"]["register"]
    for i, reg in enumerate(registers):
        if isinstance(reg, bool) or not isinstance(reg, int):
            raise CurveEncodingError("register[%d] is not an int: %r" % (i, reg))
        if reg < low or reg > high:
            raise CurveEncodingError(
                "register[%d] out of range: %d not in [%d, %d]" % (i, reg, low, high)
            )


def _stages(curve: dict) -> list:
    """The stage list; `data` is the app's key, `waterInjection` is accepted too."""
    return curve.get("data") or curve.get("waterInjection") or []


# --------------------------------------------------------------------------- #
# slot recipe (mode "1" / "2")
# --------------------------------------------------------------------------- #


def max_stages(layout: dict | None = None) -> int:
    """How many stage records fit inside the reserved slot.

    Largest ``i`` with ``offset + stride*i + count <= capacity``; for the real
    numbers (8, 9, 6, 167) that is i=17, so 18 records, the last ending exactly
    at offset 167. That exact fit is strong corroboration for the geometry.
    """
    layout = layout or load_layout()
    slot = layout["slots"]
    stage = layout["blocks"]["stage"]
    usable = slot["capacity_registers"] - stage["offset"] - stage["count"]
    return usable // stage["stride"] + 1


def _validate_slot_curve(curve: dict, layout: dict) -> None:
    rng = layout["ranges"]
    mode = _as_str(curve.get("mode"))
    if mode not in ("1", "2"):
        raise CurveEncodingError("slot encoder supports mode '1' or '2', got %r" % mode)

    key_num = curve.get("keyNum")
    _check_range("keyNum", key_num, *rng["keyNum"])
    if _as_int(key_num) != key_num:
        raise CurveEncodingError("keyNum must be a whole number, got %r" % key_num)
    _check_range("real_mode", curve.get("real_mode", 2), *rng["real_mode"])

    _check_range("water", curve.get("water", 0), *rng["water_ml"])
    _check_range("weight", curve.get("weight", 0), *rng["weight_g"])
    _check_range("flow", curve.get("flow", 0), *rng["flow"])
    _check_brew_target(curve)

    stages = _stages(curve)
    limit = max_stages(layout)
    if len(stages) > limit:
        raise CurveEncodingError(
            "%d stages supplied; the %d-register slot holds at most %d"
            % (len(stages), layout["slots"]["capacity_registers"], limit)
        )
    for i, stage in enumerate(stages):
        _check_range("data[%d].time" % i, stage.get("time", 0), *rng["time_s"])
        _check_range("data[%d].awaitTime" % i, stage.get("awaitTime", 0), *rng["awaitTime_s"])
        _check_range("data[%d].flow" % i, stage.get("flow", 0), *rng["flow"])
        _check_range(
            "data[%d].pressureFlowPriority" % i,
            stage.get("pressureFlowPriority", 0),
            *rng["pressureFlowPriority"],
        )
        if mode == "1":
            _check_range("data[%d].bar" % i, stage.get("bar", 0), *rng["bar"])


def _check_brew_target(curve: dict) -> None:
    """The active brew target must not be zero.

    ``callswitch`` picks which axis is live: 1 is brew-by-weight, so header
    offset 5 (``weight``, grams) carries the target and offset 4 is hard-zeroed;
    0 is brew-by-volume, and the two swap. Whichever one is live, a zero there
    is refused.

    **Why this is not merely a range tightening.** A profile written with a zero
    target is accepted by the machine -- every register write echoes a normal
    Modbus response -- and then coil 150 does nothing at all. The pumps never
    trigger, no exception comes back, and there is nothing on the wire to say
    what went wrong. It looks exactly like a client that failed to send the
    start command.

    Reported by a third-party client that hit it on real hardware while trying
    to run an open-ended shot by leaving the target unset (the zero-target header question and the prior-art review). Their evidence does not distinguish "only the active axis must be
    non-zero" from something stranger, but it does not need to: an encoder whose
    valid range includes a value that kills the brew is wrong either way.

    For a genuinely open-ended shot, pass a deliberately high ceiling and stop
    the shot some other way -- the scale, or the user. The target then
    acts as a backstop rather than the operative stop condition.
    """
    callswitch = _as_int(curve.get("callswitch"))
    if callswitch == 1:
        name, value = "weight", _as_int(curve.get("weight", 0))
    else:
        name, value = "water", _as_int(curve.get("water", 0))
    if value <= 0:
        raise CurveEncodingError(
            "%s is the active brew target (callswitch=%d) and must be greater "
            "than 0; the machine accepts a zero target and then silently "
            "refuses to start the shot" % (name, callswitch)
        )


def _slot_base(curve: dict, layout: dict) -> int:
    return layout["slots"]["base_by_key_num"][str(_as_int(curve["keyNum"]))]


def _header_registers(curve: dict) -> list:
    """Per-stage register layout."""
    callswitch = _as_int(curve.get("callswitch"))
    mode = _as_int(curve.get("mode"))
    direct = _as_int(curve.get("direct"))
    changeswitch = _as_int(curve.get("changeswitch"))
    return [
        0 if callswitch == 1 else 1,
        1 if mode == 1 else 0,
        0 if direct == 1 else 1,
        1 if changeswitch == 1 else 0,
        _as_int(curve.get("water")) if callswitch == 0 else 0,
        0 if callswitch == 0 else _as_int(curve.get("weight")),
        _as_int(curve.get("auto_link_open")),
    ]


def _stage_registers(curve: dict, stage: dict, is_last: bool) -> list:
    """Mode-2 stage layout. Note mode 2 yields FIVE registers, not six."""
    mode = _as_int(curve.get("mode"))
    changeswitch = _as_int(curve.get("changeswitch"))
    pfp = _as_int(_unwrap(stage.get("pressureFlowPriority")))

    regs = [_as_int(_unwrap(stage.get("time")))]

    if mode == 1:
        regs.append(0 if pfp == 1 else _scaled(stage.get("bar"), 10))

    if changeswitch == 1:
        regs.append(0 if pfp == 0 else _scaled(stage.get("flow"), 10))
    else:
        regs.append(_scaled(curve.get("flow"), 10))

    if is_last:
        regs.extend([0, 1])
    else:
        regs.extend([_as_int(_unwrap(stage.get("awaitTime"))), 0])

    regs.append(pfp if mode == 1 else 0)
    return regs


def encode_slot_recipe(curve: dict, layout: dict | None = None) -> list:
    """Encode a mode "1"/"2" recipe into the ordered list of Modbus write ops."""
    layout = layout or load_layout()
    _validate_slot_curve(curve, layout)

    base = _slot_base(curve, layout)
    k = _as_int(curve["keyNum"]) - 1
    stage_spec = layout["blocks"]["stage"]
    declared = stage_spec["count"]
    ops = []

    header = _header_registers(curve)
    _check_registers(header, layout)
    ops.append({"fc": "10", "address": base, "quantity": len(header), "registers": header})

    body_addr = base + stage_spec["offset"]
    direct = _as_int(curve.get("direct"))
    stages = _stages(curve)

    if direct == 1:
        regs = [0, 0, _scaled(curve.get("flow"), 10), 0, 1]
        _check_registers(regs, layout)
        ops.append({"fc": "10", "address": body_addr, "quantity": len(regs), "registers": regs})
    elif not stages:
        regs = list(layout["blocks"]["empty"]["registers"])
        ops.append({"fc": "10", "address": body_addr, "quantity": len(regs), "registers": regs})
    else:
        addr = body_addr
        for i, stage in enumerate(stages):
            regs = _stage_registers(curve, stage, is_last=(i == len(stages) - 1))
            _check_registers(regs, layout)
            # `quantity` is hardcoded to 6 by both implementations even in mode
            # 2, where only 5 registers are supplied. Reproduced verbatim; see
            # blocks.stage.mode_2_quantity_anomaly in the layout spec.
            ops.append({"fc": "10", "address": addr, "quantity": declared, "registers": regs})
            addr += stage_spec["stride"]

    ops.append({"fc": "06", "address": 87 + k, "value": _as_int(curve.get("real_mode", 2))})
    return ops


def decode_slot_recipe(ops: list, layout: dict | None = None) -> dict:
    """Inverse of :func:`encode_slot_recipe` for every field the encoding preserves."""
    layout = layout or load_layout()
    slot_bases = {int(v): int(k) for k, v in layout["slots"]["base_by_key_num"].items()}
    stage_spec = layout["blocks"]["stage"]

    header_op = next(
        (op for op in ops if op["fc"] == "10" and op["address"] in slot_bases), None
    )
    if header_op is None:
        raise CurveEncodingError("no slot-base FC10 header write found")

    base = header_op["address"]
    key_num = slot_bases[base]
    h = header_op["registers"]
    if len(h) != layout["blocks"]["header"]["count"]:
        raise CurveEncodingError(
            "header block has %d registers, expected %d"
            % (len(h), layout["blocks"]["header"]["count"])
        )

    callswitch = "1" if h[0] == 0 else "0"
    mode = "1" if h[1] == 1 else "2"
    direct = "1" if h[2] == 0 else "0"
    changeswitch = "1" if h[3] == 1 else "0"

    curve = {
        "mode": mode,
        "keyNum": key_num,
        "callswitch": callswitch,
        "changeswitch": changeswitch,
        "direct": direct,
        "water": h[4],
        "weight": h[5],
        "auto_link_open": h[6],
        "data": [],
    }

    k = key_num - 1
    for op in ops:
        if op["fc"] == "06" and op["address"] == 87 + k:
            curve["real_mode"] = op["value"]

    body_addr = base + stage_spec["offset"]
    capacity = layout["slots"]["capacity_registers"]
    body_ops = sorted(
        (op for op in ops
         if op["fc"] == "10" and body_addr <= op["address"] < base + capacity),
        key=lambda o: o["address"],
    )

    if direct == "1":
        if body_ops:
            curve["flow"] = body_ops[0]["registers"][2] / 10.0
        return curve

    if len(body_ops) == 1 and body_ops[0]["registers"] == list(
        layout["blocks"]["empty"]["registers"]
    ):
        return curve  # empty-data placeholder

    expected = stage_spec["count"] if mode == "1" else stage_spec["count_mode_2"]
    curve_flow = None
    for i, op in enumerate(body_ops):
        regs = op["registers"]
        if len(regs) != expected:
            raise CurveEncodingError(
                "stage block at %d has %d registers, expected %d for mode %s"
                % (op["address"], len(regs), expected, mode)
            )
        is_last = i == len(body_ops) - 1
        stage = {"time": regs[0]}
        if mode == "1":
            pfp = regs[5]
            stage["pressureFlowPriority"] = pfp
            stage["bar"] = 0.0 if pfp == 1 else regs[1] / 10.0
            flow_reg = regs[2]
        else:
            # Mode 2 never persists pressureFlowPriority (the last register is
            # hard-zeroed), so a suppressed flow is indistinguishable from 0.0.
            pfp = None
            stage["pressureFlowPriority_unrecoverable"] = True
            flow_reg = regs[1]
        if changeswitch == "1":
            stage["flow"] = 0.0 if pfp == 0 else flow_reg / 10.0
        else:
            curve_flow = flow_reg / 10.0
            stage["flow"] = 0.0
        stage["awaitTime"] = 0 if is_last else regs[-3]
        curve["data"].append(stage)

    if curve_flow is not None:
        curve["flow"] = curve_flow
    return curve


# --------------------------------------------------------------------------- #
# reading a slot back off the machine
# --------------------------------------------------------------------------- #
#
# `decode_slot_recipe` consumes the app's own *write plan* -- one FC10 op per
# stage, each already sliced to the right width. A slot read back off the
# machine with FC03 is not that shape: it is one flat run of registers, and the
# stage records sit inside it non-contiguously, 6 written registers in every 9,
# with 3 reserved ones between them that nothing ever writes.
#
# Feeding contiguous 6-register slices to `decode_slot_recipe` therefore
# *almost* works, which is the dangerous part: stage 0 lands correctly, so the
# times look plausible while bar and flow silently shift one column per stage.
# That is what a hardware capture hit. The fix is to re-window the block into the op shape
# the decoder already understands, and then reuse it -- rather than writing a
# second decoder that could disagree with the first about the lossy fields.


def slot_block_to_ops(registers, key_num, layout=None) -> list:
    """Re-window a contiguous FC03 block read at a slot base into write ops.

    ``registers`` is the block as read, starting at the slot base;
    ``key_num`` (1..4) says which slot it came from, since the base address is
    not recoverable from the payload.

    The stage walk is terminated by the **end marker**, not by running out of
    registers: every slot is 167 registers wide however few stages it holds, so
    the tail is padding, and the marker is the only thing that says where the
    recipe stops. It lives at the third-from-last written register of each
    record -- offset 4 in mode 1's six, offset 3 in mode 2's five.
    """
    layout = layout or load_layout()
    slot = layout["slots"]
    stage_spec = layout["blocks"]["stage"]
    header_count = layout["blocks"]["header"]["count"]
    offset, stride = stage_spec["offset"], stage_spec["stride"]
    declared = stage_spec["count"]

    base = slot["base_by_key_num"].get(str(_as_int(key_num)))
    if base is None:
        raise CurveEncodingError("keyNum must be 1..4, got %r" % (key_num,))

    registers = [_as_int(r) for r in registers]
    minimum = offset + stage_spec["count_mode_2"]
    if len(registers) < minimum:
        raise CurveEncodingError(
            "block has %d registers; need at least %d to hold a header and one "
            "stage record" % (len(registers), minimum)
        )
    if not any(registers):
        raise EmptySlotError(
            "slot %d (base %d) reads all zero across %d registers -- it holds no "
            "recipe" % (_as_int(key_num), base, len(registers))
        )

    header = registers[:header_count]
    ops = [
        {"fc": "10", "address": base, "quantity": header_count, "registers": header}
    ]

    mode = "1" if header[1] == 1 else "2"
    count = declared if mode == "1" else stage_spec["count_mode_2"]
    # 直萃 replaces the whole stage list with one 5-register record, so there is
    # no end marker to walk to and no stride to follow.
    if header[2] == 0:
        body = registers[offset : offset + 5]
        ops.append({"fc": "10", "address": base + offset, "quantity": 5, "registers": body})
        return ops

    end_index = count - 2
    for i in range(max_stages(layout)):
        low = offset + stride * i
        window = registers[low : low + count]
        if len(window) < count:
            raise CurveEncodingError(
                "stage %d runs past the end of the block (%d registers); the "
                "recipe's end marker was never reached" % (i, len(registers))
            )
        ops.append(
            {"fc": "10", "address": base + low, "quantity": declared, "registers": window}
        )
        if window[end_index] == 1:
            return ops

    raise CurveEncodingError(
        "no end marker in any of the %d stage records -- this block is not a "
        "recipe, or its layout is not the one we decoded" % max_stages(layout)
    )


def decode_slot_from_block(registers, key_num, layout=None) -> dict:
    """Decode a slot recipe from a block read back off the machine with FC03.

    The inverse of :func:`encode_slot_recipe` for a *read*, where
    :func:`decode_slot_recipe` is the inverse for a *write plan*. Both end in the
    same decoder, so the two cannot disagree about how the lossy fields are
    reported.

    Raises :class:`EmptySlotError` when the slot has never been written.

    **``real_mode`` is not recoverable from a block read.** It lives in register
    ``87 + k``, outside the slot entirely, so the returned dict omits it rather
    than guessing. Read register 87+k separately if you need it.

    Ground truth: slot 2 of a production Lita -- and the resulting
    1.0 / 8.0 / 6.0 bar stage plateaus were then confirmed against the pressure
    telemetry of a blind-basket shot of that same profile. See
    ``a research note that is not in the public release`` §3 and §3c.
    """
    layout = layout or load_layout()
    return decode_slot_recipe(slot_block_to_ops(registers, key_num, layout), layout)


# --------------------------------------------------------------------------- #
# free curve (mode "3")
# --------------------------------------------------------------------------- #


def pad_points(points: list, layout: dict | None = None) -> list:
    """Mirror of BleMakeService.ensureDataLength (the official app's `BleMakeService`).

    Repeats the last point until the list holds exactly ``point_count`` entries,
    with ``time`` and ``rflow`` forced to 0 on every padded copy. The JS build
    has no equivalent -- it assumes the caller already supplied 128 points.
    """
    layout = layout or load_layout()
    target = layout["free_slot"]["point_count"]
    points = [dict(p) for p in points]
    if len(points) >= target:
        return points
    if not points:
        raise CurveEncodingError("free curve has no points to pad from")
    template = dict(points[-1])
    template["time"] = 0
    template["rflow"] = 0
    while len(points) < target:
        points.append(dict(template))
    return points


def _free_block_addresses(layout: dict) -> list:
    """addr += num each block, reset to 1500 before block 7."""
    free = layout["free_slot"]
    addresses = []
    addr = free["base"]
    for j in range(1, free["block_count"] + 1):
        if j == 7:
            addr = free["block_7_override_address"]
        addresses.append(addr)
        addr += free["num"]
    return addresses


def encode_free_curve(curve: dict, layout: dict | None = None) -> list:
    """Encode a mode "3" free curve: 8 column-major FC10 blocks plus the trailer."""
    layout = layout or load_layout()
    if _as_str(curve.get("mode"), "3") != "3":
        raise CurveEncodingError("free encoder requires mode '3'")
    rng = layout["ranges"]
    free = layout["free_slot"]

    points = curve.get("points") or curve.get("data") or []
    if not points:
        raise CurveEncodingError("free curve has no points")
    if len(points) > free["point_count"]:
        raise CurveEncodingError(
            "free curve has %d points; the slot holds %d"
            % (len(points), free["point_count"])
        )
    for i, point in enumerate(points):
        _check_range("points[%d].bar" % i, point.get("bar", 0), *rng["bar"])
        _check_range("points[%d].flow" % i, point.get("flow", 0), *rng["flow"])

    key_num = _as_int(curve.get("keyNum", 1))
    _check_range("keyNum", key_num, *rng["keyNum"])
    k = key_num - 1

    points = pad_points(points, layout)
    addresses = _free_block_addresses(layout)

    ops = []
    for column in free["columns"]:
        lo, hi = column["point_range"]
        regs = [
            _scaled(points[i].get(column["field"]), column["scale"])
            for i in range(lo, min(hi + 1, len(points)))
        ]
        _check_registers(regs, layout)
        ops.append(
            {
                "fc": "10",
                "address": addresses[column["block"] - 1],
                "quantity": free["num"],
                "registers": regs,
            }
        )

    callswitch = _as_int(curve.get("callswitch"))
    start_v = 0 if callswitch == 1 else 1
    real_mode = _as_int(curve.get("real_mode", 4))
    target = _as_int(curve.get("weight")) if callswitch == 1 else _as_int(curve.get("water"))
    _check_range("real_mode", real_mode, *rng["real_mode"])
    _check_range("free target value", target, 0, rng["weight_g"][1])
    _check_brew_target(curve)

    ops.append({"fc": "10", "address": 79, "quantity": 1, "registers": [start_v]})
    ops.append({"fc": "10", "address": 87, "quantity": 1, "registers": [real_mode]})
    ops.append({"fc": "06", "address": 362 + k, "value": _as_int(curve.get("flow_priority"))})
    ops.append({"fc": "06", "address": 358 + k, "value": target})
    ops.append({"fc": "06", "address": 366 + k, "value": _as_int(curve.get("auto_link_open"))})
    # ble_action_js: coil ON then OFF -- a pulse, two frames.
    ops.append({"fc": "05", "address": 158 + k, "value": True})
    ops.append({"fc": "05", "address": 158 + k, "value": False})
    return ops


def decode_free_curve(ops: list, layout: dict | None = None) -> dict:
    """Inverse of :func:`encode_free_curve`; returns the padded 128-point series."""
    layout = layout or load_layout()
    free = layout["free_slot"]
    addresses = _free_block_addresses(layout)
    width = free["num"]

    points = [
        {"bar": 0.0, "flow": 0.0, "rflow": 0, "weight": 0}
        for _ in range(free["point_count"])
    ]
    seen = 0
    for column in free["columns"]:
        addr = addresses[column["block"] - 1]
        block = next(
            (op for op in ops
             if op["fc"] == "10" and op["address"] == addr and len(op["registers"]) == width),
            None,
        )
        if block is None:
            continue
        seen += 1
        lo, _hi = column["point_range"]
        for offset, reg in enumerate(block["registers"]):
            points[lo + offset][column["field"]] = (
                reg / column["scale"] if column["scale"] != 1 else reg
            )
    if seen == 0:
        raise CurveEncodingError("no free-curve column blocks found")

    curve = {"mode": "3", "points": points}
    for op in ops:
        if op["fc"] == "10" and op["address"] == 79:
            curve["callswitch"] = "1" if op["registers"][0] == 0 else "0"
        elif op["fc"] == "10" and op["address"] == 87:
            curve["real_mode"] = op["registers"][0]
        elif op["fc"] == "05":
            curve["keyNum"] = op["address"] - 158 + 1
    k = curve.get("keyNum", 1) - 1
    for op in ops:
        if op["fc"] != "06":
            continue
        if op["address"] == 362 + k:
            curve["flow_priority"] = op["value"]
        elif op["address"] == 366 + k:
            curve["auto_link_open"] = op["value"]
        elif op["address"] == 358 + k:
            if curve.get("callswitch") == "1":
                curve["weight"] = op["value"]
            else:
                curve["water"] = op["value"]
    return curve


# --------------------------------------------------------------------------- #
# dispatch
# --------------------------------------------------------------------------- #


def encode(curve: dict, layout: dict | None = None) -> list:
    """Encode any supported curve; dispatches on ``mode``."""
    layout = layout or load_layout()
    mode = _as_str(curve.get("mode"))
    if mode == "3":
        return encode_free_curve(curve, layout)
    if mode in ("1", "2"):
        return encode_slot_recipe(curve, layout)
    raise CurveEncodingError("unsupported mode %r (expected '1', '2' or '3')" % mode)


def decode(ops: list, layout: dict | None = None) -> dict:
    """Decode a list of write ops back into a curve dict."""
    layout = layout or load_layout()
    free_addresses = set(_free_block_addresses(layout))
    if any(op["fc"] == "10" and op["address"] in free_addresses for op in ops):
        return decode_free_curve(ops, layout)
    return decode_slot_recipe(ops, layout)


if __name__ == "__main__":  # pragma: no cover - convenience CLI
    _layout = load_layout()
    for example in _layout["examples"]:
        print("--", example["name"])
        for _op in encode(example["curve"], _layout):
            shown = dict(_op)
            if len(shown.get("registers", [])) > 8:
                shown["registers"] = shown["registers"][:8] + ["...(%d)" % len(_op["registers"])]
            print("  ", json.dumps(shown, sort_keys=True))
