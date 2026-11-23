# Spatial Fill (experimental)

Goal: on a screen wider than the stream (21:9, 32:9, a wide window), fill the whole width instead of showing
bars, keeping the middle of the picture close to its true shape, keeping HUD elements rigid and readable, and
without any wobble from frame to frame.

Settings → **Experimental: Spatial Fill**, and the stream menu's *Spatial Fill* row. While it applies (the drawable
is wider than the picture) it takes the place of the Scaling setting; otherwise Scaling holds.

## How it works

`Sources/Render/SpatialFill.swift` builds a 257-node lookup table: for each position across the screen (0…1) the
horizontal position in the picture to show there. `present_spatial_fill_fragment` in `Shaders.metal` (the present pass with the
lookup) interpolates it per pixel; `present_fragment` is unchanged. The
renderer upscales the picture to its undistorted size at the drawable's height, so the middle is read at about
one texel per pixel and the sides are magnified.

The same table drives the CPU reference renderer in `SpatialFillReference`, which the unit tests compare with the
shader and the offline harness uses.

The approach follows published content-aware retargeting work: 1D scale-and-stretch warps (Wang, Tai, Sorkine &
Lee, SIGGRAPH Asia 2008), real-time streaming video retargeting (Krähenbühl, Lang, Hornung & Gross, SIGGRAPH Asia
2009) and seam carving with forward energy (Avidan & Shamir 2007; Rubinstein, Shamir & Avidan 2008).

## Milestones

| # | what | state |
|---|---|---|
| M0 | Test-frame capture, comparison harness, baselines (Fit, Zoom, Stretch) and a fixed warp through the full GPU path | **done** |
| M1 | Column busyness (edges, motion) + a content-aware 1D warp with a true-shape middle | **done** (offline) |
| M2 | Temporal smoothing, scene-cut detection, cross-fade at cuts | **done** (offline) |
| M3 | HUD detection (static, high-edge cells near the borders, with hysteresis) and a 2D delta grid that keeps HUD rigid and anchored to the screen edge | |
| M4 | Optional seam-insertion index map as a second operator, A/B tested | |
| M5 | Solver on the render path in real time (< 2 ms GPU at 32:9) | |
| M6–M7 | Gating (menus, letterboxed cinematics), per-game presets, polish | |

### M0: what is there

- **Panoramic** mode: a fixed warp whose slope falls off as a parabola from the middle; the edge stretch is
  capped at 1.5 × the expansion, so the middle takes a little stretch too (about ×1.14 at 2560×1080, ×1.71 at
  32:9). It ignores the picture; it exists to prove the GPU path end to end and as the baseline the content-aware
  tables must beat.
- **Test-frame capture**: turn on *Test-frame capture in the stream menu*, then *Capture test frame* during a
  stream saves the next decoded frame (RGB, decoded size; after the VideoToolbox ML scaler when it ran, which the
  file name marks `-vtml`) to `Spatial Fill/Frames` in the app's data folder (*Show test frames folder*).
- **Harness**: renders every test frame, plus a synthetic test card with circles and HUD-like panels, at 2560×1080
  and 5120×1440 with all four layouts, and writes contact sheets and a report with stretch metrics:

```bash
scripts/spatial-fill/run.sh
```

  Output goes to `build/spatial-fill/` (`report.md`, `*-sheet.png`, full-size PNGs). `--frames DIR` reads frames
  from elsewhere (default: the Mac app's `Spatial Fill/Frames`), `--sheets-only` skips the full-size pictures.
  Use your own captures: process only video you are entitled to.

### M1: content-aware warp

`SpatialFillEngine.swift`. The picture is analysed at 256 px wide: per column, Sobel edge strength and frame
difference, normalised (`SpatialFillImportance`). The warp is built in screen space (`SpatialFillWarpBuilder`):

- a **true-shape band** in the middle (52 % of the screen in Balanced) at stretch 1;
- **sides** at a common stretch level, varied by the content: busy columns get up to 15 % less, plain ones up
  to 18 % more, smoothed over 6 % of the screen;
- **smoothstep ramps** between them, wide enough for the slope limit (0.14 per 1 % of the width in Balanced),
  and a Lipschitz envelope that guarantees the limit wherever the content varies the stretch;
- the level is found by bisection so the whole picture fits exactly. If the content's variation makes that
  impossible it gets less say, and only then is the middle band narrowed.

Styles: Gentle (30 % band, stretch ≤ 2.4), Balanced (52 %, ≤ 3.2), Strong (60 %, ≤ 3.6).

A general least-squares warp (data term, first- and second-difference smoothness) was tried first. Its
middle and its smoothness traded off against each other on every setting; the construction above guarantees
both and is cheaper.

Geometry sets a hard limit at 32:9: keeping the middle half of the screen at true shape would need the whole
picture there. The band narrows instead (15 % of the screen at 32:9 on the test set), and the sides reach the
stretch cap.

Harness (`--only m1`): 20 generated stills (subjects in and off the middle, half with HUD) at both screens.
Results on the current settings: middle half within 2 % of true shape at 21:9, ramps ≤ 0.140 per 1 %, max
stretch 2.9.

### M2: stable over time

`SpatialFillTracker.swift`, one per stream:

- the column busyness is averaged over about 0.5 s, so a passing object doesn't bend the picture;
- the table shown moves towards the target along a straight line between the two tables (which keeps it
  monotone), at most 6 % of the picture's width per second. A dead band with hysteresis means it starts
  moving at 0.15 % off and stops within 0.03 %, so compression noise on a still shot can't make it wobble;
- a **scene cut** is a spike in the frame difference: at least 0.05 and 4× its recent average, with a
  changed histogram, or at least 0.08 and 6× with similar colours. The new scene's table is solved from
  scratch and cross-faded in over 0.25 s. The first frame of a sudden whip-pan can pass as a cut; that only
  costs a short cross-fade.

Harness (`--only m2`): 60 fps generated clips (a still shot, a pan, a moving subject, a cut, and a cut between
lopsided scenes) with ±1.5 % noise per frame, at 21:9, styles Balanced and Gentle. A still shot moves 0.00 px
per frame (the per-frame warp without tracking moves up to 1.4 px); the lopsided cut moves the table 90 px over
15 frames, at most 10 % in one frame.

## Known limits

- The table is 1D: every row is mapped the same way, so HUD at the sides is stretched with everything else until M3.
- The shader samples with clamp-to-zero; the outermost half texel of the picture is darker, as in the other modes.
- iOS: captured frames go to the app's Documents folder (Files → On My iPhone → iGreenLight → Spatial Fill).
