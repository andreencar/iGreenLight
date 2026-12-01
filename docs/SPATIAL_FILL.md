# Spatial Fill (experimental)

Goal: on a screen wider than the stream (21:9, 32:9, a wide window), or a little taller (16:10, 4:3), fill it instead of showing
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
| M3 | HUD detection and protection: HUD keeps its true shape, anchored to the screen edge | **done** (offline) |
| M4 | Seam-insertion index map as a second operator, A/B tested | **done: dropped** (measured) |
| M5 | Smart mode in the app: GPU analysis, tracker off the render thread, < 2 ms GPU at 32:9 | **done** (measured; not yet on a live stream) |
| M6–M7 | Gating (menus, letterboxed cinematics), per-game presets, polish | |

### M0: what is there

- **Panoramic** mode: a fixed warp whose slope falls off as a parabola from the middle; the edge stretch is
  capped at 1.5 × the expansion, so the middle takes a little stretch too (about ×1.14 at 2560×1080, ×1.71 at
  32:9). Its curve ignores the picture; it exists to prove the GPU path end to end and as the baseline the
  content-aware tables must beat. With **Keep the HUD's shape** on it runs the HUD detector (M3) and blends in the
  HUD table while a HUD is on screen, like Smart; the curve itself stays fixed (`SpatialFillTracker(fixed:)`).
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

### M3: HUD protection

`SpatialFillHUD.swift`. A HUD is drawn in screen space: it stays put, with sharp edges, while the world
moves. The screen is split into 32×18 cells; on frames where the picture as a whole moves, a cell near the
screen edges that stays still and has edges gains evidence (confirmed after about 1 s, released after 0.5 s of
change). Confirmed cells become boxes (connected regions grown by one cell, which also covers blinking parts).
On a still shot there's no telling a HUD from static scenery, so the evidence is held and nothing new is found.

Protection is a second table with **true-shape bands at the screen edges**, as wide as the HUD reaches into the
picture from each side and anchored to the edge (`leftRigid` / `rightRigid` in `SpatialFillWarpBuilder`).
The shader takes both tables and a weight per row band (64), and blends them per row.

By default the HUD table is used for the **whole frame**. Blending it only into the HUD rows was tried: it
leaves the rest of the picture as it was, but the two tables differ by up to a tenth of the picture's width
at the sides, and where they meet the picture shears visibly, even blended over a tenth of the height. A
single table can't shear. `SpatialFillTemporalParams.hudPerRow` switches back to per-row blending for
experiments. In HUD rows the ramps may be 2.5× steeper and the cap 25 % higher, which at 32:9 is what makes
room for rigid edges at all.

Harness (`--only m3`): HUD panels scored with SSIM against the panel at its true shape, edge-anchored, on the
same pixel grid: 0.994–1.000 with protection, 0.22 (21:9) / 0.32 (32:9) without. No boxes on a clip without
HUD. A HUD over a still shot isn't found.

### M4: seams measured, and dropped

`scripts/spatial-fill/m4.swift` (harness only). Seam insertion with forward energy (Avidan & Shamir 2007;
Rubinstein, Shamir & Avidan 2008) on the analysis picture, 30 % of the widening, stored as a per-row index map
that composes with the table. The decision rule was fixed before measuring: adopt the seams if they cut
edge-weighted distortion by at least 10 % and the mapping moves no more than 0.5 px per frame on average.

Measured at 21:9, Balanced: edge distortion −32 % on the 20 stills, but the mapping moves 4.9 px per frame on a
pan (1.2 px on a walking subject), row by row, against 0.00 for the tracked table alone. That shimmer is what
seams recomputed per frame do. Keeping them still across frames needs the graph-cut seams over the video
volume of Rubinstein et al., far beyond a per-frame budget. **Dropped**; nothing of it is in the app.

### M5: Smart mode in the app

Settings → Experimental: Spatial Fill → **Smart (follows the picture)**, with **Smart style** and **Keep the
HUD's shape**; the stream menu has the same rows.

- `spatial_fill_analysis_fragment` draws each new frame's luma at 256 px wide (a 4 × 4 grid of bilinear
  taps per pixel, matched against the CPU's box filter in `SpatialFillGPUTests`), and a blit copies it into a
  shared buffer in the same command buffer.
- When the GPU is done, the tracker runs on its own serial queue (`app.igreenlight.spatialfill`). A frame that
  arrives while the last one is still being analysed is skipped. The present pass uses the latest mapping,
  usually one frame old; until the first analysis of a layout it uses the Panoramic curve.
- The stats overlay shows the analysis time, HUD boxes and cuts.

Cost on this Mac: the analysis and warped present passes take 0.69 ms GPU at 32:9 (5120×1440, sharpening and
debanding on, HUD table in use; `SpatialFillGPUTests`); the tracker 0.56 ms CPU per frame (harness `m5`).
Getting there needed the geometry (middle band, ramps, narrowing), which doesn't depend on the picture, to be
cached per layout and style: each frame then solves only the content's say, a single bisection.

