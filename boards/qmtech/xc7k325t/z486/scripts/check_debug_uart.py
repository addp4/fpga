"""Check the debug UART in both directions on the core-board PC build.

Start this, then load the bitstream (scripts/program_jtag.tcl). It captures
the log (banner, BIOS, POST codes) and waits for "Booting from Hard Disk".
After FreeDOS has had time to reach its prompt, it types a DEBUG session
that writes "ZOK" to I/O port 402h, which the chipset copies to the debug
log. "ZOK" coming back proves that typing (RX, uart_keyboard) and the log
(TX) both work at this baud rate.

  python scripts/check_debug_uart.py [--port COM3] [--baud 1000000]
         [--boot-wait 60] [--out build/debug_uart_check.log]

Exit 0 = banner seen and ZOK echoed.
"""

import argparse
import sys
import time

import serial


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="COM3")
    ap.add_argument("--baud", type=int, default=1_000_000)
    ap.add_argument("--boot-wait", type=float, default=60.0,
                    help="seconds from 'Booting from Hard Disk' to the DOS prompt")
    ap.add_argument("--timeout", type=float, default=300.0)
    ap.add_argument("--out", default="build/debug_uart_check.log")
    args = ap.parse_args()

    log = bytearray()
    start = time.monotonic()
    booted_at = None
    typed = False

    with serial.Serial(args.port, args.baud, timeout=0.1) as port:
        port.reset_input_buffer()

        def pump() -> None:
            data = port.read(4096)
            if data:
                log.extend(data)
                with open(args.out, "wb") as f:
                    f.write(log)

        def type_line(text: str) -> None:
            # One key at a time: each becomes PS/2 make/break codes.
            for ch in text + "\r":
                port.write(ch.encode("ascii"))
                port.flush()
                t = time.monotonic()
                while time.monotonic() - t < 0.05:
                    pump()

        while time.monotonic() - start < args.timeout:
            pump()
            if booted_at is None and b"Booting from Hard Disk" in log:
                booted_at = time.monotonic()
                print(f"boot message after {booted_at - start:.1f} s")
            if booted_at and not typed and time.monotonic() - booted_at > args.boot_wait:
                type_line("")
                type_line("debug")
                time.sleep(1.0)
                for byte in ("5a", "4f", "4b"):   # Z O K
                    type_line(f"o 402 {byte}")
                type_line("q")
                typed = True
                typed_at = time.monotonic()
            if typed:
                if b"ZOK" in log:
                    break
                if time.monotonic() - typed_at > 10:
                    break

    text = log.decode("latin-1")
    banner = "z486" in text
    print(f"{len(log)} bytes captured, log in {args.out}")
    print(f"banner: {'yes' if banner else 'NO'}")
    print(f"boot message: {'yes' if booted_at else 'NO'}")
    print(f"ZOK echoed (RX + TX): {'yes' if b'ZOK' in log else 'NO'}")
    return 0 if banner and b"ZOK" in log else 1


if __name__ == "__main__":
    sys.exit(main())
