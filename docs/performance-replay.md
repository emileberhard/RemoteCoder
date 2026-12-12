# Offline everyday performance replay

## Outcome and ownership

The canonical offline journey prepares production-owned persisted state, then measures
five minutes dominated by visible agent work. Capture freezes idle conversation
histories, the sidebar inventory and recorded notification arrival offsets.
Three conversations stream concurrently; occasional switches, drawer use and
short scrolls use the normal UI entry points. Repeated recordings retain their
arrival gaps and tool activity with fresh item identities and continuous turns.
This repeats a captured workload; it does not simulate a provider's decisions.

The unchanged production `GatewayClient`, history service, sessions, stores,
rendering and UI consume an on-device loopback WebSocket fixture. The fixture
reads requested history pages from indexed files instead of retaining the whole
library. All replay code is guarded by `RC_PERF_HARNESS`; shipping behavior and
production storage budgets remain unchanged. No inference or installed gateway
is used by `scenario`, and uncaptured HTTP/RPC or external visual loads fail it.
The one fixture-server default is an unrecorded loopback `GET /health`: it
returns HTTP 404, keeping verified gateway identity unavailable in older frozen
fixtures. An explicit recorded response always wins. Reports count defaults
served as `unrecordedHealthRequests`; the fixture bytes and digest stay unchanged.
This permits 3.76+ identity reads without modifying a frozen comparison workload.

The existing `perf-sim` runner owns source/artifact and device leases. A scenario
reserves both compiler slots separately for each complete repeat, including
preparation. Source, compiler and device locks follow the installer's order;
retaining prepared device state while later waiting for compiler slots can
deadlock an installer. Each repeat has a fresh 1,800-second execution budget,
with preparation reserving its measurement and cleanup time. Use the
explicit cabled test iPad; the runner refuses phones. Check fleet load before
building and keep unrelated device work out of the measurement window.

## Controlled UI previews

Use fixed-duration notification fixtures to preview and compare transient UI
such as Thinking. Do not call a real model to obtain an unpredictable reasoning
duration. Verify the intended row and state visually before measuring: successful
replay delivery does not prove they were visible. Synthetic live items omit
historical ordinals and timestamps so they follow loaded history and use receipt
time. Preserve positioned records when testing their ordering semantics instead.
Start each comparison from the same retained state; earlier injected replays can
survive relaunch through checkpoints. A changed fixture starts a new comparison.

## Calibration status

The replay is not yet calibrated against field telemetry. Trust its direction
and sampled mechanism, not its magnitude: for 3.68.1 to 3.68.2 it reproduces the
removed checkpoint-shedding work but shows about a fifth of the agent-working
CPU reduction that phones measured. Prepared state matches field conversation
and checkpoint counts, not their retained bytes. Full-journey hitch counts are
unavailable because recordings lose the journey-completion signpost; measure
hitches with a `perf-trace` recording instead. The replay counts as calibrated
once preparation seeded from field `checkpointInventory` telemetry at least
halves agent-working CPU in that comparison. Update this section when that
changes.

## Preparation and state scale

A fresh isolated install is only the starting boundary. Before preparation, the
app closes the drawer through its window command to stop width-dependent warming.
It then loads every captured sidebar header through bounded production pagination,
verifies retained root identities and reports omitted child headers, then prepares
histories oldest first. Capture classifies the bounded header inventory before selecting histories:
explicit stream targets come first, then ordinary authoritative `knownRoots`,
then remaining root histories. Other child
and unresolved conversations retain sidebar headers without consuming the history
budget. Local-submission preparation includes every eligible ordinary known root,
excluding explicit `probe` and `automation` purposes. At most three explicit
recorded journey targets may retain markers as controlled purpose exceptions.
Child, unresolved, probe and automation histories remain available remotely.
This is an ownership proxy: actual phone ownership is unknown even for roots.
For field acceptance, narrow that proxy using device-scoped session-owner logs
when available. Presentation and settings restoration prove that a phone opened
a session; they do not prove a successful save, local submission origin or the
complete set that survived cache eviction. Keep source gateway identity distinct
from the host that received uploaded logs.
For each marked history, page through the captured history, submit its captured text-only user message,
persist its submission receipt, accept its captured turn identity, reopen the
tail and reconcile the matching canonical history, flush and evict idle sessions
normally. If the user item is outside the tail page, page back only until its
authoritative delivery evidence reconciles.
The fixture rewrites that canonical user item's client identity consistently.
Preparation fails if the submission does not reconcile; it never leaves invented
pending sends behind. This retains the locally originated message semantics that
make checkpoints survive history shedding. The preparation marker currently
reconstructs one text submission per selected root. It does not reconstruct
unknown phone-local attachments. Canonical matching replaces redundant local
image bytes, and history shedding removes canonical user payloads. Remote inline
image size therefore cannot establish retained primary image size. The capture tool preserves remote image inputs; it does not reconstruct local
attachments or sanitize pixels. The measured acceptance fixtures require a
private metadata audit and synthetic replacements before staging. Retained
attachment fidelity remains unknown; never invent mismatched images to force
retention.

