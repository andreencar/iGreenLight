<div align="center">

<img src=".github/images/icon.png" width="128" alt="iGreenLight icon">

# iGreenLight

### Your Xbox, on your Mac, iPhone and iPad. Native. No browser, no Electron.

Xbox Remote Play and Xbox Cloud Gaming in a real Apple app: Swift, Metal and MetalFX from the first frame to the last.

[![Latest release](https://img.shields.io/github/v/release/andreencar/iGreenLight?label=release&color=2ea043)](https://github.com/andreencar/iGreenLight/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/andreencar/iGreenLight/total?color=2ea043)](https://github.com/andreencar/iGreenLight/releases)
[![CI](https://github.com/andreencar/iGreenLight/actions/workflows/ci.yml/badge.svg)](https://github.com/andreencar/iGreenLight/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)
![Platforms: macOS 15+, iOS 18+](https://img.shields.io/badge/platforms-macOS%2015%2B%20%7C%20iOS%2018%2B-lightgrey.svg)
[![Stars](https://img.shields.io/github/stars/andreencar/iGreenLight?style=social)](https://github.com/andreencar/iGreenLight/stargazers)

[**Get it on iPhone or iPad**](#installing-on-iphone-or-ipad) · [**Get it on the Mac**](#on-the-mac) · [Screenshots](#screenshots) · [Features](#everything-it-does) · [Setup and reference](docs/SETUP.md) · [Contributing](#contributing)

<br>

![Two consoles in the Mac app, showing their model and power state with demo data](.github/images/consoles.png)

</div>

> [!WARNING]
> **Unofficial, use at your own risk.** iGreenLight is not affiliated with, endorsed by or supported by Microsoft or
> Xbox. Like Greenlight, it signs in with the client ID of Microsoft's own Xbox app and talks to the streaming service
> the way the Xbox web client does. Microsoft may block this at any time, and using an unofficial client may be against
> the terms of your account.

## Why iGreenLight

Streaming an Xbox to an Apple device usually means a browser tab, or a web page wrapped up as an app. iGreenLight is
neither. It is written for Apple hardware and uses what that hardware is good at.

| | |
|---|---|
| 🖥️ **Truly native** | Swift and SwiftUI, Metal rendering, VideoToolbox decoding, the GameController framework. No Electron and no web view anywhere in the stream. |
| 🎮 **Remote Play at up to 1440p** | Ask your console for 720p, 1080p or 1440p, and the app asks again when the console drifts back down. |
| ☁️ **Cloud Gaming built in** | Your Game Pass library with box art, queue and wait times, and the same picture pipeline as Remote Play. |
| ✨ **A picture pipeline of its own** | MetalFX Spatial upscaling, Apple's ML super-resolution, debanding, adaptive sharpening and a 10-bit path between every pass. |
| 📱 **Made for the phone too** | A full on-screen gamepad with haptics, ambient glow in the letterbox bars, and controller navigation throughout the app. |
| 🔬 **Built to be measured** | A stats overlay with frame pacing, freezes and render cost, plus a diagnostics recorder that captures a whole session for you to study. |

## Screenshots

Choose a console to start Remote Play, or search for a game in **Cloud Gaming**. On a Mac, the sidebar keeps both
within reach. On iPhone and iPad, use the tabs. The screenshots below show the Mac app with demo data.

| One console | Cloud Gaming |
| --- | --- |
| [![A single Xbox with a Remote Play button](.github/images/single-console.png)](.github/images/single-console.png) | [![Recent games and a searchable library with placeholder covers](.github/images/cloud-library.png)](.github/images/cloud-library.png) |

<details>
<summary><b>Display settings and the in-game menu</b></summary>

| Settings → Display | Stream menu → Video |
| --- | --- |
| [![Scaling, sharpening and other display settings](.github/images/display-settings.png)](.github/images/display-settings.png) | [![Video settings in a floating panel in demo mode](.github/images/stream-menu.png)](.github/images/stream-menu.png) |

</details>

## Everything it does

### 🎨 Picture

- **MetalFX Spatial upscaling** to your display's real resolution, on every frame.
- **VideoToolbox ML super-resolution**: Apple's low-latency model takes a 720p stream to 1080p before MetalFX finishes the job.
- **10-bit between the render passes**, so 8-bit video isn't rounded twice and gradients band less.
- **Sharper colour edges**: colour is rebuilt along brightness edges, so red text and saturated outlines don't smear.
- **Debanding** for skies, fog and dark fades, and **contrast-adaptive sharpening** with a 0–10 setting that backs off by itself when the stream is heavily compressed.
- **HDR highlight expansion** on displays with headroom, and **ambient bars** that fill the letterbox with a soft glow in the colours of the picture's edge.
- Fit, zoom or stretch.

### ⚡ Responsiveness

- **Frames are drawn the moment they are decoded**, not at the display's next tick.
- **Fast freeze recovery**: a stalled picture asks for a fresh keyframe after about a quarter of a second.
- **Optional even frame timing** ("Even out frame timing") for a steady rhythm in camera movement.
- **The frame rate is protected**: the upscaler steps down by itself when the device runs hot, and back up when it has cooled.
- **Mac on Wi-Fi**: AirDrop's radio hopping (AWDL) is kept off while you play, because it shows up as latency spikes.

### 🎮 Input

- **Up to four controllers**, with rumble.
- **On-screen gamepad** on iPhone and iPad whenever no controller is connected, with Taptic Engine feedback.
- **Your iPhone as another controller for the Mac**: open the app on both, choose “Use as a controller for a Mac” on the phone, and it joins as the second controller, or as the first for games that only listen to that one, with gyro aiming, tilt steering, the game's rumble, and sticks that start wherever your thumbs land. The phone needs no sign-in. ([How to set up co-op](docs/SETUP.md#iphone-as-a-controller-for-the-mac))
- **Mouse and keyboard, as themselves**, for games that support them, or the **mouse as the right stick** for games that don't.
- **Keyboard as a gamepad** when a controller isn't to hand.
- **Controller paired to the console?** The app can be just the screen.

### 🧭 The app around the game

- **Controller navigation** works on Mac, iPhone and iPad. Move with the D-pad, select with A and switch tabs with LB and RB.
- **In-game settings** open when you hold Menu (≡) or select the sliders icon. Use LB and RB to switch between Video, Motion, Input and Session. Press B to return to the game.
- **Liquid Glass** on macOS 26, iOS 26 and iPadOS 26, with standard SwiftUI materials on earlier supported versions.
- **Stereo 48 kHz game audio** through an output of its own; on the Mac it follows your AirPods when you connect them mid-game.
- **Stats overlay** during play, and an opt-in **diagnostics recorder** for when you want to know exactly what the stream did.

<div align="center">

![The on-screen gamepad](.github/images/touch-gamepad.png)

*The on-screen gamepad, for when the controller is in another room.*

</div>

## New in 0.7.2

- **The Mac app can update itself**, built by [IndieFear](https://github.com/IndieFear). Choose "Check for Updates…"
  in the iGreenLight menu, or turn on daily checks in Settings → About. It asks before it installs anything, and
  leaves you alone during a stream. Install this version by hand one last time; later ones arrive in the app.
- Nothing changes on iPhone and iPad: new versions are still installed with your sideloading tool.

## New in 0.7.1

Mostly Remote Play and the Mac, much of it from [IndieFear](https://github.com/IndieFear).

- **Remote Play has a new launch screen.** It shows the console and the progress while connecting, then opens onto
  the game once the first picture is there. It has been tried on the Mac only, so please report it if a stream on
  iPhone or iPad stays on that screen.
- **On the Mac, the Xbox button on your controller now reaches the console** during a stream: press it for the guide,
  hold it for the power menu.
- **The stream closes by itself when the console ends the session**, for example when you turn the Xbox off.
- **On the Mac, the pointer no longer stutters** over a full-screen stream.

## New in 0.7.0

A new look, and a round of fixes for playing with a controller. Thank you to everyone who wrote in.

- **A new look for the console picker, the game library, the stream menu and the settings**, designed by
  [IndieFear](https://github.com/IndieFear). The settings are in pages, and a controller reaches everything: the
  bumpers walk the tabs, focus is easier to see, and every setting's explanation can be opened.
- **On iPhone and iPad the buttons over the stream fade out**, after 3 seconds unless you change "Hide the controls
  over the stream" in the settings. A tap on the picture brings them back. With a controller, hold Menu (≡) for the
  stream menu, which has everything the buttons have.
- **A controller no longer locks up or lags when its vibration fails.** On some controllers (a Backbone among them)
  a failing vibration motor held up the buttons and sticks for seconds at a time.
- **On an iPad, A on a controller should no longer end the stream.** The fix in 0.6.8 did not hold for everyone:
  iPadOS still pressed a button on screen for the controller's A. The app now ignores those presses. This one has
  not been confirmed on an iPad yet, so please report back if it still happens.
- The console and game library pages no longer reload over and over, and on an iPhone in landscape the pages use
  the height the title bar took.

## New in 0.6.8

Two fixes for playing with a controller, both from reports on GitHub. Thank you to everyone who wrote in.

- **Hold Menu (≡) to open the stream menu; L3 + R3 no longer does.** Games use L3 + R3 themselves (GTA VI among
  them), and the clicks used to reach the game as well as open the menu. Now holding Menu for a little over half a
  second opens it, and the game sees nothing of that hold. A normal press of Menu still reaches the game, when you
  let go, and View + Menu is still the Xbox button.
- **On an iPad, A on a controller no longer ends the stream.** iPadOS also passed the button to whichever control it
  had in focus, which during a stream was Disconnect. The app now keeps the controller's buttons to itself.

> [!IMPORTANT]
> If you opened the stream menu with L3 + R3, hold Menu (≡) instead. The menu is also still behind the buttons over
> the stream.

## New in 0.6.7

The settings, gone through one by one: fewer of them, none that fights another, and each named for what it does.

- **One choice for the keyboard and mouse** instead of three switches that overrode each other: not used, the
  keyboard as a controller, keyboard and mouse as a controller (the mouse aims), or both sent to the game as
  themselves. What you had chosen before carries over.
- **Rows show only when they can do something.** The mouse aim options appear with mouse aim, "keep the GPU awake"
  with frame generation, the Spatial Fill options with the modes that use them, ambient bars with Fit, and the two
  that look after the picture by themselves with an upscaler or sharpening to look after. "Even out frame timing"
  is greyed out while frame generation is on, and the AWDL switch until its helper is.
- **"Draw frames as they arrive" is gone**: it is simply what the app does. If you had switched it off, frames are
  now drawn as they arrive for you too.
- **Plainer names**: "Lower the upscaler when the device is hot or slow" (was Protect frame rate), "Sharpen less
  while the stream is blocky" (Adaptive sharpening), "Even out frame timing" (Smooth frame pacing), "Vibrate when
  the game rumbles" (Controller vibration), "Tap feedback on on-screen buttons", "Connect straight to the console on
  your network" (the ICE candidate one) and "Remote Play: ask again when the console lowers the resolution".
- The 16:10 request moved to Diagnostics, next to the reported display size that overrides it, and the experimental
  sections moved to the end of the list.

And rumble, played the way xbox.com/play plays it:

- **Each motor gets its own value.** The heavy left and the light right motor are driven separately, and the
  trigger motors too on a controller that has them. Before, all of it went to the controller as one strength.
- On a controller without trigger motors, part of the trigger rumble goes to the right motor, so it isn't lost.
- A rumble the game asks to repeat is repeated, with its pauses, and a long one plays to its end.
- The motors stop when the stream ends, instead of running on with nothing left to stop them.

## New in 0.6.6

Frame generation, tested all the way to the display on streams that are not nice (late, lost and bunched frames,
repeats the encoder touched up, games at 20, 24, 30, 40 and 60 fps and rates that change), and what that turned up:

- Whether a frame is a new picture is now read from every pixel of it, not from a few thousand samples: a repeat
  that the encoder touched up is no longer taken for a new picture, and a picture in which only a cursor moved is
  no longer taken for a repeat.
- A game below 30 fps gets as many generated frames between two pictures as it leaves room for (two at 20 fps,
  made in one go), so that it too is shown at 60.
- Every frame is drawn the moment it is due and handed to the display for one particular refresh. Before, frames
  waited for the display's tick and a second queue, and some came out a refresh late: 8 and 25 ms apart instead of
  17 and 17. With "Smooth frame pacing" off, they were held to 40 a second.
- The clock that places the stream's frames in time no longer moves by milliseconds when frames arrive unevenly.

## New in 0.6.5

The frame rate counter now counts a frame only once the display reports having shown it, the game's and the
generated ones alike: a generated frame that was made but never reached the screen is not in the number.

## New in 0.6.4

A frame rate counter, small, at the top right of the stream (Settings, or the options over the stream): the frames a
second the game really sends, repeated pictures not counted, and the frames a second shown once frame generation has
added its own.

## New in 0.6.3

Fixes the app quitting some ten to forty minutes into a stream with frame generation on. Apple's frame interpolator,
given the app's own GPU command buffer, fails for good after about 65,000 uses in one run of the app; it now does its
own GPU work instead, which has no such limit. Should it fail all the same, that costs a frame, not the app.

## New in 0.6.2

Frame generation (experimental) is smoother and no longer tied to 30 fps. It fills in whenever the game runs below
60 fps, whatever its rate, and times every frame by the stream's own timestamps instead of by when it happened to
arrive: a late or lost frame no longer breaks the rhythm, and on a 120 Hz display the frames land exactly two
refreshes apart. A game whose repeated frames the encoder touched up is now recognised as running below 60.

Switched on, it stays on: nothing turns it off again but the setting. And it keeps the GPU from resting between
frames, which makes each generated frame two to three times faster and shows the real ones 15 to 25 ms sooner (a
switch next to the setting turns that off, for the battery's sake).

Four modes trade speed for sharpness: Fastest makes the extra frame at 576p and scales it up, Fast at 720p, Balanced
at three quarters of the stream's size in four tiles, Sharp at full size in four tiles. It is under Settings →
Experimental: Frame generation and in the stream menu, and it needs macOS 26 or iOS 26.

> [!NOTE]
> Frame generation is off by default and new. It shows each real frame later (half a frame, the time the generated
> one takes, and what late frames from the network need), also for a game that already runs at 60 fps. If
> it misbehaves on your setup, turn it off and [tell us](https://github.com/andreencar/iGreenLight/issues).

Also since 0.5: mouse aim with a shorter, adaptive speed window, separate vertical and aiming speeds and fast flicks
that carry; and on the Mac, controls over the stream that fade away when the mouse is still.

## Get it

### Installing on iPhone or iPad

The release `.ipa` is **unsigned**, so nothing in it is tied to anyone's Apple account. It will not install by
itself: a sideloading tool signs it with *your* Apple ID and puts it on your device.

1. Download `iGreenLight-<version>-unsigned.ipa` from [Releases](https://github.com/andreencar/iGreenLight/releases).
   `SHA256SUMS.txt` next to it lets you check the download.
2. Install it with a sideloading tool such as [AltStore](https://altstore.io), [SideStore](https://sidestore.io) or
   [Sideloadly](https://sideloadly.io), signing in with your Apple ID when it asks.
3. On the device, trust your developer certificate if iOS asks (Settings → General → VPN & Device Management).

With a free Apple ID an app installed this way stops opening after 7 days until the tool refreshes it; a paid
developer account lasts a year. These tools are independent projects, not part of iGreenLight.

Requires iOS 18 or later.

### On the Mac

1. Download `iGreenLight-<version>.dmg` from [Releases](https://github.com/andreencar/iGreenLight/releases).
2. Open it and drag iGreenLight to Applications.

The app is signed with a Developer ID and notarized by Apple, so it opens without a warning. Requires macOS 15 or
later on an Apple silicon Mac.

To build it from source instead, one command on a Mac with Xcode 26 or later:

```bash
xcodebuild -project iGreenLight.xcodeproj -scheme iGreenLight -configuration Debug -derivedDataPath build build
```

```bash
open build/Build/Products/Debug/iGreenLight.app
```

To explore the interface without signing in, launch the Debug build in demo mode. Select a demo console or game
to open the stream menu without connecting to a server. Changes to saved settings also apply outside the demo.

```bash
open -n build/Build/Products/Debug/iGreenLight.app --args --ui-demo
```

Building for your own iPhone, signing, tests and everything else is in [**Setup and reference**](docs/SETUP.md).

## Questions

<details>
<summary><b>Do I need Game Pass?</b></summary>

Not for Remote Play: that streams your own console and the games on it. Cloud Gaming needs whatever subscription
Microsoft requires for it.
</details>

<details>
<summary><b>What do I need on the Xbox side?</b></summary>

A console with remote features turned on (Settings → Devices & connections → Remote features), signed in with the
same Microsoft account you use in the app.
</details>

<details>
<summary><b>Is my Microsoft password seen by the app?</b></summary>

No. You sign in on Microsoft's own page; the app only receives tokens, which it keeps in the Keychain.
</details>

<details>
<summary><b>Does it support HDR?</b></summary>

The streams are SDR. On a display with HDR headroom the app can expand highlights into it (Settings → HDR highlight
expansion), which is an enhancement of the SDR picture, not true HDR.
</details>

<details>
<summary><b>Why is the iPhone app not on the App Store?</b></summary>

It is an unofficial client, so it is distributed as an unsigned `.ipa` that you sign yourself.
</details>

<details>
<summary><b>Something looks or feels wrong. What now?</b></summary>

Turn on the stats overlay, and if you can, Settings → Experimental: Diagnostics, then open an
[issue](https://github.com/andreencar/iGreenLight/issues). The log holds your console's name and IP addresses, so
look it over before attaching it.
</details>

## Standing on shoulders

iGreenLight is a port of **[Greenlight](https://github.com/unknownskl/greenlight)** by UnknownSKL (Jim Kroon), MIT
licensed. The protocol knowledge (auth flow, session API, data channel messages, input report format) comes from
Greenlight and its auth library [xal-node](https://github.com/unknownskl/xal-node). Ideas from
[Better xCloud](https://github.com/redphx/better-xcloud) were also used: the quality profiles chosen by the
device-info OS name, and the console address used as an ICE candidate. Transport is Google's
[WebRTC](https://webrtc.org). Thank you to all of them.

## Contributing

Bug reports and pull requests are welcome; start with [CONTRIBUTING.md](CONTRIBUTING.md) and the
[setup and reference](docs/SETUP.md) guide. Everyone taking part is expected to follow the
[code of conduct](CODE_OF_CONDUCT.md). Please report security problems privately, as described in
[SECURITY.md](SECURITY.md).

If iGreenLight made your evening better, a ⭐ helps other people find it.

## Licence

iGreenLight is released under the [MIT licence](LICENSE). It builds on [Greenlight](https://github.com/unknownskl/greenlight)
(MIT) and links [WebRTC](https://webrtc.org) (BSD 3-clause); their licence texts, and those of the libraries inside
the WebRTC binary, are in [`Licenses/`](Licenses), ship inside the app and are shown under Settings → About.

Not affiliated with, endorsed by or supported by Microsoft or Xbox. Xbox is a trademark of Microsoft.
