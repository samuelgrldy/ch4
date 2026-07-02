# Latte Art AR Trainer — Spec (CH4)

Full handoff spec lives in the team docs; this is the working copy the code is
built against. Phase 1 only.

## Concept

Teach latte art pouring technique without burning milk/coffee. The user pours
real water (or nothing — air-pouring works) from a real pitcher; the phone
camera reads the **pitcher's tilt** via two colored markers, and a GPU fluid
simulation renders the coffee/milk pattern that motion would have produced.
We never try to see the liquid itself — water is untrackable; the rigid
pitcher is trivial.

## Architecture (strict separation)

```
[INPUT]  camera → two-marker blob tracking → tilt θ, yaw, wiggle, landing point
[BRAIN]  Metal compute: Q(θ) → v_impact → φ (float-vs-sink sigmoid)
         → inject(volume, momentum, dye·φ) into 2D Stam fluid sim
[OUTPUT] Phase 1: fullscreen view of the dye texture (no AR)
         Phase 2: RealityKit disc anchored in the cup rim (display only, NO physics)
```

## Key math

- Tilt from foreshortening: `θ = arccos(d / d_upright)` where d = px distance
  between the two markers, d_upright calibrated per session.
- Flow (PoC placeholder): Q linear from ~22° to max at ~80°.
- Stream: `v_impact = sqrt(v_exit² + 2·g·H)`, H fixed ~2 cm in PoC.
- Float-vs-sink: `φ = sigmoid((v_crit − v_impact)/k)` — φ≈1 deposits white dye,
  φ≈0 deposits momentum only (canvas phase). v_crit and k are live sliders.
- Surface sim: Jos Stam "Stable Fluids" (GDC'03) / GPU Gems ch.38, 256², Metal.

## Phase-1 build checklist (status)

1. ✅ HSV blob tracker + EMA smoothing on centroids (CPU, downsampled)
2. ✅ Tilt/yaw/wiggle/landing point from the two smoothed centroids
3. ✅ Stam solver 256² in Metal compute with inject(position, radius, dye, momentum)
4. ✅ Placeholder Q(θ) linear 22°→80°
5. ✅ φ sigmoid with v_crit + k on-screen sliders
6. ✅ Coordinate mapping camera px → rim circle → sim UV
7. ✅ Fill-level tracking (∫Q dt) + fill bar
8. ✅ Reset button
9. ✅ Exposure + white-balance lock at session start
10. ✅ Calibration flow (d_upright capture + manual rim circle adjust)

Extra (not in spec): **Touch Pour debug mode** — drag = landing point, slider =
tilt. Runs on the simulator (no camera) and doubles as a couch-tuning mode.

## PoC definition of done

Tilting the real pitcher over the marked spot produces a white blob in the
right place on a fullscreen 2D view; a side-to-side wiggle produces visibly
striped deposits. A recognizable rosetta is NOT required — that's tuning.

## Markers

Two ~2 cm matte **green** circles on the pitcher's top surface along the
handle→spout axis (green, not red/orange — skin hue). Marker A near the spout,
B forward of the thumb. Lock exposure/WB so hand shadows don't shift hues.
