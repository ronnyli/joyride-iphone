# <img src="docs/icon.svg" width="40" height="40" align="absmiddle" alt=""> Joyride iOS - Skydive for iPhone

Joyride is an unofficial iOS client for OpenAI’s Skydive. Share your screen and tell Skydive what you want to do. It can open apps, tap, swipe, and type for you.

This project is a fork of [Joyride for Android](https://github.com/fundotinc/joyride) by [fun.inc](https://fun.inc/). Thanks to the Joyride team for sharing the [code](kernel/runtime/skydive/) that made this iPhone port possible.

**The iPhone version requires an external Bluetooth accessory.** Android lets Skydive control the phone through an accessibility service. On iOS, you flash an ESP32 board with Joyride’s firmware and pair it with your iPhone as a Bluetooth mouse and keyboard.

https://github.com/user-attachments/assets/10cba5c0-84a8-41f2-bf69-b9a32c338e68

## How to use Skydive on iPhone

1. [Install Joyride](ios/README.md#install-joyride) from your Mac using Xcode 27.2. You’ll need an iPhone running iOS 27 or later. Leave the phone unlocked afterwards.
2. [Flash the ESP32 board](ios/firmware/README.md) over a trusted USB cable, then run the one-time provisioning step from the same checkout. The board is inert over Bluetooth until it is provisioned. We tested the [Waveshare ESP32-S3-Touch-LCD-1.28](https://docs.waveshare.com/ESP32-S3-Touch-LCD-1.28).
   - The [Seeed Studio XIAO ESP32-S3](https://wiki.seeedstudio.com/xiao_esp32s3_getting_started/) is much smaller and cheaper. We haven’t tested it, and the firmware [needs changes](ios/firmware/REFERENCE.md#board-compatibility) to run on it.
3. [Pair the board](ios/firmware/README.md#pair-your-iphone) in AssistiveTouch, then open Joyride and allow Bluetooth access.
4. Sign in with a ChatGPT account that has access to Skydive. Keep the board powered and nearby.
5. Look for the green dot next to **Ready**, tap **Start**, allow microphone access, and choose **Share Entire Screen**.
6. Try asking Joy to do anything you would ordinarily do on your phone.
   - Don’t know what to ask? Try “Open Calculator and calculate 123 times 456.”

During a call, Joyride sends your shared screen, microphone audio, and typed messages to OpenAI. Return to Joyride and tap **End** to stop listening and sharing. iOS asks you to approve screen sharing each time.

[Record a demo](ios/USAGE.md#record-a-demo) · [Troubleshoot a call](ios/USAGE.md#troubleshooting) · [Privacy and account access](ios/USAGE.md#privacy-and-account-access)

## Develop

[Contribute to Joyride](CONTRIBUTING.md) · [Report a security issue privately](SECURITY.md)

Open `ios/Joyride.xcodeproj` in Xcode. Run the shared kernel check with Node.js 24 or later.

```sh
node ios/Scripts/preflight.mjs
```

See [how the iPhone client works](ios/PLAN.md) for build and test instructions. The [device benchmark](docs/benchmark.md) covers Android.

---

[MIT License](LICENSE). This unofficial client is independent of OpenAI. Access to [Skydive](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac) can change.