Large remote histories alone are insufficient: disposable checkpoints are
simply evicted at the normal cache limit. The 3.68.2 exhausted-history fix avoids
repeated inspection of preserved checkpoints after their history is gone.
Preparation reports conversation/page counts, preserved checkpoint counts,
physical checkpoint/cache bytes, the owner's protected-record and
record/cache/primary/eviction accounting and
persistence phase counters when that version provides them. Physical file sizes include SQLite/WAL residue;
they are distinct from logical write bytes and the owner's cache accounting.

Freeze eligible ordinary roots and the explicit journey exceptions before CPU
comparisons. When actual phone ownership is unknown, report the proxy's state
size and its difference from the independent field byte range. Do not substitute
purpose-tagged tasks solely to reach that range. Keep remaining captured
histories available for ordinary reads. Reports retain owner inventories before
and after the measured window so a transient preparation peak is visible.

Choose scale from uploaded field telemetry and app logs, looking only at counts,
sizes and timings. Sidebar count, page size, retained state and live arrival rate
are separate dimensions. Telemetry write counters do not establish retained disk
occupancy. Preserve unknown values and document inferred targets in the private
workload report. Do not shrink production budgets or inflate text to force an
expected speedup.

## Capture and repeat

Fixtures, uploaded logs, checkpoints and reports can contain private data. Keep
them outside Git and worktrees under `~/perf-traces/remotecoder/`, with files at
mode 0600. Never put them in build caches, issues, commits or reports containing
quoted conversation text. Contract tests use small synthetic records.

```sh
dev-tools/perf-sim capture \
  --thread <idle-visible-thread> --thread <idle-background-thread> \
  --thread <other-idle-thread> \
  --recording "$HOME/perf-traces/remotecoder/calibration/replay.json" \
  --sidebar-limit 1024 --history-count 700 --duration 300 \
  --out "$HOME/perf-traces/remotecoder/workload/scenario.json"
dev-tools/perf-sim --device <test-ipad-udid> build
dev-tools/perf-sim --device <test-ipad-udid> scenario \
  --fixture "$HOME/perf-traces/remotecoder/workload/scenario.json" \
  --label before --runs 1 \
  --log "$HOME/perf-traces/remotecoder/before.jsonl"
```

`--compilation singlefile`, given before the command, builds and runs with
optimized incremental Swift for a fast A/B loop; the default `wholemodule` is
for the final comparison. Each mode keeps its own build folder, so alternating
between them does not rebuild from scratch, and every command uses the build of
the mode it names.

Capture is read-only and requires authoritative idle coverage before and after
reading a history. It uses native paginated item/turn reads, never an unbounded
`thread/read includeTurns=true`. Active, oversized and unavailable candidates
are skipped and counted; explicit selected histories fail instead of silently
changing. Related parents add headers only. Classification and question reads
respect their gateway batch limits.

Version 2 has a manifest and content-addressed indexed JSONL history files.
Limits are 1,024 conversations, 20,000 records per indexed file, 8 MiB per record,
24 MiB per history file, 16 MiB per manifest and 512 MiB per complete fixture.
The server reads at most 100 records per page and shortens large pages to fit its
WebSocket envelope. File hashes, sizes, offsets and paths are checked before use.
Real histories are copied directly into the isolated device container; they are
never bundled into the app. The server has no whole-history cache.

