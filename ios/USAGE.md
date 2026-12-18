# Use Joyride

[Getting Started](README.md) · [Set up the ESP32 board](firmware/README.md) · [Troubleshooting](#troubleshooting)

## Talk while you use another app

With the board powered and **Ready** showing in Joyride, start a call and approve screen sharing. Switch to the app you want help with and ask your question. If you’re comparing two products, for example, bring both prices into view and ask, “Which one is cheaper per ounce?”

Keep your iPhone upright. Joy can see the part of the page on your screen. If a price is missing, scroll until it’s visible or ask Joy to scroll.

To stop the call and screen sharing, return to Joyride and tap **End**.

## Type something that’s hard to say

During a call, return to Joyride and tap **Type instead**. Enter the exact spelling, email address, or other detail and tap the up arrow. Joy receives the message as part of the same conversation. Your microphone stays on.

If you ask Joy to enter text in another app, the board currently supports US keyboard characters. Accents and emoji won’t work. Check the result before you submit a form.

## Improve Joy’s voice

Joyride reads replies aloud using an Apple voice on your iPhone.

1. Open **Settings → Accessibility → Read & Speak → Voices**.
2. Choose your language and region, then download a **Premium** or **Enhanced** voice if available.
3. Start a new call. Joyride checks for an installed Premium voice first, then Enhanced, then the system default.

[Apple’s voice settings](https://support.apple.com/guide/iphone/iph96b214f0/ios) control which voices are available. You don’t need an API key.

## Record a demo

1. Before the call, turn on **Record demo videos**. Allow Joyride to add videos to Photos.
2. Start a call and approve sharing. Look for the red **Recording demo** indicator in Joyride.
3. Tap **End** and wait for **Saved to Photos**. If the save fails, tap **Share the demo** to keep a copy, or **Delete** to remove it.
4. Turn off **Recording demos is on** before the next call if you only want one video. Recording defaults to off when the app launches.

The video starts with the first shared frame. It includes your voice, Joy’s spoken replies, and markers for taps and swipes. Those markers appear only in the recording. Review the video for private information before sharing it.

If Photos rejects a recording, save a copy before starting another call or closing Joyride. Joyride removes the temporary copy when you start a new call, relaunch the app, sign out or tap **Delete**.

## Sign out

Sign out removes the saved ChatGPT login from this iPhone. It is offered while no call is running, and anything still going ends first. Your unsaved demos are deleted with it, because they contain your screen and your voice.

Signing out is local. It does not revoke anything at OpenAI. If the iPhone Keychain refuses the removal, Joyride says so and keeps the login visible rather than pretending.

## Privacy and account access

During a call, Joyride sends your microphone audio, shared screen, and messages to OpenAI. Screen sharing continues when you leave the app. Close private content and consider silencing notifications before you start.

Joyride stores your sign-in and the board's key in the iPhone Keychain, and remembers the paired board. The key is created once during setup and is never shown. Recording is optional. Joyride requests permission to add videos to Photos without reading your library. Temporary recordings use file protection and are excluded from backups.

This unofficial client uses the public sign-in client for Codex and identifies its platform as macOS when it connects to Skydive. The sign-in page may mention Codex. OpenAI can change access, even after a successful sign-in.

## Troubleshooting

| What you see | What to try |
| --- | --- |
| **Sign in with ChatGPT** returns after sign-in | Check your connection and retry. A successful login alone doesn’t guarantee access to Skydive. |
| No screen sharing prompt | Return to Joyride. Cancel the pending call if needed, tap **Start**, and stay in the app until iOS asks to share. |
| Joy can’t hear you | Allow Joyride under **Settings → Privacy & Security → Microphone**. Start a new call. |
| You see a reply but hear nothing | Turn up the media volume and check which headphones or speaker your iPhone is using. |
| The board is paired but Joyride won’t show **Ready** | Unlock the iPhone and return to Joyride, which retries verification by itself. Check Bluetooth access for Joyride. |
| Joyride is still looking for the board | Power the board and [pair it through AssistiveTouch](firmware/README.md#pair-your-iphone). A brand-new board also needs its [one-time provisioning](firmware/README.md#provision-the-board). |
| The board never appears in Bluetooth | Bluetooth stays off until you [provision the board](firmware/README.md#provision-the-board). If you already did that, restart the board and reopen Joyride. |
| Bluetooth is off or access is denied | Turn Bluetooth on and allow Joyride under **Settings → Privacy & Security → Bluetooth**. |
| **Ready** appears but taps miss or do nothing | Check that AssistiveTouch is on and the board appears under **Devices**. Keep the phone upright and [check where control failed](#phone-control). |
| Joyride becomes unavailable after a week | If you used a Personal Team, reconnect your phone to your Mac and [run the project again](README.md#install-joyride). The board keeps its key, so nothing needs provisioning again. |

### Phone control

Start the [Calculator test](README.md#start-a-call) in Joyride. Note the last action you see before the failure.

| Where Joy stopped | What to check |
| --- | --- |
| Joy answers aloud but nothing moves | Look for **Ready** in Joyride. Check that the board is powered and connected under **Settings → Accessibility → Touch → AssistiveTouch → Devices**. Confirm you approved **Share Entire Screen** for this call. |
| Joy taps or swipes but stays in the current app or opens the wrong one | Confirm the iPhone is upright. |
| Calculator opens but the result is missing or wrong | Check whether the intended keys were pressed. Note the missed or extra tap and the result on the display. Hanging up cancels input still in flight, and Joyride refuses an implied Return or Tab and any text replacement it cannot verify, so ask again rather than retrying the same request. |

For a debug build, [inspect the gesture log](PLAN.md#why-did-joy-skip-a-tap) before starting another call. The log resets with each call. Compare the commands the board acknowledged with what happened on screen.
