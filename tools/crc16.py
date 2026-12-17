"""CRC-16/MODBUS and Lita frame helpers (Python 3, stdlib only).

The Wendougee Lita tunnels Modbus RTU over BLE. The official app builds the frame as an ASCII-hex *string*, appends the
CRC, then converts to bytes -- so everything here works on hex strings as
well as bytes.

CRC-16/MODBUS: width=16, poly=0xA001 (reflected 0x8005), init=0xFFFF,
refin/refout=true, xorout=0x0000. The two CRC bytes are appended
**little-endian** (low byte first), which is the standard Modbus RTU wire
order.

The machine also speaks a second, non-Modbus frame family used for the
linked peripherals / wifi / IoT side channel:

    FF 55 <standing:2> <cmd:1> <len:2> <value:len> <sum:1>

whose trailing byte is a plain 8-bit sum of every byte from the 0x55
onwards (the leading 0xFF is *not* summed). `sum8` / `ff55_frame` cover
that one.

Reference: the official app's frame builder (`calculateCrc16Modbus`,
           `makeCommand`, `upplowByte`, `CRC.ToModbusCRC16`,
           `assemblyHexCommon`, `getCrcSum`).
"""

from __future__ import annotations

__all__ = [
    "crc16_modbus",
    "crc16_modbus_bytes",
    "append_crc",
    "check_frame",
    "split_frame",
    "upplow_byte",
    "make_command",
    "sum8",
    "ff55_frame",
    "check_ff55_frame",
]


def _to_bytes(data) -> bytes:
    """Accept bytes/bytearray or an ASCII-hex string (spaces allowed)."""
    if isinstance(data, (bytes, bytearray, memoryview)):
        return bytes(data)
    if isinstance(data, str):
        compact = "".join(data.split())
        if len(compact) % 2:
            raise ValueError(f"hex string has odd length: {len(compact)}")
        return bytes.fromhex(compact)
    raise TypeError(f"expected bytes or hex str, got {type(data).__name__}")


def crc16_modbus(data) -> int:
    """Return the CRC-16/MODBUS of `data` as an int (0..0xFFFF)."""
    crc = 0xFFFF
    for byte in _to_bytes(data):
        crc ^= byte
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ 0xA001
            else:
                crc >>= 1
    return crc & 0xFFFF


def crc16_modbus_bytes(data) -> bytes:
    """CRC-16/MODBUS as the 2 bytes that go on the wire (little-endian)."""
    crc = crc16_modbus(data)
    return bytes((crc & 0xFF, (crc >> 8) & 0xFF))


def append_crc(payload) -> str:
    """Return the full uppercase hex frame: payload + little-endian CRC."""
    body = _to_bytes(payload)
    return (body + crc16_modbus_bytes(body)).hex().upper()


def check_frame(frame) -> bool:
    """True if `frame` (payload + trailing CRC) validates.

    Running the CRC over the whole frame including its own CRC yields 0 for
    a good frame -- the standard Modbus residue check.
    """
    raw = _to_bytes(frame)
    if len(raw) < 3:
        return False
    return crc16_modbus(raw) == 0


def split_frame(frame):
    """Split a frame into (payload_bytes, crc_int_as_transmitted_LE)."""
    raw = _to_bytes(frame)
    if len(raw) < 3:
        raise ValueError("frame too short to contain a CRC")
    return raw[:-2], raw[-2] | (raw[-1] << 8)


def upplow_byte(value: int) -> str:
    """16-bit value -> 4 uppercase hex chars, high byte first.

    Mirrors `ModbusCommand.upplowByte` / the JS `upplowByte`.
    """
    if not 0 <= value <= 0xFFFF:
        raise ValueError(f"value out of 16-bit range: {value}")
    return f"{value:04X}"


def make_command(function_code: str, address: int, value=None,
                 quantity: int = None, data=None, slave: int = 0x01) -> str:
    """Build a Lita Modbus frame the way the app's `makeCommand` does.

    * fc "01"/"03": slave fc addrHi addrLo qtyHi qtyLo
    * fc "05":      slave fc addrHi addrLo valHi valLo  (value FF00 / 0000)
    * fc "06":      slave fc addrHi addrLo valHi valLo
    * fc "10":      slave fc addrHi addrLo qtyHi qtyLo byteCount data...
    """
    fc = function_code.upper()
    body = f"{slave:02X}{fc}{upplow_byte(address)}"
    if fc in ("01", "03"):
        if quantity is None:
            raise ValueError(f"fc {fc} needs a quantity")
        body += upplow_byte(quantity)
    elif fc in ("05", "06"):
        if value is None:
            raise ValueError(f"fc {fc} needs a value")
        body += value if isinstance(value, str) else upplow_byte(value)
    elif fc == "10":
        regs = list(data or [])
        qty = quantity if quantity is not None else len(regs)
        if qty != len(regs):
            raise ValueError(f"quantity {qty} != {len(regs)} data registers")
        body += upplow_byte(qty) + f"{qty * 2:02X}"
        body += "".join(upplow_byte(r) for r in regs)
    else:
        raise ValueError(f"unsupported function code: {function_code!r}")
    return append_crc(body)


# --- FF55 side-channel family (linked grinder / scale / wifi / IoT) --------

def sum8(data) -> int:
    """8-bit additive checksum, as used by the FF55 frame family."""
    return sum(_to_bytes(data)) & 0xFF


def ff55_frame(cmd: str, value_hex: str = "", standing: str = "FFFF") -> str:
    """Build an FF55 frame: FF 55 <standing> <cmd> <len> <value> <sum>."""
    value_hex = "".join(value_hex.split()).upper()
    if len(value_hex) % 2:
        value_hex = "0" + value_hex
    body = f"55{standing.upper()}{cmd.upper()}{upplow_byte(len(value_hex) // 2)}{value_hex}"
    return f"FF{body}{sum8(body):02X}"


def check_ff55_frame(frame) -> bool:
    """True if an FF55 frame's trailing 8-bit sum checks out."""
    raw = _to_bytes(frame)
    if len(raw) < 7 or raw[0] != 0xFF or raw[1] != 0x55:
        return False
    return sum8(raw[1:-1]) == raw[-1]