Timing input accepts a calibration `replay.json` or `record-start` JSONL.
Missing initial turn starts are inferred from first observed activity and marked
in provenance; their original start is unknown. Recorded completions are omitted
while repeating the continuous measured turn. Monotonic arrival gaps are
preserved. Known absolute timestamps are shifted on load so relative ages stay
stable. The event schedule is bounded to 20,000 events and the measured window
to 900 seconds. A short cheap calibration establishes arrival timing, not proof
that it represents every long coding turn.

The measured journey starts with the main stream already open and the drawer
closed. Visits at 35 seconds and every 75 seconds open the drawer, switch at
+2 seconds, close it at +3, scroll at +5 and return at +8. The 300-second journey
has 20 actions; the 900-second journey has 60. `compare` rejects a run unless
measured agent-working intervals cover at least 80% of the full report duration,
after excluding mixed and long-gap intervals.

Each repeat prepares its own state, settles, measures, verifies completed
assistant content and stops its models, sockets and diagnostics pump. It removes
benchmark storage and uninstalls the dedicated app on completion or failure.
Failed reports retain their identities and diagnostics beside the requested log.
Captured numeric telemetry exports are retained privately beside the report,
including the final pending export; no production sampler data is consumed.

## Measurement and acceptance

Reports preserve fixture identity including every referenced file digest,
source/build identity, device/OS/display/locale, toolchain, signing mode, driver
hash, instrumentation, preparation evidence, actual action/delivery lateness,
process/main-thread CPU, sampled footprint, frame intervals and counters.
`ReplayJourney` and `ReplayAction` signposts delimit corresponding operations.
The driver waits for xctrace's recording-start notification before measurement,
with synchronous notification registration, a bounded startup deadline and
owned registration cleanup. Custom template content is hashed into comparison
metadata. Long deferred recordings can lose early app signposts even when the
trace starts on time. A saved template does not establish its recorded mode: verify the actual
recording and complete journey, all scheduled action intervals and early/late
scroll coverage before interpreting trace-scoped results. A saved Immediate
setting can still produce Deferred recording through xctrace. Missing boundaries
leave hitch coverage unknown. CPU samples may be scoped separately by the app
report timestamps only after verifying sample coverage at both window boundaries
and alignment with surviving action receipts; this does not recover lost
presentation evidence.
A private buffer uses the unchanged production `ProcessResourceSampler`, including
its cadence, transition spacing and mixed-interval semantics. Samples use scene, surface,
visible-running-turn and voice-call breakdown. Counter deltas belong to the
starting context; mixed or long-gap intervals are excluded. Checkpoint volume is
logical bytes written per matching state minute, not filesystem amplification.

`compare` requires version 2 workload and preparation-contract evidence,
authoritative idle-capture evidence, verified preserved checkpoints, actual sidebar
counts and owner accounting above its eviction allowance, valid windows and
matching fixture, device, OS/display, locale, toolchain, signing, driver,
feature switches, energy states and instrumentation. Actual preparation sizes
and timing are results and may differ between builds. Legacy reports remain
diagnostic evidence. Agent-working CPU, main-thread CPU, checkpoint bytes/minute
and sampled footprint are reported as medians and ranges.

```sh
dev-tools/perf-sim compare --before /private/before.jsonl --after /private/after.jsonl
```

For a regression check, overlay identical harness-only changes onto the two
production versions, alternate at least three runs per version on the same iPad,
and keep the fixture fixed. The 3.68.1 to 3.68.2 acceptance target is at least a
halving of agent-working CPU with checkpoint bytes moving in the same direction.
If it fails, inspect corresponding trace stacks and preparation structure before
changing the workload. A changed fixture starts a new comparison. Matching an
owner byte gauge alone does not reproduce the expensive preserved payload: compare
the sampled inspection/decoding mechanism as well. Report partial reproduction
and the missing state evidence when a defensible phone inventory is unavailable.

Then check 3.70.1 to 3.71.0. Keep the production diagnostics pump enabled and
record process age, export count, scanned records and whole-process CPU during
exports. Preparation contributes genuine process uptime and logging; do not add
synthetic log spam. Export CPU includes concurrent work. A bounded run that
cannot reproduce the field uptime effect must report that result and its scale.

Low-overhead runs establish CPU spreads. Use separate matching Instruments runs
for call-tree attribution and actual presentation hitches. VSync interval shares describe panel refresh, not presented FPS or Apple's hitch count. Missing
GPU, main-thread field measurements, retained bytes or export evidence remain
unknown. No measured battery-life or joule estimate is produced.

