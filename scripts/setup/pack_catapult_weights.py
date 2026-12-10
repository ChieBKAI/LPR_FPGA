"""Pack fixed-model weights by groups of 128 output channels."""
import argparse
from pathlib import Path

LANES = 128


def requantize(code, multiplier, shift):
    product = code * multiplier
    divisor = 1 << (31 - shift)
    quotient, remainder = divmod(abs(product), divisor)
    if remainder * 2 > divisor or (remainder * 2 == divisor and quotient % 2):
        quotient += 1
    return min(127, quotient) * (-1 if product < 0 else 1)


def pack(source, output):
    weights = (source / "weights_int8.mem").read_text().split()
    configs = (int(line, 16) for line in (source / "op_config.mem").read_text().split())
    groups = {}
    words = []
    input_maps = {}
    for cfg in configs:
        if (cfg >> 372) & 15 != 1:
            continue
        conv = (cfg >> 322) & 63
        channels = (cfg >> 289) & 65535
        terms = ((cfg >> 305) & 65535) * ((cfg >> 249) & 255) * ((cfg >> 241) & 255)
        offset = (cfg >> 177) & 0xffffffff
        if conv in groups or offset + channels * terms > len(weights):
            raise ValueError(f"invalid weights for convolution {conv}")
        groups[conv] = len(words)
        multiplier = (cfg >> 97) & 0x7fffffff
        shift = (cfg >> 89) & 255
        if shift >= 128:
            shift -= 256
        input_maps[conv] = [
            requantize(code if code < 128 else code - 256, multiplier, shift)
            for code in range(256)
        ]
        for first in range(0, channels, LANES):
            for term in range(terms):
                words.append("".join(
                    weights[offset + channel * terms + term] if channel < channels else "00"
                    for channel in reversed(range(first, first + LANES))
                ))
    if len(words) > 1280:
        raise ValueError(f"packed weight ROM overflow: {len(words)} words")
    (output / "weights_parallel.mem").write_text(
        "\n".join(words + ["0"] * (1280 - len(words))) + "\n"
    )
    (output / "input_requant_parallel.mem").write_text(
        "".join(
            f"{value & 255:02x}\n"
            for index in range(64)
            for value in input_maps.get(index, [0] * 256)
        )
    )
    (output / "weights_parallel_base.mem").write_text(
        "".join(f"{groups.get(index, 0):04x}\n" for index in range(64))
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    pack(args.source, args.output)
