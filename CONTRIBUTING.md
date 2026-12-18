# Contributing to Joyride for iPhone

Open your pull request against [ronnyli/joyride-iphone](https://github.com/ronnyli/joyride-iphone) on `main`. GitHub may suggest the upstream Android project when you open a PR from a fork. Check the base repository before you submit.

## Choose what to test

You can run the simulator, kernel, and firmware tests without an iPhone or an ESP32 board. See [Run the checks](ios/PLAN.md#run-the-checks) for commands.

- **iPhone app**. Open `ios/Joyride.xcodeproj`. If you change project settings, edit `ios/project.yml` and run `xcodegen generate` from `ios/`. Keep your team ID in the ignored `ios/Signing.local.xcconfig`.
- **ESP32 firmware**. Start with the [firmware guide](ios/firmware/README.md). For keyboard changes, run `ios/firmware/test/run.sh` to compare the keys the app sends with the keys the board accepts.
- **Shared kernel**. Changes in `kernel/runtime/skydive/` can affect both platforms. Run `node --test tests/*.test.mjs` and `node ios/Scripts/preflight.mjs`.

## Describe the result

Tell us what you asked Joy to do, what happened before your change, and what happens now. List the checks you ran. For screen sharing, live audio, or Bluetooth changes, include the devices you tested or say which hardware checks still need a volunteer.

Before you attach a log or recording, remove personal information, account details, device identifiers, and keys. [Report security issues privately](SECURITY.md).
