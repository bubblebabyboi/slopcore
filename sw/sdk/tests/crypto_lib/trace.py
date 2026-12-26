"""Reads the simulator's list of executed instructions (+slop_trace, format in
docs/VERIFICATION.md) of crypto_lib_test's time check. Every run of an
operation, whatever the secrets, must execute the same instructions, load and
store at the same addresses, and multiply and divide the same numbers. So no
branch, no table lookup and no slow division depends on a secret. Vector
instructions are not allowed: trap handlers could not use the library.

  python3 trace.py trace.txt
"""
import sys

MSCRATCH = "c340"  # the test writes the number of the operation here, then 0


def public_operands(insn, x):
    """The registers that decide where an instruction loads from, or how long
    it might take."""
    opcode, rs1, rs2 = insn & 0x7f, insn >> 15 & 31, insn >> 20 & 31
    if insn & 3 != 3:  # compressed: loads from [register] and from [sp]
        if insn >> 13 in (1, 2, 3, 4) and insn & 3 == 0:
            return x[8 + (insn >> 7 & 7)]
        return x[2] if insn >> 13 in (1, 2, 3) and insn & 3 == 2 else 0
    if opcode in (0x03, 0x07):
        return x[rs1]
    if opcode in (0x33, 0x3b) and insn >> 25 == 1:
        return x[rs1], x[rs2]
    return 0


first, runs, steps, operation = {}, 0, [], 0
x = [0] * 32
with open(sys.argv[1]) as trace:
    for line in trace:
        kind, _, _, pc, insn, *effects = line.split()
        if kind != "I":
            sys.exit(f"trap: {line}")
        step = [pc, public_operands(int(insn, 16), x)]
        for effect in effects:
            name, value = effect.split("=")
            if name[0] == "x":
                x[int(name[1:])] = int(value, 16)
            elif name[0] == "m":
                step.append(name)
            elif name[0] == "v" and operation:
                sys.exit(f"operation {operation}: vector instruction at {pc}")
            elif name == MSCRATCH:
                if operation:
                    runs += 1
                    want = first.setdefault(operation, steps)
                    if steps != want:
                        i = next((i for i, (a, b) in enumerate(zip(steps, want)) if a != b),
                                 min(len(steps), len(want)))
                        sys.exit(f"operation {operation} (ops[] in crypto_lib_test.c), instruction "
                                 f"{i}: {steps[i:i + 1]}, with other secrets {want[i:i + 1]}")
                operation, steps = int(value, 16), []
        if operation:
            steps.append(step)
if len(first) < 2 or runs < 2 * len(first):
    sys.exit("too few runs in the trace")
print(f"crypto_trace PASS ({len(first)} operations, {sum(map(len, first.values()))} instructions, "
      f"the same in {runs // len(first)} runs each)")
