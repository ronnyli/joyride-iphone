# ESP32 firmware reference

## Board compatibility

The [setup guide](README.md) targets the Waveshare ESP32-S3-Touch-LCD-1.28. It is the board tested with the iPhone.

The standard [Seeed Studio XIAO ESP32-S3](https://wiki.seeedstudio.com/xiao_esp32s3_getting_started/) is much smaller and cheaper. It has Bluetooth LE and 8 MB of flash, but our firmware has not been tested on it and needs a port. Do not use the Waveshare 16 MB partition layout on it. A temporary build for `esp32:esp32:XIAO_ESP32S3` compiled with the display and touch code removed. This checkout does not include that port. Pairing, pointer movement, typing, and USB power from an iPhone still need hardware tests.

For a port, preserve the HID reports and command service in [the sketch](joyride-hands/joyride-hands.ino). Isolate the board-specific [display and touch code](joyride-hands/face.h), including the display task, connection callbacks, and serial diagnostics. Verify both Bluetooth services using the [pairing checks](README.md#pair-your-iphone).

## Versions and board settings

Verified with these exact versions.

| Tool / library | Version |
| --- | --- |
| Arduino CLI | **1.6.0** |
| Arduino-ESP32 core | **3.3.12** |
| NimBLE-Arduino | **2.5.2** |
| ArduinoJson | **7.4.3** |
| Adafruit GC9A01A | **1.2.0** |
| Adafruit BusIO | **1.17.4** |
| Adafruit GFX Library | **1.13.0** |

The board settings come from [`FQBN.txt`](FQBN.txt).

```
esp32:esp32:esp32s3:USBMode=hwcdc,CDCOnBoot=default,FlashSize=16M,PartitionScheme=app3M_fat9M_16MB,PSRAM=disabled
```

`CDCOnBoot=default` matters because this board's USB-C port is a UART bridge, not native USB. With `cdc` the console is silent while the sketch runs. `PSRAM=disabled` (or `enabled`, QSPI) matches the board's quad PSRAM. `PSRAM=opi` is unstable here.

## What the upload touches

Arduino-ESP32's `platform.txt` line 348 writes four regions: the bootloader, the partition table, `boot_app0` and the application. It does not erase the whole chip. The Bluetooth pairing data lives in NVS, which is left alone as long as the FQBN above is used unchanged.

The sketch keeps the board's factory Bluetooth address on purpose. A generated address can change after a reboot and leave the phone reconnecting to an old identity. Keep `JOYRIDE_CLEAR_BONDS=0` for normal builds. A reset build clears the key and bonds on every boot.

## Lower-power build (optional)

The ESP-IDF build adds Bluetooth modem sleep and light sleep. It needs ESP-IDF v5.5.5 installed for esp32s3 with submodules, plus `git`, `cmake` and `ninja`. Source ESP-IDF's `export.sh` in the shell first so `IDF_PATH` is set.

```sh
export ARDUINO_DIRECTORIES_USER="$HOME/.arduino-joyride"   # parent of libraries/
ios/firmware/low-power/build.sh
```

Two variables are yours to override. `JOYRIDE_ARDUINO_CORE` points at the Arduino-ESP32 3.3.12 core if it is not in the standard location, and `JOYRIDE_BUILD_DIR` moves the build output out of the repository. The script sets `JOYRIDE_IDF_COMPONENTS` itself and fetches a pinned `esp-nimble-cpp` checkout into the build directory.

The script builds and prints the application image path. It does not flash. If you write that image to `0x10000` yourself, do it only on the 16 MB board with the `app3M_fat9M_16MB` partition table and the bootloader it already has, and compare the partition binary with your original build first.

## Provisioning

The board and the app share one random key, written once by `ios/firmware/provision.py` over USB and the iPhone developer data transfer. The script launches Joyride to import it, and the app stores it in its own Keychain item.

- The setup script never prints or logs the key, and the board never displays it.
- An unprovisioned board offers setup only for three minutes after power-on, and advertises no Bluetooth service before it is provisioned.
- The first phone to prove it holds the shared key is saved as the owner. That phone reconnects on its own afterwards, including with the display dark.
- `Ready` in the app means an authenticated channel exists. The pointer is a separate check, in AssistiveTouch.

**Why three minutes?** An unconfigured board only listens for a setup key over USB for a short time in case you leave it plugged into a computer. Restarting the board reopens USB setup until the key is saved. Bluetooth pairing has no deadline.

The script needs Python 3 with `pyserial` in a virtual environment, the board on USB, and the iPhone unlocked with Joyride installed.

## Status over serial (read-only)

After provisioning, the USB console at 115200 baud only reports status. Opening a monitor may reset the board. Close it before testing a call.

```sh
arduino-cli monitor -p "$PORT" --config baudrate=115200
```

Look for `connected 1`, `pointer 1` and `verified 1`. A connected board with `verified 0` has no authenticated app session. Check setup and Bluetooth permission. `active 1` means Joyride has enabled input during a call. After End, check for `active 0`.

## Verify the control channel

The app and board derive a session key with HKDF-SHA256 using fresh challenges from both peers. AES-GCM authenticates commands, acknowledgements and hold events. Each direction has its own nonce sequence. The app stores its enrollment key in a device-only Keychain item. The board uses NVS. Keep the board under your control because this build does not enable flash encryption or secure boot.

On a Mac with Mbed TLS 3, set `MBEDTLS_INCLUDE` to its include directory and `MBEDCRYPTO_LIB` to the host build of `libmbedcrypto.a`. Run `python3 ios/firmware/test/check-channel.py` from the repository root. The [test](test/check-channel.py) uses the app’s Swift encoder and the firmware’s command callback with a simulated Bluetooth connection, clock and keyboard. Check that USB setup expires after three minutes, a first phone can authenticate a simulated day later, and cancellation releases the first key and sends no more. The [test vectors](test/secure_link_test.cpp) also run in [HandsInputTests.swift](../tests/HandsInputTests.swift).

## Reset and recovery

Reset only to replace the phone or recover from a lost key. Run the following in the same shell you used to flash the board.

```sh
FQBN="$(cat ios/firmware/FQBN.txt)"
RESET="$(mktemp -d)"
arduino-cli compile --fqbn "$FQBN" --build-path "$RESET" \
  --build-property "compiler.cpp.extra_flags=-DJOYRIDE_CLEAR_BONDS=1" ios/firmware/joyride-hands
arduino-cli upload --verify --fqbn "$FQBN" --build-path "$RESET" -p "$PORT" ios/firmware/joyride-hands
```

Wait for `Restore normal firmware to enroll` on the serial console. The reset has cleared the board’s key and bonds. Then flash the standard firmware again, with no extra flags, and repeat provisioning and pairing. A reset build kept on the board would wipe the key on every boot, so always reflash the standard one.

## Keyboard shortcuts with `editor_key`

Skydive sends built-in keyboard commands. For example, when it asks to select all, the [Joyride kernel](../../kernel/runtime/skydive/commands.mjs) translates `computer.hotkey` with `select_all` into `ctrl+a`. The [iPhone app](../Joyride/Hands/HandsInput.swift) sends the `editor_key` message below and the ESP32 presses **Command-A** as a Bluetooth keyboard.

`editor_key` is an internal message between the app and the board. Skydive never has to call a custom tool to use a keyboard shortcut.

```json
{"t":"editor_key","s":"ctrl+a","id":3141592}
```

The board accepts only the names in [editor_keys.h](joyride-hands/editor_keys.h). `ctrl+` in the wire format is the platform modifier, which on iOS is **Command**. `ctrl+` on an arrow is **Option**. `ctrl+Home/End` is **Command+Up/Down**.

| `s` | iOS chord | HID report |
| --- | --- | --- |
| `ctrl+a` | Command A (select all) | `08 00 04` |
| `ctrl+z` | Command Z (undo) | `08 00 1D` |
| `ctrl+shift+z` | Command Shift Z (redo) | `0A 00 1D` |
| `ctrl+c` / `ctrl+x` / `ctrl+v` | Command C / X / V | `08 00 06` / `08 00 1B` / `08 00 19` |
| `BackSpace` | delete backwards | `00 00 2A` |
| `Delete` | forward delete | `00 00 4C` |
| `Home` / `End` | start / end of line | `00 00 4A` / `00 00 4D` |
| `Left` / `Right` / `Up` / `Down` | move the cursor | `00 00 50` / `4F` / `52` / `51` |
| `shift+Left` … `shift+End` | extend the selection | `02 00 <same usage>` |
| `ctrl+Left` / `ctrl+Right` | Option ←/→, one word | `04 00 50` / `04 00 4F` |
| `ctrl+shift+Left` / `ctrl+shift+Right` | Option Shift ←/→ | `06 00 50` / `06 00 4F` |
| `ctrl+Home` / `ctrl+End` | Command ↑/↓, document edge | `08 00 52` / `08 00 51` |
| `ctrl+shift+Home` / `ctrl+shift+End` | Command Shift ↑/↓ | `0A 00 52` / `0A 00 51` |

**Down and release, always together.** One request is one balanced tap. The chord is held, then a zero report is sent 40 ms later, in the same command, before the ack. The release is attempted even when the press failed, and retried once. Keyboard reports are level-based, so a lost release is a stuck modifier.

**Rejections.** `findEditorKey()` is an exact `strcmp` over a fixed table, bounded to 24 bytes. Nothing else becomes a keystroke.

| Condition | Ack |
| --- | --- |
| In the table, reports landed | `{"t":"ack","of":"editor_key","ok":true,"id":n}` |
| A string, but not in the table | `…"ok":false,"reason":"unsupported_key"` |
| Missing, not a string, or contains a NUL | `…"ok":false,"reason":"invalid_key"` |
| This sender is not the keyboard subscriber | `…"ok":false,"reason":"keyboard_unavailable"` |
| The HID reports did not land | `…"ok":false` with no reason |

The keyboard-subscription rule is the same one `type` enforces. The command must come from the connection that subscribed to the keyboard report.

## Other commands

| Purpose | Commands |
| --- | --- |
| Taps and gestures | `tap`, `double_tap`, `long_press`, `swipe`, `drag`, `scroll` |
| Pointer control | `pointer_down`, `pointer_move`, `pointer_up`, `pointer_status` |
| Buttons and text | `button_two`, `type`, `editor_key` |
| Status | `ping` |

The app sends display updates separately over the authenticated connection. It rejects literal text containing Return or Tab and refuses edits that require a selection it cannot verify. Explicit key presses remain available.

The board refuses `editor_key` and `type` during a drag. Release the pointer before sending either command.

## Host test

Run the host tests from the repository root.

```sh
ios/firmware/test/run.sh
```

Two checks, with no board and no serial port.

1. `editor_keys_test.cpp` checks each key combination in `editor_keys.h` and verifies that the board rejects unknown names and malformed input.
2. `canonical_keys.mjs` runs the real `editorKey` decoder from [`kernel/runtime/skydive/commands.mjs`](../../kernel/runtime/skydive/commands.mjs) and asserts the set equals both this board's allowlist and the iOS client's.

## Board artwork

The board uses the same [Joy pointer](../Joyride/Assets.xcassets/JoyPointer.imageset/joy-pointer@3x.png) as the iPhone app. From the repository root on a Mac, run `swift ios/firmware/tools/PackFace.swift` after changing the asset. The [converter](tools/PackFace.swift) writes the display pixels to [character.h](joyride-hands/character.h). Use `--check` to verify the header without rewriting it.
