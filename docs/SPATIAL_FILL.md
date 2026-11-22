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
| M1 | Column-importance (gradient, motion, centre prior) + 1D scale-and-stretch solve → content-aware table | |
| M2 | Temporal smoothing, scene-cut detection, A/B cross-fade between tables | |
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

## Known limits

- The table is 1D: every row is mapped the same way, so HUD at the sides is stretched with everything else until M3.
- The shader samples with clamp-to-zero; the outermost half texel of the picture is darker, as in the other modes.
- iOS: captured frames go to the app's Documents folder (Files → On My iPhone → iGreenLight → Spatial Fill).