### Alternative analysis (A/B)

**Smart, alternative analysis** in the Spatial Fill setting and the stream menu: the same warp, tracking and HUD
protection as Smart, with a different analysis of the picture, to compare the two on real streams.

- Downscale (`spatial_fill_alt_downscale_fragment`): four bilinear taps a quarter of an analysis pixel either
  side of its centre, into a half-float image, read from the decoded frame's luma plane (expanded from video
  range); for an RGB-only frame, Rec. 709 luma compressed with x / (1 + x).
- HUD features (`spatial_fill_cell_features`, one 8 × 8 threadgroup per cell of the 256-wide analysis image):
  mean |dx| + |dy|, the change of the cell's mean luma since the last frame (previous means kept in a buffer),
  and the mean luma. The CPU applies the same evidence and hysteresis as Smart: a cell with edges
  (≥ 0.12) whose mean barely changes (≤ 0.004) while the picture moves (mean change over all cells ≥ 0.0022).
- `SpatialFillAltAnalysis.swift` has the CPU versions; `SpatialFillAltTests` checks the GPU passes against them.

Harness (`--only alt`), both analyses on the M2/M3 clips from 768×432 sources: both pass every check (no
jitter, cuts found, no false cuts, HUD panels at SSIM 0.994, no false HUD); tracker CPU 0.48 ms (default) and
0.36 ms (alternative, whose features come from the GPU). The alternative's thresholds were set from feature
statistics on these same clips, so this is familiar ground, not new footage. A cell's mean luma changes little
while a texture moves through it, so its stillness test is weaker than the default's per-pixel one: watch for
false HUD on real streams.

Also from this comparison: the cut detector's "much larger spike" rule now starts at 0.06 (was 0.08), which
missed a cut between similar-coloured scenes from larger sources.

### Vertical fill

On a screen a little taller than the picture (a 16:10 laptop needs ×1.11–1.15, a 4:3 iPad ×1.33), Spatial Fill
fills the height instead: the same warp along the other axis, with the HUD kept at its true shape at the top and
bottom edges. It applies up to ×1.36 (`SpatialFillLUT.maxVerticalExpansion`); a phone held upright (×3.9) keeps
Fit, and so does a layout with the picture at the top for the on-screen gamepad.

The analysis image is transposed before it reaches the tracker (and the alternative analysis's cell grid with
it), so importance, the warp builder, the tracker and HUD detection work unchanged on the picture turned on its
side; the mapping's `vertical` flag tells the shader and the CPU reference to apply the tables to the height and
the HUD weights across the width.

### Generated bars (MI-GAN)

**Generated bars (MI-GAN)** in the Spatial Fill setting and the stream menu. Unlike the other modes it doesn't warp
anything: the picture keeps its true shape and place, as Fit has it, and a pretrained inpainting network paints the
bars from the current frame alone. The only thing carried over from earlier frames is the bars' own last picture,
and only while the picture beside them is still (see "Steady from frame to frame" below).

The network is MI-GAN (Sargsyan et al., ICCV 2023; Picsart AI Research, MIT licence for code and weights), the 256 px
model trained on Places2 photographs, converted to Core ML by `scripts/spatial-fill/migan/setup.sh`. The model is not
in the repository: run that script once, then `xcodegen generate` and build. Without `Models/MIGAN256.mlmodelc` the
mode shows the usual bars (the glow, if that is on) and the stats overlay says so. Mac only for now: the iOS target
doesn't bundle the model.

- `spatial_fill_tiles_fragment` draws what the network takes: a 256 × 256 tile with the mask in its alpha. By
  default **one tile** holds the whole picture squeezed into its middle and both bars at its ends, so each frame
  costs one run. **Generated bars, a tile per bar** gives each bar a tile of its own with the part of the picture
  next to it, as close to square on screen as it can be: closer to what the network was trained on, two runs a frame.
- `GeneratedBarsRenderer` copies the tiles to memory, runs the network on a queue of its own and puts its picture
  into a small texture array with mips. A frame that arrives while the network is busy is skipped; the picture is
  never held up, and the bars are a frame or two behind it.
- `present_generated_fragment` draws the bars from that texture, from a coarser mip level the further a pixel is
  from the picture (`GeneratedBarsLook`: a blur radius of 12 % of the distance), with a vignette to 60 % darker at the screen's
  border. Over the first 0.8 % of the picture's height (at most half the bar) the bar fades from the picture
  itself, mirrored at its edge, into the network's paint, so no line shows where the two meet. It was 3 % at
  first, and the mirror image of wires and signs at the picture's edge was plain to see.

