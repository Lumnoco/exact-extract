"""Shared raw-byte fixtures for the ATT/Modbus decoder tests.

Both ``tools/test_pklg_decode.py`` and ``tools/test_btsnoop_decode.py`` build
the same ATT-PDU-in-L2CAP-in-ACL byte shapes and run them through the SAME
shared annotator (``tools/decode_att.py``). Duplicating these builders per
container would silently let the two suites drift into testing two different
things that happen to share a name -- exactly what the Android btsnoop pipeline's "one annotator
and one test corpus" is about. Only the container wrapper differs between the
two suites (``encode_pklg`` vs ``encode_btsnoop``); everything here is
container-agnostic raw bytes, built the same way regardless of which file
format it ends up wrapped in.
"""

import struct

#: The qty-22 golden vector, byte-identical to tests/vectors/telemetry-057c.json.
TELEMETRY_22 = bytes.fromhex(
    "01032C000001130000000004D203A4005A00140169000000000168"
    "000000000000000200030000001500120140039D3978"
)
CONNECTION = 0x0040
ATT_CID = 0x0004


def att_pdu(opcode, handle, value):
    return bytes([opcode]) + struct.pack("<H", handle) + bytes(value)


def acl(pdu, first=True, connection=CONNECTION, l2cap_len=None, cid=ATT_CID):
    """Wrap an ATT PDU in L2CAP + ACL. ``first=False`` makes a continuation.

    Returns the raw HCI ACL data payload -- the same bytes
    ``tools/pklg_decode.py`` stores as a ``PKT_SENT_ACL_DATA`` /
    ``PKT_RECV_ACL_DATA`` record payload, and the same bytes
    ``tools/btsnoop_decode.py`` finds after stripping the H4 packet-type byte
    from an "ACL Data" btsnoop record. One builder, two containers.
    """
    if first:
        body = struct.pack("<HH", len(pdu) if l2cap_len is None else l2cap_len, cid) + pdu
        pb = 0x02
    else:
        body = bytes(pdu)
        pb = 0x01
    return struct.pack("<HH", connection | (pb << 12), len(body)) + body
