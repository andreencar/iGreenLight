# Changelog

What changed in each version of iGreenLight, newest first. The downloads are under
[Releases](https://github.com/andreencar/iGreenLight/releases).

## 0.7.2

- **The Mac app can update itself**, built by [IndieFear](https://github.com/IndieFear). Choose "Check for Updates…"
  in the iGreenLight menu, or turn on daily checks in Settings → About. It asks before it installs anything, and
  leaves you alone during a stream. Install this version by hand one last time; later ones arrive in the app.
- Nothing changes on iPhone and iPad: new versions are still installed with your sideloading tool.

## 0.7.1

Mostly Remote Play and the Mac, much of it from [IndieFear](https://github.com/IndieFear).

- **Remote Play has a new launch screen.** It shows the console and the progress while connecting, then opens onto
  the game once the first picture is there. It has been tried on the Mac only, so please report it if a stream on
  iPhone or iPad stays on that screen.
- **On the Mac, the Xbox button on your controller now reaches the console** during a stream: press it for the guide,
  hold it for the power menu.
- **The stream closes by itself when the console ends the session**, for example when you turn the Xbox off.
- **On the Mac, the pointer no longer stutters** over a full-screen stream.

## 0.7.0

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

## 0.6.8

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

## 0.6.7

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

## 0.6.6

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

## 0.6.5

The frame rate counter now counts a frame only once the display reports having shown it, the game's and the
generated ones alike: a generated frame that was made but never reached the screen is not in the number.

## 0.6.4

A frame rate counter, small, at the top right of the stream (Settings, or the options over the stream): the frames a
second the game really sends, repeated pictures not counted, and the frames a second shown once frame generation has
added its own.

## 0.6.3

Fixes the app quitting some ten to forty minutes into a stream with frame generation on. Apple's frame interpolator,
given the app's own GPU command buffer, fails for good after about 65,000 uses in one run of the app; it now does its
own GPU work instead, which has no such limit. Should it fail all the same, that costs a frame, not the app.

## 0.6.2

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
