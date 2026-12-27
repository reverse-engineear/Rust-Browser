# Rust Engine Core Performance

This document records how the Rust engine core (`engine/`) is benchmarked,
the measured 2026-12-27 baseline, the release-profile experiment, the
deterministic performance sanity tests, and the roadmap toward
Chromium/Gecko-class efficiency.

Scope: `engine/src/bin/engine_bench.rs` (new standalone benchmark binary),
`engine/tests/engine_perf.rs` (new sanity tests), and `engine/Cargo.toml`
(`[profile.release]` only). No existing source modules were modified by this
work; the HTML, CSS/layout, scene and Boa JS code measured below is the
current tree at the time of the run.

## Benchmark tool

Build and run from `engine/` (needs `~/.cargo/bin` on `PATH`):

```bash
cargo build --release --bin engine_bench
./target/release/engine_bench --quick
./target/release/engine_bench                 # full matrix (2 warmup, 5 timed)
./target/release/engine_bench --json          # machine-readable JSON only
./target/release/engine_bench --filter layout # substring on group/name
```

`--quick` uses 1 warmup + 2 timed iterations and smaller JS/WASM loop counts.
The tool is self-contained, uses only the public `webengine` crate modules
(`html`, `js`, `layout`, `scene`), and exits non-zero if any row fails its
geometry/box-count/JS-log validation.

### Fixtures

| Group | Row | Fixture |
| --- | --- | --- |
| `html` | `html_parse_{500,2000,5000}` | `Document::parse` (html5ever -> arena DOM) plus `inline_scripts` extraction; validates node count and exactly one inline script body. |
| `layout` | `layout_boxes_{500,2000,5000}` | 500/2000/5000 styled block boxes with a small stylesheet; `layout_with_css_sized(390x844)`; validates box count >= N, positive height, finite/non-negative geometry. |
| `css` | `css_rules_{500,2000}` | 500 boxes with unique `r{i}` classes plus 500 or 2000 generated `.rN` rules passed as extra CSS; exercises rule parsing and selector matching. |
| `features` | `layout_shadow_slots` | 64 outer + 64 nested hosts with declarative `shadowrootmode="open"` roots, shadow `<style>`, `:host`, `::slotted()` and light-DOM `<slot>` assignment (>=128 shadow roots). |
| `features` | `layout_table_500_cells` | 50x10 table with header row. |
| `features` | `layout_flex_500` | 500 flex items, `flex-wrap: wrap`. |
| `features` | `layout_grid_500` | 500 grid items in `repeat(10, 1fr)`. |
| `scene` | `scene_json_{500,2000,5000}` | `Scene::to_json()` on the laid-out box scene; reports byte length. |
| `scene` | `scene_binary_encode_{500,2000,5000}` | `Scene::to_binary()` (versioned binary codec, `docs/scene_protocol.md`), pre-validated with a full `Scene::from_binary` roundtrip; reports byte length. |
| `scene` | `scene_binary_decode_{500,2000,5000}` | `Scene::from_binary()` of the encoded scene; validates decoded geometry/box count. |
| `js` | `js_loop_<N>k` | Fresh `JsHost` Boa realm running `for (i=1..N) s += i` and logging the exact sum. |
| `js` | `js_dom_query` | 200-item document; Boa script runs `querySelectorAll('.item')`, reads `textContent`, updates via `getElementById`, validates logs. |
| `js` | `js_wasm_sum_loop` | Small wasm module (loop summing 1..=N) instantiated through `WebAssembly` in Boa; note this engine implements WebAssembly as a JS-level polyfill inside Boa, not native JIT/wasm execution. |

### Measurement method

* Each row runs `warmup` untimed iterations, then `iters` timed iterations.
* Reported values are wall-clock milliseconds (`Instant::now()`): median, min,
  max (and mean in JSON). The timed region includes allocation/free and the
  row's output validation.
