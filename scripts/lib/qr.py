#!/usr/bin/env python3
"""Print a compact black-on-white terminal QR code for a given URL."""
import sys


def main() -> None:
    if len(sys.argv) != 2:
        print("usage: qr.py <text>", file=sys.stderr)
        sys.exit(2)
    try:
        import qrcode
    except ImportError:
        sys.exit(3)

    qr = qrcode.QRCode(border=1, box_size=1)
    qr.add_data(sys.argv[1])
    qr.make(fit=True)
    m = qr.get_matrix()
    rows = len(m)
    # Black modules on a white background, using half-block characters to halve height.
    print("\033[47m\033[30m", end="")
    for r in range(0, rows, 2):
        for c in range(len(m[r])):
            top = m[r][c]
            bottom = m[r + 1][c] if r + 1 < rows else False
            ch = "█" if top and bottom else "▀" if top else "▄" if bottom else " "
            print(ch, end="")
        print()
    print("\033[0m", end="")


if __name__ == "__main__":
    main()