## Rich diagnostic recordings

Keep the low-overhead runs above as the comparison baseline. Add profiling in
separate runs of the exact same fixture; instrument overhead changes the result.
Physical CPU, GPU, SwiftUI and Swift concurrency recordings are system-wide.
On the tested Xcode 27.1 / iPadOS 27.0.1 pair, app attachment could not resolve
the verified running app by name or PID, with either distribution or development
signing. Allocations remains an app-attached, unverified lane. The recording
scope is report metadata. Large SwiftUI exports can exceed the summarizer's
120-second or memory limit; retain the raw trace for scoped analysis in Instruments.

```sh
dev-tools/perf-sim --device <test-device-udid> scenario \
  --fixture /absolute/scenario.json --label cpu --runs 1 --log /absolute/cpu.jsonl \
  --trace-template 'Time Profiler' --instrument Hitches --instrument 'Points of Interest' \
  --instrument SwiftUI --instrument 'Swift Executors' --instrument 'Swift Tasks' \
  --trace-seconds 315 --trace-dir /absolute/traces
```

For allocation sites and object lifetimes, first build with `build --signing
development`, then repeat with `--trace-template Allocations`. This keeps the
Release configuration and optimizer, uses the existing development profiles
and development APNs entitlement file, and permits Instruments attachment.
The distribution build has `get-task-allow=false` and rejects allocation
profiling. Signing mode is recorded and must match comparisons. Allocations
includes Points of Interest and VM Tracker. On the current iPadOS 27.0.1 /
Xcode 27.1 pair, development attachment produced no allocation tables and
stopped command responses; a separate launch probe reported overlapping dyld
images and timed out saving. Allocation capture is therefore unverified on
this pair. Do not interpret these failed traces as memory-owner evidence;
sampled process footprint remains available. Recorder output is saved alongside
each trace for diagnosis. For GPU
work, use a separate Time Profiler run with `--instrument GPU --instrument
'Points of Interest'`. Retain the raw `.trace`, matching `.app`/dSYM, JSONL and
fixture: summaries are entry points, not replacements for the underlying stacks.
Use `xcrun xctrace record --show-recording-options --template <template> --device
<test-device-udid>` to inspect the selected toolchain's capture defaults.

```sh
scripts/perf-trace --symbols /absolute/RemoteCoder.app.dSYM --frames 30 \
  --callers 'AG::|Layout|malloc|write' summarize /absolute/traces/cpu-1.trace > /absolute/cpu-summary.json
xcrun xctrace export --input /absolute/traces/cpu-1.trace --toc > /absolute/cpu-tables.xml
```

The summary's `journey` block scopes CPU, thread weights, app/system inclusive
frames, leaf binary self time and nearest app callers to `ReplayJourney`.
`motion` separately scopes transcript movement to `TranscriptScroll`. The
whole-recording totals include setup/teardown and must not be compared as the
journey. In Instruments select the corresponding interval, then inspect:

- Time Profiler's call tree/callers and self time to map costly stacks to app functions.
- SwiftUI's update causes, body/layout work and cache-miss reasons.
- Swift Executors/Tasks for Main Actor versus cooperative-pool execution, task relationships and suspension.
- Allocations' live bytes, transient allocation counts and captured allocation backtraces; use retaining graphs when ownership is the question.
- GPU/render-server tracks and Hitches for rendering/presentation costs separate from CPU.

JSONL keeps every delivery/action deadline and completion, periodic and context-transition CPU,
footprint/thermal/power samples, applied input frames and actual notification
recipient counts and render/layout counters. Render/layout counters cover the measured window. `rpcRequests`
subtracts preparation and excludes post-window content verification, which has
its own `verificationRPCRequests`; `httpRequests` includes preparation and
verification. Use the action/signpost intervals and CPU
stacks, rather than those broader request counts, to attribute window cost. Main-thread CPU is a thread measurement; it does not by itself prove
Main Actor isolation. Peak sampled footprint can miss shorter
spikes; allocation/VM traces provide the deeper view. CPU and thermal state are
energy evidence, not a measured battery-life or joule estimate.

