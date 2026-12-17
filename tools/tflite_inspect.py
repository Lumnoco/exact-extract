#!/usr/bin/env python3
"""Minimal TFLite flatbuffer inspector -- prints a model's graph without TensorFlow.

Written for the AI curve-generator decode, to read the vendor's on-device curve generator
(the model file shipped with the official app) on a
machine with no TensorFlow, no ``tflite_runtime`` and no ``flatbuffers``.
Standard library only, in keeping with the rest of ``tools/``.

It walks the FlatBuffer by hand against the TFLite schema -- ``Model`` ->
``SubGraph`` -> ``Tensor`` / ``Operator`` -- resolving vtable offsets directly.
That is enough to recover tensor shapes, dtypes, operator codes, fused
activations and parameter counts, which is all a "what *is* this model" question
needs. It deliberately does **not** run inference.

Field numbers below are 0-based schema field ids, not byte offsets. Getting them
wrong is the easy mistake: a wrong id silently reads a neighbouring field and
prints plausible garbage, so each table's ids are spelled out in a comment next
to the class that reads them.

Usage::

    python3 tools/tflite_inspect.py <path-to.tflite>

See ``a research note that is not in the public release`` for what it found.
"""

from __future__ import annotations

import struct
import sys

__all__ = ["Model", "inspect", "TENSOR_TYPES", "ACTIVATIONS"]


# TensorType, from the TFLite schema.
TENSOR_TYPES = {
    0: "float32", 1: "float16", 2: "int32", 3: "uint8", 4: "int64", 5: "string",
    6: "bool", 7: "int16", 8: "complex64", 9: "int8", 10: "float64",
    11: "complex128", 12: "uint64", 13: "resource", 14: "variant", 15: "uint32",
    16: "uint16", 17: "int4", 18: "bfloat16",
}

# ActivationFunctionType -- the `fused_activation_function` on most op options.
ACTIVATIONS = {
    0: "NONE", 1: "RELU", 2: "RELU_N1_TO_1", 3: "RELU6", 4: "TANH", 5: "SIGN_BIT",
}

# BuiltinOperator, abridged to the codes we have actually met. Anything else
# prints as `OP#<n>` rather than guessing.
BUILTIN_OPS = {
    0: "ADD", 1: "AVERAGE_POOL_2D", 2: "CONCATENATION", 3: "CONV_2D",
    4: "DEPTHWISE_CONV_2D", 6: "DEQUANTIZE", 9: "FULLY_CONNECTED",
    14: "LOGISTIC", 16: "LSTM", 17: "MAX_POOL_2D", 18: "MUL", 19: "RELU",
    21: "RELU6", 22: "RESHAPE", 25: "SOFTMAX", 28: "TANH", 32: "CUSTOM",
    34: "PAD", 36: "GATHER", 39: "TRANSPOSE", 40: "MEAN", 41: "SUB", 42: "DIV",
    43: "SQUEEZE", 45: "STRIDED_SLICE", 49: "SPLIT", 53: "CAST", 55: "MAXIMUM",
    57: "MINIMUM", 65: "SLICE", 70: "EXPAND_DIMS", 74: "SUM", 77: "SHAPE",
    83: "PACK", 88: "UNPACK", 92: "SQUARE", 114: "QUANTIZE", 117: "HARD_SWISH",
    126: "BATCH_MATMUL", 150: "GELU",
}


class _Buffer:
    """Little-endian scalar reads over the raw file bytes."""

    def __init__(self, data: bytes) -> None:
        self.data = data

    def u8(self, offset): return self.data[offset]
    def i8(self, offset): return struct.unpack_from("<b", self.data, offset)[0]
    def u16(self, offset): return struct.unpack_from("<H", self.data, offset)[0]
    def u32(self, offset): return struct.unpack_from("<I", self.data, offset)[0]
    def i32(self, offset): return struct.unpack_from("<i", self.data, offset)[0]


class _Table:
    """One FlatBuffer table, addressed by 0-based schema field id.

    A table stores a signed offset back to its vtable; the vtable holds, per
    field, the offset of that field within the table (0 meaning "absent, use the
    default"). Reads of absent fields return the caller's default rather than
    raising, which is what makes optional schema fields work.
    """

    def __init__(self, buffer: _Buffer, position: int) -> None:
        self.buffer = buffer
        self.position = position
        self.vtable = position - buffer.i32(position)
        self.vtable_size = buffer.u16(self.vtable)

    def _field_offset(self, field: int) -> int:
        vtable_offset = 4 + field * 2
        if vtable_offset >= self.vtable_size:
            return 0
        return self.buffer.u16(self.vtable + vtable_offset)

    def _field(self, field: int):
        offset = self._field_offset(field)
        return self.position + offset if offset else None

    def scalar(self, field: int, kind: str = "u8", default=0):
        position = self._field(field)
        if position is None:
            return default
        return getattr(self.buffer, kind)(position)

    def table(self, field: int):
        position = self._field(field)
        if position is None:
            return None
        return _Table(self.buffer, position + self.buffer.i32(position))

    def string(self, field: int):
        position = self._field(field)
        if position is None:
            return None
        start = position + self.buffer.i32(position)
        length = self.buffer.u32(start)
        return self.buffer.data[start + 4 : start + 4 + length].decode("utf-8", "replace")

    def _vector(self, field: int):
        position = self._field(field)
        if position is None:
            return None
        start = position + self.buffer.i32(position)
        return start + 4, self.buffer.u32(start)

    def vector_length(self, field: int) -> int:
        vector = self._vector(field)
        return vector[1] if vector else 0

    def int_vector(self, field: int, kind: str = "i32", stride: int = 4):
        vector = self._vector(field)
        if vector is None:
            return []
        start, count = vector
        return [getattr(self.buffer, kind)(start + i * stride) for i in range(count)]

    def table_vector(self, field: int):
        vector = self._vector(field)
        if vector is None:
            return []
        start, count = vector
        out = []
        for i in range(count):
            element = start + i * 4
            out.append(_Table(self.buffer, element + self.buffer.i32(element)))
        return out


