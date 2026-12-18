# Flash, provision and pair the ESP32 board

[Install Joyride on your iPhone](../README.md#install-joyride) first. Then connect the board to a trusted Mac with a USB data cable. Run the commands below from the repository root in the same terminal session.

The tested target is the [Waveshare ESP32-S3-Touch-LCD-1.28](https://docs.waveshare.com/ESP32-S3-Touch-LCD-1.28). The [Seeed Studio XIAO ESP32-S3](https://wiki.seeedstudio.com/xiao_esp32s3_getting_started/) is much smaller and cheaper, but we have not tested it and the firmware [needs changes](REFERENCE.md#board-compatibility) to run on it.

**First setup only.** The board accepts a new key over USB for three minutes after power-on. Pairing has no time limit.

## Build and test

The commands use a dedicated Arduino library directory, so your other sketches are untouched. The host tests need Node.js and a C++ compiler.

```sh
brew install arduino-cli
export ARDUINO_DIRECTORIES_USER="$HOME/.arduino-joyride"
mkdir -p "$ARDUINO_DIRECTORIES_USER"
arduino-cli core update-index
arduino-cli core install esp32:esp32@3.3.12
arduino-cli lib install "NimBLE-Arduino@2.5.2" "ArduinoJson@7.4.3" \
  "Adafruit GC9A01A@1.2.0" "Adafruit BusIO@1.17.4" "Adafruit GFX Library@1.13.0"
SKETCH=ios/firmware/joyride-hands
FQBN="$(cat ios/firmware/FQBN.txt)"
BUILD="$(mktemp -d)"
ios/firmware/test/run.sh
arduino-cli compile --fqbn "$FQBN" --build-path "$BUILD" "$SKETCH"
```

Check that the keyboard tests pass, the kernel, app and firmware agree on the supported keys, and `$BUILD/joyride-hands.ino.bin` exists. If Arduino cannot resolve the ESP32 core, add Espressif's index, run `arduino-cli core update-index`, then repeat the install and build.

```sh
arduino-cli config add board_manager.additional_urls \
  https://espressif.github.io/arduino-esp32/package_esp32_index.json
```

[REFERENCE.md](REFERENCE.md#versions-and-board-settings) lists the pinned versions and the board settings that must not change.

## Flash

Identify the target with `arduino-cli board list` before and after connecting. The USB-to-serial bridge often appears as an unknown board, so confirm the physical model and use the port that appeared. Resolve any ambiguity before uploading.

Keep the checked-in partition layout, leave full-chip erase off, and leave `JOYRIDE_CLEAR_BONDS=0` so existing pairing data survives. See [what the upload touches](REFERENCE.md#what-the-upload-touches).

```sh
PORT=/dev/cu.usbmodem11401  # replace with the verified port
arduino-cli upload --verify --fqbn "$FQBN" --build-path "$BUILD" -p "$PORT" "$SKETCH"
```

Check that the uploader verified the image and restarted the board. Close any serial monitor before provisioning. If you’re updating a board already paired with this phone, skip to [Check it works](#check-it-works).

## Provision the board

The setup script gives the board and Joyride a shared random key. Joyride imports it into the iPhone Keychain. Bluetooth stays off until the board saves its key.

Unlock the iPhone and set these shell variables before running the script.

| Variable | Value |
| --- | --- |
| `PORT` | The USB port you used to flash the board |
| `DEVICE` | The iPhone’s **Identifier** from `xcrun devicectl list devices` |
| `BUNDLE` | The Joyride target’s bundle identifier under **Signing & Capabilities** in Xcode |

A new board accepts a key over USB for three minutes after power-on. If that window closes before setup, unplug the board and plug it back in.

```sh
VENV="$(mktemp -d)"
python3 -m venv "$VENV"
"$VENV/bin/pip" install pyserial==3.5
"$VENV/bin/python" ios/firmware/provision.py --device "$DEVICE" --port "$PORT" --bundle "$BUNDLE"
```

Look for **Board provisioned** in Terminal. The script opens Joyride. If the phone locked in the meantime, unlock it and open Joyride yourself. You don’t need to run the script again.

## Pair your iPhone

The board remembers the first phone that proves it has the shared key.

1. Turn on **Settings → Accessibility → Touch → AssistiveTouch**.
2. Under **Devices → Bluetooth Devices**, select **Joyride Hands**, the board’s Bluetooth name. Keep any existing pairing with this board.
3. Open Joyride and allow Bluetooth access if prompted. Look for a green dot next to **Ready**.

If **Ready** does not appear, unlock the phone, reopen Joyride and let it retry.

## Check it works

**Ready** confirms the app and board have verified each other. To check phone control, start a call and ask “Open Calculator and calculate 123 times 456.” Watch for Calculator to open and display **56,088**. A spoken answer alone doesn’t verify input.

### Serial diagnostics

Opening a serial monitor can restart the board. Use it outside a call. After provisioning, the USB console only reports status.

```sh
arduino-cli monitor -p "$PORT" --config baudrate=115200
```

With Joyride open and idle, look for `connected 1`, `pointer 1`, `verified 1` and `active 0`. If `verified 0` persists, check Joyride’s Bluetooth permission. If `pointer 0` persists, check AssistiveTouch.

## Updates

Updating Joyride in Xcode keeps the stored key. Reflashing the same board preserves its key and its pinned phone, so neither needs provisioning again.

Provision again only for a replacement board.

## Reset, or replace the phone

A lost key or a new phone needs a deliberate wipe.

1. Build and flash one reset image, which clears the stored key and bond. The exact command is in [reset and recovery](REFERENCE.md#reset-and-recovery).
2. Flash the standard firmware from `ios/firmware/joyride-hands` again, without the reset flag.
3. Repeat [provision the board](#provision-the-board) and [pair your iPhone](#pair-your-iphone).

Restore the standard firmware immediately. The reset build wipes the key on every boot.