Mac harness builds support the same app-side replay with `-rcPerfOffline
-rcPerfScenario /absolute/scenario.json -rcPerfOutput /absolute/report.json`.
This path is build-verified only; no Mac replay measurement has been accepted.
Keep the existing Mac benchmark app/window lease and idle-host rules; the
physical iPad remains the default measured target.

## Live calibration

`perf-sim calibrate` starts real cheap Luna turns in read-only probe-marked
forks, drives the same action executor and metrics recorder against the selected
real host, saves per-agent event logs, then interrupts remaining test turns,
archives the exact forks and uninstalls the dedicated app. It holds the source
and device leases. Its `--out` directory must be new and outside Git.

```sh
dev-tools/perf-sim --device <test-device-udid> calibrate \
  --fixture /private/everyday/scenario.json \
  --thread <codex-source-a> --thread <codex-source-b> --thread <codex-source-c> \
  --model gpt-6-luna --cwd /Users/developer/RemoteCoder \
  --app-host-name mac-mini --prompt-file /private/read-only-workload.txt \
  --out /private/everyday/live-1
```

Choose a bounded read-only prompt that produces tool activity and a substantial
formatted reply. The driver verifies model availability, observed model,
completion and cleanup. A valid report requires every real turn to start and
stream assistant deltas inside the measured window, with overlap between all
turns. The app alone reports only window validity; the driver supplies live
activity evidence before marking the calibration valid. No real agent is
started by the offline `scenario` command.

Reports identify `liveCalibration` versus `offlineReplay`; strict `compare`
accepts only offline replays. Live calibration is a representativeness check, not a
controlled before/after code comparison: real inference pace, hosts, sidebar
inventory, caches and network work can differ. Record incoming frames with
`record-start`/`record-stop` to compare item counts, delta sizes, bursts and
completion times as well as CPU, main-thread fraction, footprint and call-tree
shape. The driver saves each complete agent stream and a private `replay.json`
with the initial fork histories, supplied action schedule and recorded host
arrival offsets, ready for `scenario`. The fixture server applies all events to
history and activity, including hidden threads, and sends content only to
subscribed connections. Late opens hydrate the current replay state through
normal history RPCs. Transport latency and the real host's wider sidebar
inventory still differ. Live event offsets use the Mac and iPad wall clocks;
clock skew is unmeasured and represented as unknown in calibration metadata.
Similar total CPU alone does not establish that the
same code is hot.

## Apple guidance checked

