# How Joyride controls an iPhone

For installation, see [Getting Started](README.md). This page follows a request through the code and shows how to test each part.

## From a spoken request to a tap

Suppose the user asks Joy to tap a button in another app.

During [one-time setup](firmware/README.md#provision-the-board), the board and app receive a shared key. **Ready** confirms authentication. Test the pointer separately.

1. [JoyrideSession](Joyride/Skydive/JoyrideSession.swift) requests microphone access and activates the audio session before it creates the WebRTC peer. Reversing that order can leave a call with video but no outgoing microphone audio.
2. Once Skydive confirms the session, [SkydiveCapture](Joyride/Skydive/SkydiveCapture.swift) asks iOS to share the screen. After the user approves, [SkydiveTransport](Joyride/Skydive/SkydiveTransport.swift) sends audio and H.264 video. [SkydiveVideo](Joyride/Skydive/SkydiveVideo.swift) attaches timing information so a command can refer to the picture Skydive saw.
3. [KernelHost](Joyride/Kernel/KernelHost.swift) runs the [shared Joyride kernel](../kernel/runtime/skydive/) in JavaScriptCore. The kernel checks the command against the available pictures and the current input window. A request for a retired picture can return `stale_context`.
4. [HandsInput](Joyride/Hands/HandsInput.swift) remembers the cursor position. A click converts that position from picture pixels to the board’s 0–10000 coordinate system and sends one `tap`.
5. Hanging up cancels any input still in flight. An explicit key press the person asked for is sent. An implied Return, Tab or newline, or a text replacement the app cannot verify, is refused and reported as a failure.
6. [HandsBridge](Joyride/Hands/HandsBridge.swift) writes the command over Bluetooth. It matches the acknowledgement to the command ID and verb. A successful acknowledgement means the board handled the command. Checking the next picture tells you whether the intended button responded.

[LabelSpeech](Joyride/Speech/LabelSpeech.swift) reads replies from `computer.label` and `computer.label.updated` using an installed Apple voice. [DemoRecorder](Joyride/Demo/DemoRecorder.swift) adds gesture markers to the saved video only.

## Why did Joy skip a tap?

Going Home can put an app icon under the previous tap without changing the screen size. Joyride samples a small grid of pixels before a tap. If the same position is clicked again after a large visual change, Joyride skips it until Skydive aims again. Two taps on a stable screen still work. A small change or an animation that starts after the second command can escape detection.

In a debug build, check `Documents/joyride-health.json` in the app container. The last 16 events include elapsed milliseconds (`t`), the command kind and outcome. For clicks, `scene` is the percentage of sample points that changed significantly, and `repeated` means the coordinates matched the previous tap. Look for `refused_stale` to confirm Joyride blocked a repeat. The samples stay in memory during the call.

## Where to make changes

| Area | Start here |
| --- | --- |
| Project settings | Edit [project.yml](project.yml), then run `xcodegen generate` from `ios/`. To keep your signing team across regenerations, set `DEVELOPMENT_TEAM = YOUR_TEAM_ID` in `ios/Signing.local.xcconfig`. Git ignores this file. |
| Shared commands | [bundle-kernel.sh](Scripts/bundle-kernel.sh) combines `commands.mjs`, `android.mjs`, `session.mjs`, `peer.mjs`, and `timing.json` at build time. Change the sources, never the generated bundle. |
| Gestures | A secondary click maps to a 600 ms hold. Scrolling uses a swipe. A multi-step drag tracks one contact through `pointer_down`, `pointer_move`, and `pointer_up`. Ending the call requests release of any held contact. |
| Keyboard | The [firmware reference](firmware/REFERENCE.md) lists the supported key combinations. Joyride rejects unsupported shortcuts before sending anything to the board. |
| Typed requests | The session sends `input.text.append` with fresh event and submission IDs. This sends a message to Joy. To type into a different app, Joy uses the board as a Bluetooth keyboard. |
| Diagnostics | Debug builds write `Documents/joyride-health.json` in the app container. Check the call stage, microphone packets, frame counts, and command results. The file excludes screen content, message text, login credentials, and coordinates. |

## Run the checks

Run these commands from the repository root. The JavaScript checks use Node.js 24 or later. The firmware checks use Node.js and a C++ compiler. Neither needs a connected board.

```sh
node ios/Scripts/preflight.mjs
node --test tests/*.test.mjs
ios/firmware/test/run.sh
```

The preflight replays a voice session in JavaScript, including a click, a text replacement, and a command that targets a stale picture.

Run the full Swift suite locally before merging. Replace `iPhone 17` below if you use another simulator.

```sh
xcodebuild -project ios/Joyride.xcodeproj -scheme Joyride \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

The local suite includes `LabelSpeechTests.testTheCaptionIsActuallyAudible`. It speaks a short caption and checks for sound at the output mixer. GitHub Actions excludes this one integration test because [hosted simulators can overload](https://github.com/actions/runner-images/issues/15553) and return no audio. The voice selection, caption, and audio buffer tests still run on GitHub.

To check the device build without signing or installing it, run the following command.

```sh
xcodebuild -project ios/Joyride.xcodeproj -scheme Joyride \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

Finish on a real iPhone with the board paired and powered. [Run the Calculator example](README.md#start-a-call) to check the complete path from a spoken request to a result on screen.