Measured on an M1 Max while it was also decoding a stream (harness `--only gen`, optimised build): one run of the
256 px network takes 10.5 ms on the GPU, 16.0 ms on the Neural Engine, 127 ms on the CPU; the 512 px network 18 ms
and 35 ms. A 60 fps stream leaves 16.7 ms, so the app uses the 256 px network on the GPU. Compute units "all" picks
a mix that takes 73 ms. Measure from a process in front or started by launchd: one started from an app that is
being napped runs about ten times slower.

**Steady from frame to frame.** The network has no memory, so on a still shot the little that changes in its input
changes its paint, and the bars shimmer. `GeneratedBarsSmoother` (`SpatialFillGeneratedSmoothing.swift`, called
around the network in `GeneratedBarsRenderer.fill`) blends each result with what was shown before, by a weight that
depends only on how much the picture beside the bar has changed since: the tile is reduced to 32 × 32 cell means
and compared with a reference that is smoothed along with the bars (so a slow drift adds up until it counts, and a
skipped run only makes the next comparison larger). Per line across the bar, the change is the largest among the
picture's cells within a quarter of the tile of the seam: up to 1 step (of 255) the bar keeps 85 % of what was
shown, from 3 steps on nothing, and that line is the network's new picture byte for byte. The mean change of the
whole tile scales all of it, to nothing from 6 steps on, so a cut or a pan resets the whole bar in one run. A new
layout starts from nothing. The stats overlay shows the share held.

Measured (harness `--only steady`, 30 runs at 21:9, mean change of the bar as shown between runs in 8-bit steps,
unsmoothed → smoothed, one tile): still shot with ±1.5 % noise per pixel 0.16 → 0.03 (the picture's own edge: 2.5);
with ±1 % noise per 8 × 8 block added, which is what makes the network flicker, 0.91 → 0.15 (edge 3.1), and
1.02 → 0.37 with a tile per bar; subject walking past 2.14 → 1.74; pan 10.18 → 10.12 (nothing held). Trails: in
the first run after a cut the smoothed bar is the unsmoothed one exactly (difference 0.00, at 60 and at 30 runs a
second, both tile counts); on the pan it is 0.06 of a step away on average against 10.2 of change per run. The one
place it is measurably behind is a pan of a hundredth of the width per second: 0.45 of a step nearer the previous
run's paint than this run's, where the network's own paint changes by 3.0 a run. Halving the thresholds
(0.5 and 1.5) more than halves that lag and leaves twice the flicker on the still shot (0.11 of the picture's change
instead of 0.05); doubling them lets a pan trail (6 steps). Cost: 0.09 ms a run for one tile, 0.20 ms for two
(0.12 and 0.24 unoptimised; M1 Max, started by launchd). The noise is made up: none of this has been measured on
a live stream's compression noise yet.

**The HUD is kept out of the bars.** A minimap or a health bar at the picture's edge would be continued into the
bar as a smear of HUD, so the tile pass marks it "to fill" like the bar (alpha 0, black) and the network paints
scene there and continues that; only the bars are drawn from the tiles, so the HUD on screen is untouched. The
boxes come from Smart mode's detector (`SpatialFillHUD`, the default analysis), run on its own without the warp
tracker (`MetalVideoRenderer.trackHUD`, on the analysis queue) and on the picture the right way up, so they are in
picture coordinates for bars on either axis. `GeneratedBarsHUDMask` grows each box by 2 % of the picture's height
on every side (soft edges, drop shadows) and applies a limit per tile: if the boxes together cover more than a
third of the picture that tile holds, that tile is not masked at all, since the network needs scene to continue
and that much "HUD" is more likely a menu. The setting is the HUD switch Smart has ("Keep the HUD out of the bars"
in the stream menu); the stats overlay says how many boxes are masked. Like Smart's protection it needs about a
second of moving picture to find a HUD, so the bars show the smear until then. `SpatialFillGeneratedHUDTests`
checks the geometry and the tile pass against the CPU reference; the effect on what the network paints has not
been judged on a game yet.

The steps overlap: while the network runs on one frame's tiles the GPU draws the next frame's, and the newest
waits for the network. The bars are therefore renewed every frame while a run takes under a frame (before this
the whole round trip had to fit, and at 60 fps it did not: the bars ran at 30 Hz). "Generated bars, finer" uses
the 512 px network: four times the pixels in the bars at about twice the time per run, so below 60 Hz on the
reference Mac. HUD masking has its own switch for this mode and is off by default: on a live stream the bars
looked better with the HUD continued than with the network inventing what is behind it.

Not done, and not yet seen on a live stream: nothing is done at scene cuts, and the only pictures judged so far are
photographs and the generated test scenes, not games.

## Known limits

- HUD protection moves the stretch inward for the whole frame while a HUD is on screen (see M3).
- The shader samples with clamp-to-zero; the outermost half texel of the picture is darker, as in the other modes.
- iOS: captured frames go to the app's Documents folder (Files → On My iPhone → iGreenLight → Spatial Fill).
