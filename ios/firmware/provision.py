"""Enroll a freshly flashed board and an installed Joyride app on a trusted Mac."""
import argparse
import hashlib
import os
from pathlib import Path
import secrets
import subprocess
from tempfile import TemporaryDirectory
import time

import serial


def wait_for(port, status, seconds):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        if port.readline().strip() == status:
            return
    raise SystemExit("Board did not confirm setup. Check power, port and enrollment status.")


def enroll(device, bundle, port):
    # No secret in command arguments, firmware images or terminal output.
    with serial.Serial(port, 115200, timeout=0.5, write_timeout=3, exclusive=True) as board:
        wait_for(board, b"Joyride awaiting setup", 12)
        key = secrets.token_bytes(32)
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "joyride-enrollment.bin"
            path.write_bytes(key)
            subprocess.run(["xcrun", "devicectl", "device", "copy", "to",
                            "--device", device, "--domain-type", "appDataContainer",
                            "--domain-identifier", bundle, "--source", str(path),
                            "--destination", "Library/Caches/" + path.name,
                            "--timeout", "30", "--quiet"], check=True)
        print("Phone transfer complete. Waiting for the board to save its key.", flush=True)
        board.reset_input_buffer()
        wait_for(board, b"Joyride awaiting setup", 3)
        payload = b"JRY2" + key
        board.write(payload + hashlib.sha256(payload).digest())
        board.flush()
        wait_for(board, b"Joyride setup complete", 6)
    print("Board provisioned. Opening Joyride to import the key.", flush=True)
    launch = subprocess.run(["xcrun", "devicectl", "device", "process", "launch", "--device", device,
                    "--terminate-existing", "--timeout", "20", bundle], capture_output=True)
    if launch.returncode:
        raise SystemExit("Provisioning succeeded. Unlock the phone and open Joyride to finish setup. "
                         "Do not provision again.")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("device", "bundle", "port"):
        parser.add_argument("--" + name, required=True)
    args = parser.parse_args()
    enroll(args.device, args.bundle, args.port)