* Resident memory is read from `/proc/self/statm` (field 2, resident pages,
  multiplied by `sysconf(_SC_PAGESIZE)`), plus `VmHWM` from
  `/proc/self/status` for peak RSS.
* JS rows include cloning/parsing a tiny document and creating a fresh Boa
  realm per iteration, so they reflect cold-page script setup plus execution,
  not steady-state warm-JIT throughput.
* Layout pixels are synthetic CSS pixels at viewport 390x844; no network,
  fonts, images, rasterization or Flutter compositing are involved.

### Environment and limits

Measured on 2026-12-27 in the provided development container:

* Linux 6.17.0-PRoot-Distro, `aarch64` (AArch64 rev 14), 7 visible CPUs,
  ~11.5 GiB RAM, 4 KiB pages.
* `rustc 1.100.1` / `cargo 1.100.1`.
* The container runs under PRoot and was shared with other concurrent build
  agents during profiling. Absolute timings and RSS are therefore noisy and
  include build/runtime contention; treat small differences (<10-15%) as
  noise and compare same-session before/after runs only as directional.
* No CPU pinning, turbo/frequency control, `perf` hardware counters, or
  flamegraph sampling was available; profiling is wall-clock black-box timing
  of public APIs.

## Measured baseline and release-profile experiment

Measured with `./target/release/engine_bench --quick` (1 warmup, 2 timed
iterations; release build, shared container with concurrent work, so treat as
directional baseline rather than precision benchmark):

| Group | Benchmark | Median ms | Bytes/notes |
|---|---|---:|---|
| html | html_parse_500 | 6.358 | 1009 nodes, 1 script |
| html | html_parse_2000 | 5.095 | 4009 nodes |
| html | html_parse_5000 | 12.380 | 10009 nodes |
| layout | layout_boxes_500 | 4.272 | 500 boxes, h=10046 |
| layout | layout_boxes_2000 | 32.062 | 2000 boxes, h=40046 |
| layout | layout_boxes_5000 | 68.125 | 5000 boxes, h=100046 |
| css | css_rules_500 | 5.949 | 500 boxes/rules |
| css | css_rules_2000 | 9.165 | 500 boxes/2000 rules |
| features | layout_shadow_slots | 37.077 | 128 shadow roots, 448 boxes |
| features | layout_table_500_cells | 6.784 | 1020 boxes |
| features | layout_flex_500 | 6.496 | 500 boxes |
| features | layout_grid_500 | 4.732 | 500 boxes |
| scene | scene_json_500 | 0.765 | 98,246 B |
| scene | scene_binary_encode_500 | 0.162 | 36,566 B |
| scene | scene_binary_decode_500 | 0.431 | 36,566 B |
| scene | scene_json_2000 | 3.030 | 398,747 B |
| scene | scene_binary_encode_2000 | 0.708 | 147,066 B |
| scene | scene_binary_decode_2000 | 1.838 | 147,066 B |
| scene | scene_json_5000 | 7.539 | 1,001,751 B |
| scene | scene_binary_encode_5000 | 1.819 | 369,066 B |
| scene | scene_binary_decode_5000 | 4.735 | 369,066 B |
| js | js_loop_20k | 191.253 | fresh Boa realm + sum 1..20000 |
| js | js_dom_query | 182.700 | 200-node doc query/update |
| js | js_wasm_sum_loop | 221.191 | JS-level WASM polyfill sum(200) |

Observed process RSS: ~31 MB now / ~43 MB peak for the quick matrix; SceneBox
struct size reported 976 B. Binary scene is ~2.7× smaller than JSON at
500–5000 boxes and encode is ~4–5× faster; decode is still slower than encode
(4.735 ms vs 1.819 ms at 5000 boxes) and remains a future optimization target.
Boa JS rows are dominated by fresh realm prelude/context setup (no JIT), which
matches the audit's JS performance gap.

## Deterministic sanity tests

