---
name: performance-audit
description: Audit and improve RemoteCoder's speed with field telemetry, scripted device journeys, iPhone video, MetricKit and traces. Use to make the app faster, see how a release performs, or trace CPU, hang, memory, disk or battery regressions.
---

# Performance audit

Field data says how each build performs on real devices; lab traces attribute
or confirm what the field shows. The contracts behind every number are in
`docs/host-observability.md` (*Field telemetry*, *iOS 27 performance reports*,
*Device traces*), `docs/performance-replay.md` and the root `AGENTS.md`
(*Engineering invariants*, *Measuring*). Read the section a step relies on.

Maintainers: the private operations entrypoint names the devices to audit, the
test devices for traces and the audit-record directory. Contributors audit their
own gateway and device and keep records outside this repository. Never commit
field data, device identifiers or traces here.

## Audit

1. **Pick the device.** `just app-telemetry stores` lists device directories
   (`iPhone-…`, `iPad-…`, Mac host names).
2. **Read the record first.** Load the device's earlier records so the audit
   reports a trend since the last one, not a snapshot.
3. **Read the per-build table.** Save
   `just app-telemetry releases --device <dir> > <file>` (14 days by default)
   and extract the columns you need from the file; the full output is large.
   Check its `coverage` before any verdict: unread stores, `unreadableSegments`,
   `losses` and runs with `missingRecords` all make the data incomplete.
4. **Compare like for like.** Rank only builds with `lowData` false, and check
   each metric's own coverage (minutes, intervals, opens or visits); a build
   with enough minutes can still have too little for one group. Check `workload`
   before blaming code for CPU, and use `chat.lowWorkload`, which keeps
   intervals at a comparable number of running turns. For a pair of builds,
   `just app-telemetry compare --device <dir> --before <a> --after <b>` splits
   the change by app state.
5. **Attribute.** `timeline` and `activity` show state stretches, `persistence`
   disk writes per owner, `export-cost` the telemetry's own cost, and
   `metrickit`, `states` and `diagnostics` Apple's daily reports and sampled
   hang, CPU and memory diagnostics. `just gateway-journal` covers host-side
   causes such as reconnects and slow RPCs.
6. **Confirm in the lab** only when the field shows a change you cannot
   attribute, or to measure a fix: one journey on one test device in one energy
   state, before and after, with `just perf-trace` or `dev-tools/perf-sim`.
7. **Record, then report.** Pipe the saved table into
   `python3 .agents/skills/performance-audit/scripts/record_builds.py --into <records>/<device>`
   and commit the records where they live. Lead the report with a verdict per
   build that has enough data (better, worse, unchanged or unknown against the
   previous comparable build, naming the metric and its coverage), then the
   table. Keep field evidence, lab evidence and inference apart.

`just app-telemetry slowdowns --device <dir>` answers the narrow question first:
did a release make one of the logged waits longer? Maintainers have an automation
that asks it every 15 minutes. A new wait belongs there only after a replay over
the kept logs shows that it rarely reports a release that was not slower.

## Records

Each build has one JSON-lines file; each line is a distinct snapshot of its row
with the coverage it was read under, newest last. Stores keep about 7 days per
host, so a build that aged out exists only in its record. Snapshots of one
build overlap; never sum them. Compare with the snapshot whose coverage best
fits the metric, usually the latest. Audit soon after a release reaches 30
active minutes, and again before it ages out if it stays in use.

## Reading field data

- `null` means not measured: the build predates the field or no interval
  qualified. It is never zero.
- Development installs report version `0.0.0`; tell them apart by
  `build.sourceCommit`.
- Only measured, active intervals count. Work that began in one state lands in
  the next, so every per-state number is an association.
- Low Power Mode and serious thermal states switch rendering and prefetch
  paths (`AppEnergyPolicy`). Add `--by lowPower --by thermal` to `compare`
  together with the default fields it would otherwise drop
  (`--by scene --by surface --by turnRunningVisible --by voiceCall --by recording --by composing`):
  explicit `--by` replaces the defaults.