class Model:
    """A parsed TFLite model.

    ``Model`` field ids: 0 version, 1 operator_codes, 2 subgraphs,
    3 description, 4 buffers, 5 metadata_buffer, 6 metadata, 7 signature_defs.
    """

    def __init__(self, data: bytes) -> None:
        self.buffer = _Buffer(data)
        self.size = len(data)
        self.root = _Table(self.buffer, self.buffer.u32(0))

    @classmethod
    def load(cls, path: str) -> "Model":
        with open(path, "rb") as handle:
            return cls(handle.read())

    @property
    def version(self) -> int:
        return self.root.scalar(0, "u32")

    @property
    def description(self):
        return self.root.string(3)

    @property
    def operator_names(self):
        """``OperatorCode``: 0 deprecated_builtin_code, 1 custom_code, 3 builtin_code.

        ``builtin_code`` is the authoritative one; ``deprecated_builtin_code`` is
        a byte that only covers codes below 127 and is absent in newer files.
        """
        names = []
        for code in self.root.table_vector(1):
            custom = code.string(1)
            if custom:
                names.append(custom)
                continue
            builtin = code.scalar(3, "i32", None)
            if builtin is None:
                builtin = code.scalar(0, "u8", 0)
            names.append(BUILTIN_OPS.get(builtin, "OP#%d" % builtin))
        return names

    @property
    def buffers(self):
        """``Buffer``: field 0 is the raw data vector."""
        return self.root.table_vector(4)

    def buffer_size(self, index: int) -> int:
        buffers = self.buffers
        if index >= len(buffers):
            return 0
        return buffers[index].vector_length(0)

    @property
    def subgraphs(self):
        return self.root.table_vector(2)


def _tensor_line(model, tensors, index):
    """``Tensor``: 0 shape, 1 type, 2 buffer, 3 name, 7 shape_signature."""
    tensor = tensors[index]
    constant = model.buffer_size(tensor.scalar(2, "u32", 0))
    return "[%d] %r shape=%s signature=%s type=%s%s" % (
        index,
        tensor.string(3),
        tensor.int_vector(0),
        tensor.int_vector(7) or "-",
        TENSOR_TYPES.get(tensor.scalar(1, "u8", 0), "?"),
        "" if not constant else " const=%d bytes" % constant,
    )


def inspect(path: str, out=sys.stdout) -> None:
    model = Model.load(path)
    operator_names = model.operator_names

    print("file:        %s (%d bytes)" % (path, model.size), file=out)
    print("schema:      version %d" % model.version, file=out)
    if model.description:
        # Not always a real string -- some converters leave binary here.
        printable = "".join(c for c in model.description if c.isprintable())
        if printable.strip():
            print("description: %s" % printable, file=out)
    print("operators:   %s" % ", ".join(sorted(set(operator_names))), file=out)

    for number, subgraph in enumerate(model.subgraphs):
        # `SubGraph`: 0 tensors, 1 inputs, 2 outputs, 3 operators, 4 name.
        tensors = subgraph.table_vector(0)
        print("\n== subgraph %d (%s)" % (number, subgraph.string(4) or "unnamed"), file=out)
        print("  inputs:", file=out)
        for index in subgraph.int_vector(1):
            print("    %s" % _tensor_line(model, tensors, index), file=out)
        print("  outputs:", file=out)
        for index in subgraph.int_vector(2):
            print("    %s" % _tensor_line(model, tensors, index), file=out)

        operators = subgraph.table_vector(3)
        print("  %d operators over %d tensors:" % (len(operators), len(tensors)), file=out)

        parameters = 0
        for position, operator in enumerate(operators):
            # `Operator`: 0 opcode_index, 1 inputs, 2 outputs, 4 builtin_options.
            inputs = operator.int_vector(1)
            outputs = operator.int_vector(2)

            def shape_of(index):
                if index < 0:
                    return "none"
                shape = tensors[index].int_vector(0)
                constant = model.buffer_size(tensors[index].scalar(2, "u32", 0))
                return "%s%s" % (shape, "*" if constant else "")

            for index in inputs:
                if index >= 0 and model.buffer_size(tensors[index].scalar(2, "u32", 0)):
                    count = 1
                    for dimension in tensors[index].int_vector(0):
                        count *= dimension
                    parameters += count

            options = operator.table(4)
            activation = ACTIVATIONS.get(options.scalar(0, "u8", 0)) if options else None
            print(
                "   %3d %-20s %s -> %s%s"
                % (
                    position,
                    operator_names[operator.scalar(0, "u32", 0)],
                    " ".join(shape_of(i) for i in inputs),
                    " ".join(shape_of(i) for i in outputs),
                    "   act=%s" % activation if activation else "",
                ),
                file=out,
            )
        print("  (* = constant. %d parameters in constant inputs.)" % parameters, file=out)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: tflite_inspect.py <model.tflite>")
    inspect(sys.argv[1])
