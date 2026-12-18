# Getting Started

Install Joyride and set up the ESP32 board. Then check that Joy can open another app and use it from a single spoken request.

## What you need

- A [Waveshare ESP32-S3-Touch-LCD-1.28](https://docs.waveshare.com/ESP32-S3-Touch-LCD-1.28), the board we tested, and a USB data cable.
- An iPhone running iOS 27 or later.
- A Mac with Xcode 27.2 and [Homebrew](https://brew.sh/).
- An Apple Account and a ChatGPT account with access to [Skydive](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac). You don’t need an API key.

**Can I use a different board?** The [Seeed Studio XIAO ESP32-S3](https://wiki.seeedstudio.com/xiao_esp32s3_getting_started/) is much smaller and cheaper. We haven’t tested it yet. The [firmware needs changes](firmware/REFERENCE.md#board-compatibility) for its smaller flash and lack of a touchscreen.

## Install Joyride

Download the [repository](../) on your Mac and unzip it. Keep the **ios** and **kernel** folders together.

1. Open **ios → Joyride.xcodeproj**. Give Xcode time to download the project’s dependencies.
2. In **Xcode → Settings → Accounts**, add your Apple Account. A free account works. Xcode calls it your **Personal Team**.
3. In the left sidebar, click the blue **Joyride** project. Under **Targets**, select **Joyride → Signing & Capabilities**. Leave **Automatically manage signing** on and choose your team.
4. Give the app a unique **Bundle Identifier**. Repeat the signing step for **JoyrideTests**. For example, replace `yourname` in both rows.

   | Target | Example bundle identifier |
   | --- | --- |
   | Joyride | `com.yourname.joyride` |
   | JoyrideTests | `com.yourname.joyride.tests` |

5. Connect your iPhone to the Mac by USB. Unlock it and tap **Trust** if asked.
6. In the Xcode toolbar, choose **Joyride** and your iPhone. Click **Run** ▶. If Xcode asks for [Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device), turn it on under **Settings → Privacy & Security** on the iPhone, restart, confirm, and click **Run** again.

When Joyride opens, allow Bluetooth access. You’ll see **Set up the board on your Mac** until you provision it.

> Using a free Apple Account? [Apple’s Personal Team profiles](https://developer.apple.com/help/account/basics/about-your-developer-account/) expire seven days after issuance. If Joyride becomes unavailable, reconnect your iPhone and run the project again with the same team and bundle identifier.

## Set up the ESP32 board

1. [Flash the board](firmware/README.md#build-and-test) over USB to install the mouse and keyboard firmware.
2. [Provision the board](firmware/README.md#provision-the-board) once. With the iPhone unlocked, run the setup script on your Mac to give the board and Joyride a shared key.
3. [Pair the board in AssistiveTouch](firmware/README.md#pair-your-iphone) and open Joyride. Once your phone is verified, the board reconnects to it on its own.
4. Check that the board appears under **Settings → Accessibility → Touch → AssistiveTouch → Devices**. Leave AssistiveTouch on and keep the board powered.

Look for the green dot and **Ready** after pairing. If it’s missing, [check the board connection](USAGE.md#troubleshooting).

<img src="../docs/iphone-ready.png" width="210" alt="Joyride before sign-in with a green dot next to Ready at the bottom of the screen.">

## Start a call

1. Tap **Sign in with ChatGPT** and complete sign-in.
2. With the green dot next to **Ready**, tap **Start**. Allow microphone access and choose **Share Entire Screen** when iOS asks.
3. Leave Joyride in the foreground and say, “Open Calculator and calculate 123 times 456.”
4. Watch Joy open Calculator and enter the calculation. The test passes when Calculator displays **56,088**.
5. Return to Joyride and tap **End** to stop listening and sharing.

**If Calculator doesn’t open, the test failed.** Note where Joy stopped and [troubleshoot phone control](USAGE.md#phone-control). After each fix, repeat the request from Joyride so you test navigation too.

[Use Joyride in other apps](USAGE.md) · [Record a demo](USAGE.md#record-a-demo)