- MetricKit reports arrive about a day late, cover mixed builds (the reader
  attributes them through run headers) and sample diagnostics; an empty stream
  proves nothing.
- `mainThread.blockedPercent` is busy time the main thread spent waiting, not
  computing: look for locks, I/O or scheduling, not hot code.

## Visible response

For a gesture, start with what the user sees. [Touch video](../../../docs/performance-replay.md#touch-video) pairs real input and displayed frames on a physical test phone. Use the same input with recording off as a control. Inspect the idle screen first for fixture errors and independent animation. Report touch-down, lift, first meaningful feedback and the expected result separately. A callback can precede visible content. Check whether a change moves the slow interactions or hitches before ranking a local CPU saving.

## Make it faster

Follow the performance loop in `swift-development` (`references/performance-loop.md`)
with its `ios-perf` command. This section holds what is specific to RemoteCoder.

1. **Rank from the field.** Weigh each interaction by its main-thread blocks and how
   often it happens. Maintainers keep the current ranking with the private audit
   records.
2. **Use a real library.** An empty test phone hides every cost that grows with saved
   chats. `dev-tools/perf-snapshot` captures one host's chats from a phone and adds
   them to a test device; the app migrates them on launch. Keep snapshots in private
   storage and recapture when the store format or the library changes a lot.
3. **Build and install.** `dev-tools/perf-sim --device <UDID> --compilation singlefile
   build --signing development` keeps `get-task-allow`, so Instruments can attach.
   Don't edit sources until it ends; a source change rejects the build.
4. **Run a journey.** The harness build accepts `-perfJourney` (`PerfJourney.swift`)
   with `host`, `threads`, `steps`, `repeats`, `arms` and `graphTraceLevel`. The
   private `ios-perf` config names the device and the chats: pick four of different
   sizes and providers, and hold two others out for the final check. The app must
   already show a chat when it launches.

   | Step | Measures |
   |---|---|
   | `drawer`, `open`, `newChat` | opening the drawer, switching chat, a new chat |
   | `swipe` | a finger swiping the drawer open and closed: `fingerGapMs` is the longest pause under it |
   | `type` | raising the keyboard and typing |
   | `dictate` | the composer's change to its recording look and back; it never opens the microphone |
   | `history` | hard flicks up through a long chat: screens passed, time stuck at the top, blank time, rows that moved |
   | `watch`, `watchType` | a recorded turn replayed at its real pace, alone or while typing |

   `watch` reads the file named by `recording` from the app's container: gateway
   events of one turn with their times. Judge it by `hitchMs` and the longest block.
5. **Switch variants with arms.** An arm is a comma-separated list for
   `PerfBuild.apply`: names read through `PerfBuild.isDisabled` or `mountCap=N`.
   Delete arms that did not pay off.
6. **Take two laps.** The app keeps the last five chats built, and the harness empties
   them when the arm changes. The first lap shows first visits; the second shows the
   returns that dominate real use. Check the second lap on the build that ships.

Chats stay connected to the live gateway during a journey, so a running turn can
keep a step from going quiet. Use `perf-sim scenario` for a frozen workload.

Baselines on the iPhone 14 Plus, December 2026. Returning to a kept chat: messages
92–112 ms after the tap, settled after 340–390 ms, 600–1,200 M main-thread
instructions. Watching the recorded 19-second turn: 2,230–2,370 M on the main thread, 140–250 ms of hitches in total and no block over 50 ms.

## Lab traces

- Keep the `.trace` and rerun `just perf-trace summarize <trace>` with other
  options instead of recording again.
- `--frames N` lists only the N heaviest frames; a function's absence bounds it
  below the last entry. Use a large N to find a small cost.
- `--callers` on `__CFRUNLOOP_IS_CALLING_OUT_TO_AN_OBSERVER` matches every
  run-loop observer, including Core Animation's commit and SwiftUI's update.
  Match your own symbols instead.
- A cost of a few 1 ms Time Profiler samples is noise; report it as an upper
  bound.
- Use the configured test iPad for the canonical `perf-sim` replay; its
  magnitudes are not field-calibrated.
- Attach by process ID. The process name also matches the app's extensions.