- [CPU profiles and run comparison](https://developer.apple.com/documentation/xcode/analyzing-cpu-profiles-with-call-tree-views): compare corresponding operation intervals and inspect call trees/callers.
- [SwiftUI performance](https://developer.apple.com/documentation/xcode/understanding-and-improving-swiftui-performance): use update causes and layout evidence before changing views.
- [Memory analysis](https://developer.apple.com/documentation/xcode/gathering-information-about-memory-use): allocations identify sites; memory graphs identify retaining owners.
- [Xcode 27 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes): Swift Executors, layout cache reasons, allocation backtrace export and bounded time-range exports.
- [Xcode 27.1 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27_1-release-notes): installed Xcode 27.1, Swift 6.4.
- [Swift Testing](https://developer.apple.com/documentation/testing) and [performance tests](https://developer.apple.com/documentation/xctest/performance-tests): functional tests use Swift Testing; profiling remains an Instruments workload.
- [Network WebSocket options](https://developer.apple.com/documentation/network/nwprotocolwebsocket/options) and [NWListener](https://developer.apple.com/documentation/network/nwlistener): system WebSocket framing and loopback binding, not a handwritten protocol.

The replay metrics recorder currently coexists with the older open/stream and
Mac benchmark recorders. Consolidate those legacy lanes into the replay recorder
when changing them; keep their existing metric contracts while doing so.

## Fixture work and comparison identity

Indexed histories are verified and rebased into separate private files during
unmeasured preparation. Measured history responses assemble bounded raw records;
hidden streams retain references to recorded deltas and reconstruct partial
content only on subscription or history reads. Item ordinals increase after each
target history, and recorded transport sequence stamps are removed before replay.
The replay therefore does not exercise production sequence deduplication for those
frames; unstamped delta semantics stay unchanged.
Final verification follows production history pages after measurement so normal
live-item eviction does not invalidate a correct run.

The compiled harness fingerprint covers harness Swift source, guarded owner
accessors, the dedicated sidebar bridge, resolved compiler settings and Xcode
identity. The build embeds it and reports must match their artifact receipt.
Comparisons require equal compiled
harness fingerprints and state aggregation versions in addition to driver and
fixture identities. New captures re-read bounded turn and item pages and verify
item-to-turn coverage; old frozen fixtures retain their weaker idle-check evidence.

`fixtureCPUms` counts disjoint synchronous sections on their executing thread.
It excludes Network callbacks and cleanup outside those sections, so the count is
a lower bound. Process CPU minus this counter still includes unattributed harness
work. Both counters use the same field-state intervals. A separate fresh-process
`perf-sim --device <test-device-udid> footprint --fixture <path> --mode empty|fixture --log <private-path>`
command exercises the same fixture reducer and holds response bytes while
sampling process footprint; paired empty controls provide an observed
incremental process footprint, not an exclusive journey allocation or upper bound.
It does not run app sessions or include Network buffers. Keep this diagnostic
control separate from the canonical measured journey.

## Touch video

Use this for the first visible response to physical or HID touches. The
[callback driver](#drawer-and-conversation-switch-callback-driver) skips touch delivery.
Use an enrolled test iPhone at compact width. Keep the fixture and results
under `~/perf-traces/remotecoder` outside Git. The movie can contain message text.

```sh
dev-tools/perf-sim --device "$UDID" --compilation singlefile build --signing development
dev-tools/perf-sim --device "$UDID" --compilation singlefile touch-video \
  --fixture "$FIXTURE" --threads "$FIRST" "$SECOND" --out "$RUN" --seconds 25
dev-tools/touch-video-report "$RUN" --crop 15 155 825 1535
```

The example crop is for an 856 × 1852 recording. Choose a stable area in
video pixels. Exclude clocks, unrelated animation and any touch indicators.
The command installs the optimized harness over the test app without
uninstalling it, uses offline replay, opens SECOND and FIRST, then requests
permission to capture this app with ScreenCaptureKit. Allow the picker within
45 seconds. Once ready, swipe and select manually or pass `--driver PATH`
to invoke an executable with the test UDID as its sole argument. It must
finish within the input window. Verify each target visually, vary hold time
and let the drawer settle for stationary baselines. Check the first opening
separately for a fading history placeholder under the row. Avoid XCTest snapshots
and concurrent profiling. Restore the regular app on the same test device
after the experiment.

Repeat with `--control` and a new output directory to measure touch delivery
and selection-to-content callbacks without the recorder. Keep the hardware,
build, energy state, fixture, input transport and gestures matched. The
control cannot measure its own pixels. Run `dev-tools/touch-video-report "$CONTROL"`
without a crop. Both reports include `switches` with the same callback metrics.
Match each switch to its touch by `down`. A shared mirroring stream or a change
in capture cost can bias both runs. Check thermal and Low Power Mode fields.

- `timing.json` holds the build and fixture identities, touch positions in
  points, touch timestamps and delivery times, selection and first-content
  markers, and pairs of video and display timestamps in seconds. Screen capture
  and touch observation are confined to the harness. Audio and camera are off.
- The report checks every decoded movie timestamp against the corresponding
  screen sample, allowing for movie timebase rounding. It uses the iPhone's
  [window server display time](https://developer.apple.com/documentation/screencapturekit/scstreamframeinfo/displaytime)
  and [touch uptime](https://developer.apple.com/documentation/uikit/uitouch/timestamp).
  No USB arrival time or video start-time estimate enters the calculation.
- The first change is a candidate. The default counts a change of at least
  13 gray levels across 0.1% of the crop versus the last sample before touch.
  Inspect the frames around it in `screen.mp4` and try a second crop or threshold.
  Zero-based frame numbers identify samples. Negative lift-relative delays
  indicate a change while held. Null means no qualifying change before the
  next touch or capture end. When multiple touches share a baseline, the report
  sets `sharedBaseline` and leaves their first changes unknown. A capture ending
  before lift sets `recordedThroughLift` to false. A cancelled gesture keeps
  `cancelDeliveredAt` and leaves lift-based measurements null. A negative `liftToSelectMs`
  places selection before release. Use one finger at a time.
- The recorder can skip unchanged frames and miss short feedback. Report the
  previous sample and the first changed sample. Elapsed refresh periods are
  not a count of lost frames. This is system capture, not a sensor measurement
  of physical contact or emitted light.

## Drawer and conversation-switch callback driver

The iOS `RC_PERF_HARNESS` build extends the existing command-file and Darwin
notification transport with drawer commands. Shipped builds exclude the driver.
Every command carries `id`; its terminal result is appended to `results.jsonl`.
After an offline command session, `scenario-stop` cancels active work, retires the
fixture host and removes its benchmark storage. Await its receipt before process
termination. A new session requires a fresh offline launch. Prepared history uses
that benchmark scope, so restarting does not collide with an earlier preparation.

| Command | Required fields | Completion |
| --- | --- | --- |
| `sidebar` | `open`: Boolean | Published sidebar state and drawer spring have settled. |
| `drawer-drag` | `travel`: −1…1 drawer widths, `seconds`: 0.05…5, `velocity`: −20…20 widths/second | Production begin/track/end callbacks have run and the spring has settled. |
| `drawer-journey` | `host`: exact UUID, `threads`: exact thread IDs | From a closed drawer at rest, a swipe open and close, then for each thread a swipe open and its production row selection, 0.8 s apart; the receipt lists each step's drag or selection receipt. |
| `drawer-switch` | `host`: exact UUID, `thread`: exact thread ID | From a closed drawer, opens through the button action, waits for the spring, then immediately selects the row and waits for content and closed/rest. |
| `select-row` | `host`: exact UUID, `thread`: exact thread ID | The production row action has selected a different transcript, its first-content callback has fired, and the drawer has closed and settled; receipt reports whether its recent presentation was cached. |

`drawer-drag` requires an attached compact drawer at rest. Its normalized travel
bypasses UIKit recognition, arbitration and coordinate conversion; positive opens
and negative closes in either layout direction. It samples at absolute deadlines
120 times per second without setting the display rate. The receipt records sample
count, skipped samples, maximum scheduling lateness and initial/final progress.
Late input advances to the elapsed-time position and skips missed samples rather
than replaying a burst of stale positions. Input cadence is
synthetic and is not evidence of touch delivery or actuator latency.

`dev-tools/perf-sim --device <UDID> drawer --fixture <scenario.json> --threads <first> <second> --label <name>`
loads the offline fixture, opens both threads and warms the drawer, then records one trace around
`drawer-journey` (a swipe open and close, then `--switches` rounds, default 2, of a swipe open and a row
switch alternating between the threads; 6 s plus 3 s per switch unless `--seconds` is given) and prints each
drag's input lateness beside the `DrawerMovement` summary. A main-actor stall at gesture begin shows as
opening lateness without waiting for the trace export. Six switches give enough repeats to see a switch's
spread with `perf-trace slice --signpost ConversationSwitch --until DrawerMovement`. Compare arms only with
the same fixture, threads, switch count and device.

`drawer-switch` keeps the open/select sequence in-process so host command polling
does not give prefetch an artificial dwell before a cold selection. Its receipt
reports the observed cache state; never infer a cache miss merely from a fresh
process. `DrawerSwitchJourney` spans the complete sequence.

Sidebar, drag and row-selection commands share one task. A replacement cancels
and awaits the previous command's cleanup; drawer removal cancels the task.
An aborted journey cancels tracking and resets motion through the drawer owner
before completing, including any queued open-state change. Row-selection spans
close on every terminal path. `scenario-stop` also cancels and releases an active
measurement window before reporting cleanup.
The harness holds the current attached drawer weakly. A sibling probe can extend
`PerfHarness.receiveCommand` and run on this same task through `runJourney`.
Each haptic probe must schedule its trigger on a separate main run-loop turn;
the transport does not synthesize native button presses.

`DrawerMovement` spans tracking and settling, and `DrawerSpring` isolates settling;
every build publishes both, so a hand-driven trace of any install selects them.
`ConversationSwitch` starts at the production row action and ends at the target's
first-content callback. Existing `HistorySelectionToFirstContent` begins when the
target resume starts. These intervals share the trace clock and reveal overlap
between transcript presentation work and the close spring. First content is a
view-lifecycle proxy, not a composited-pixel timestamp; it can precede uncovering.
The harness publishes its intervals in the Points of Interest category so the
standard trace template exports them as named intervals.

Compare a long Markdown/code conversation both cold and after an observed
`RecentConversationCache` hit, plus a short conversation. The 60 Hz test iPhone
cannot establish 120 Hz delivery: attribute main-thread and commit work against
an 8.33 ms budget, then verify ProMotion on the test iPad only when its observed
compact layout actually presents this drawer. Keep energy state equal between
runs. Confirm a chosen improvement with hand input and a device preview.

Select the same intervals in Instruments exports with
`just perf-trace --motion-signpost DrawerMovement --frames 15 summarize TRACE`.
Use `DrawerSpring` or `ConversationSwitch` to isolate settling or switching.
`motionFrameWork` assigns timestamped CPU sample weights to complete panel VSYNC
intervals wholly inside the selected spans and reports median, p95, maximum and
share above 8.33 ms. This estimates work per refresh; it does not establish that
all app frames were presented. Render-server CPU sums threads and is not a serial
render-stage duration. Core Animation update durations come from the exported
`hitches-updates` timing fields; absent timing stays unknown. Edge refreshes are
excluded and covered seconds are reported. `renderMetrics.motion` adds scoped
render-server CPU beside refresh shares, GPU channel time and available power.

Report the observed Time Profiler sample weights (`app.sampleWeights`) and its
configured interval when available. Per-refresh CPU values are quantized by
sampling; at 1 ms, differences below about 2 ms are not persuasive. Put hitches
and available update durations beside these estimates. Warm switches are the
common case after the drawer has been visible for its 1 s prefetch dwell. The
synthetic drag includes preparation and delivery of the real selection haptic.

### Drawer experiment results

Decision recorded at `2026-11-01T19:47:00+01:00`, Europe/Stockholm
(Stockholm/Copenhagen). The representative offline journey on the cabled iPhone
14 Plus includes button opening, drag opening and closing, and cold-long,
warm-short and warm-long row selections. The following exploratory captures use
the same fixture, driver, compiler and haptic implementation, with eight motion
spans, no observed accessibility automation and nominal energy state.

| Arm | Main CPU (ms) | Hitches (ms) | Render-server CPU (ms) | GPU channel time (ms) |
| --- | ---: | ---: | ---: | ---: |
| Baseline | 1362 | 185.7 | 1351 | 1457.1 |
| Progress observation in leaf modifiers | 1306 | 126.2 | 1399 | 1743.5 |
| Leaf modifiers with built-in rounded clip | 1300 | 143.1 | 1382 | 1561.6 |
| Leaf modifiers with original clip and `geometryGroup()` | 1265 | 232.5 | 1412 | 1668.6 |

None establishes an overall improvement. Leaf observation reduced sampled app
work and hitches in its capture but increased render CPU and GPU channel time.
The built-in clip did not establish an advantage, and grouped geometry increased
hitches. All three changes were removed; the original progress observation,
clip and geometry remain. Resting public layer readback showed continuous
corner radius 32, clipping enabled and no mask on the identified full-window
surface for both clips. The readback was capped at 512 layers and does not prove
their realization during motion or an offscreen-rendering improvement.

A separate six-run, same-binary alternating control suppressed only the two
settings-control geometry publications while retaining their global-frame
callbacks. That temporary control was removed after the comparison; geometry
callback counters remain. Enabled/suppressed median main CPU was 1307/1233 ms, with paired
changes of -17/-74/-81 ms. Hitches and render costs remained mixed. Opening
trigger-to-spring activation medians were 64.925/67.244 ms cold-long,
54.594/54.183 ms warm-short and 36.819/35.775 ms warm-long. The production
correction therefore keeps those frames in a private, non-observed reference
owned by the control's `State`, retaining current first-tap geometry and existing
picker cancellation ordering. It is a small app-CPU correction; its ordinary
production-path captures remain a separate confirmation.

These CPU estimates have 1 ms sampling granularity. Render CPU sums parallel
threads, GPU channel time is the exported channel measurement, and power was
unavailable. The 60 Hz phone cannot prove 120 Hz delivery. Trigger-to-spring
activation is a latency lower bound; the first presented motion frame remains
unknown. The opening delay remains the primary unresolved target. Private
source identities, traces, summaries, attribution and screenshots are retained
outside the repository; rebuildable app/dSYM retention is bounded separately.