`engine/tests/engine_perf.rs` provides fixed-input, non-flaky checks with
generous wall-clock ceilings:

```bash
cargo test --release --test engine_perf -- --nocapture
```

Coverage:

* 500/2000/5000-box HTML parse + inline script extraction + layout: node/box
  counts, finite geometry, positive height, generous per-size budget, and a
  coarse scaling guard (5000-box time must stay below `40 * t(500) + 2 s`,
  rejecting gross quadratic blowup while tolerating noise).
* 500 vs 2000 CSS rules on 500 boxes: finite layout, box count, budget and
  `t(2000) <= 10 * t(500) + 1 s` scaling guard.
* Shadow DOM + nested slots (deterministic re-layout equality), 500-cell
  table, 500-item flex and grid, plus viewport resize reflow.
* Scene JSON and binary roundtrip on a 2000-box document: finite geometry,
  valid shape, bounded size/time, binary smaller than JSON.
* Boa JS loop (sum 1..=20000), 200-item DOM query/update, and wasm `sum(200)`
  loop via the JS-level WebAssembly polyfill: exact logs, no `last_error`,
  30 s total budget.

## Comparison targets and roadmap

Chromium/Gecko-class efficiency is not reached by release flags alone; the
biggest gaps are architectural. Recommended priority order:

1. **JS execution: Boa interpreter vs JIT.** Each fresh Boa realm pays
   context/prelude setup; the engine currently has no JIT tier. Short-term
   wins: reuse a warm realm for same-document scripts (already done for
   multiple scripts in one page), trim host-bridge prelude installation until
   a script uses a feature (feature-gated preludes already exist for some
   APIs; extend to DOM/Web APIs), and keep realm construction off the critical
   path for comment/whitespace scripts. Long term: evaluate a JIT-capable
   runtime (V8/JavaScriptCore/SpiderMonkey via FFI) or Boa's evolving JIT
   work once stable, and measure with long-running loop/benchmark suites that
   separate compile, warmup and steady-state throughput.
2. **Incremental layout and style invalidation.** `layout_with_css_sized`
   re-parses document CSS and re-computes styles/layout for the whole tree on
   every load/resize/DOM mutation. Add per-document CSS parse caching, a rule
   index (bucket selectors by id/class/tag; avoid scanning all rules per
   element), dirty-subtree tracking, and incremental reflow for width changes.
   The 500 vs 2000 rule benchmark is the guardrail for selector scanning cost.
3. **Binary scene FFI.** JSON serialization allocates and formats strings per
   box; the versioned binary protocol (`Scene::to_binary` /
   `engine_scene_binary`) already avoids most of that and is substantially
   smaller. Complete the migration of the Flutter shell from
   `engine_scene_json` to binary frames, and consider retaining/diffing scene
   buffers between frames.
4. **DOM and query performance.** `querySelectorAll` and DOM lookups walk the
   arena linearly; add id/class/tag indexes with invalidation, cached
   selector parsing, and avoid cloning attribute/class strings per match.
5. **Layout fast paths.** Table fallback, flex and grid are currently
   single-pass layout code; profile with `perf`/flamegraphs outside PRoot,
   add measurement units (px) to avoid repeated string parsing of styles,
   and benchmark against Taffy (`--features taffy`) as a parity/performance
   baseline.
6. **Build and code size.** Keep `[profile.release]` tuned for throughput
   (see measurements) but verify build time and binary size in CI; separate a
   size-optimized distribution profile (`opt-level = "s"`, LTO) from local
   performance builds if needed.

Targets to aim for on comparable synthetic workloads on desktop hardware:
sub-millisecond parse+layout for ~500 simple boxes, <5 ms for 5000 boxes,
single-digit millisecond CSS+layout with 2000 rules, and steady-state Boa
loop throughput within ~2-5x of a JIT interpreter baseline (or eliminated by
moving hot pages to a JIT runtime).
