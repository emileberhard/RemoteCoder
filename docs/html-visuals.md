# Inline HTML visuals

A visual is a title within one conversation, identified across hosts by the
host, thread ID and exact title bytes. Publishing the same title updates the
visual. Each publication keeps an immutable version by SHA-256. The
conversation history owns version order. Publishing adds to the Visuals list.
The agent places a page or its open row by copying the returned
`![Title](rc-visual:<digest>)` marker on its own line in the reply. Only the
first exact match outside code fences after the last publication of a title
in the same turn places a row. A marker can be the entire answer. Unplaced
pages remain in the list. Older results without marker metadata keep their
automatic position, since those agents never had to return a marker. Across turns the newest loaded
publication renders inline and earlier ones fold to one line. A newest
publication renders inline only when its height fits within three times the
transcript's unobstructed height, the largest seen at the current column width
so the keyboard and a growing composer never change it. A taller one shows a
one-line card that opens the viewer and loads no page or raster inline. Each
occurrence decides once per version, from its cached height or, for a cold
version, from one inline measurement, so resizing or rotating never flips it.
Until the transcript reports its first height the row stays a card. The viewer
labels the newest version **Newest loaded** while the newest history is
unverified.

## Publication and preview

`publish_visual(title, html | path)` is shared by Codex, Claude and Gemini. Pass one
HTML value, absolute HTML path or static output folder. A title must contain 1–200 UTF-8 bytes
without control characters. Prefer an editable file and reuse the title
verbatim when updating. The gateway installs
`~/.remote-coder/skills/visuals/SKILL.md` on startup. New conversations receive
the current tool description. Existing Codex threads retain their original
tool declaration.

A folder includes every regular file under it, with a root index.html. Use
relative paths. Symlinks and paths that could escape the folder are rejected.
For a single page the gateway rewrites local image, poster, audio and video
references. On macOS it also downsizes large images and converts HEIC.
Direct input is 2 MiB, file entry HTML 16 MiB and the entire source up to
256 MiB and 2,048 files. Budget for the manifest within that byte limit.

Every new marker hashes the UTF-8 manifest, including for a single page.
The sorted files map lists each relative path by SHA-256, byte length and MIME type.
When the publishing turn allows commands, the manifest includes `commandScope`,
a hash of the public conversation ID and exact title. This keeps command access
with the version across history reads without a separate grant store. Identical
files still share blobs, even when their versions have different access.
The gateway commits a manifest after writing the blobs. Under the store lock it retires oldest versions above 4 GiB or 65,536
versions and sweeps unreferenced blobs. An open file survives unlink.

Authenticated GET/HEAD /visuals/{digest}/manifest returns that document. For
legacy HTML the gateway synthesizes a version-zero record with just index.html,
whose digest is the original marker. /visuals/{digest}/files/{path} accepts
only listed files and supports single byte ranges, including suffix requests.
Full files are verified before caching. Native WebKit and the preview use a
per-version rcapp origin. Its scheme handler gives WebKit each file in one part,
because WebKit can keep an image cut off at its first part when the rest arrives
during that part's decode. Only audio and video arrive in 512 KiB parts. The web sandbox receives a one-hour read grant tied
to a live session. It can reuse warm bridge bytes even if the browser requests
the same images again. Export a single page as HTML and a folder as ZIP.

A version
removed by retention stays listed in history and opens as unavailable. The tool
returns a stored read-only path, a light and dark preview and its errors when
the helper is available. The preview reports estimated inline fit for a 360pt-wide phone with 600pt of
available chat height. The client decides actual fit. Tool images, including
previews, open full size from square thumbnails. A known caller also receives the publication count or
a list of up to eight other titles and the state path. An unavailable record
allows the publish to succeed without that metadata. The canonical tool item
carries `rcVisual: {digest, title, marker}`.

The publish preview loads the real saved value and refuses saves, sends and
commands. It reports attempted command calls. Native off-screen preparation
refuses every page call.

### Trying a page

`publish_visual` takes an optional `try` script. The gateway stores the page,
runs the script against it and records the publication only when the script
finishes and the page threw nothing uncaught. A failed try returns `isError`
with the reason, a log and screenshots, and no marker, so the previous version,
its state and its count stay as they were. The unplaced document is ordinary
unreferenced store content and ages out like any other.

`Gateway::try_visual` owns the run, which ends with the calling turn or a planned
restart. It watches the turn from before the page is stored, so a Stop during
storing also ends it. The Mac helper (`host-daemon-rs/visual-preview/VisualTry.swift`) loads
the page through the app's own `HTMLVisualWebContent` in an invisible 360 by 780
light window and posts real mouse events to it, so the page sees trusted input.
Two tries run at once per host, a script has 60 seconds, and it can add three
screenshots to the final one. `send` is recorded, and `save` changes only the
try's copy of the state. Linux hosts have no helper and refuse a try.

The gateway checks command access once for both the try and the published page.
It needs a known conversation and turn with full access and, on Codex, no approvals.
A restricted page can still display, send and save. Commands in a try really run.
The helper reaches them on a loopback port with a random key
that both last for that try. It never receives the gateway bearer.

## Native viewer

Tap the caption to open the viewer. On iPhone and iPad it is one full-screen
cover per window that zooms from the caption's open button; with Reduce Motion
it uses the default cover transition. The card keeps its still in place behind
the cover, which closes back into the caption. The web view fills the screen
edge to edge on the themed background. The transcript's 16-point margin is
padding inside the page, so an outline or shadow at the page's edge draws into
the margin instead of being cut by the web view. The page never scrolls
sideways: its root clips horizontal overflow and, because iOS still pans a
clipped root under a finger, takes `touch-action: pan-y pinch-zoom` until the
user pinches in; a zoomed page pans both ways and returns to the left edge
when the zoom ends. A scroller inside the page keeps its own direction. The
page ends with
padding equal to the bottom safe area, so its last element clears the home
indicator, the rounded corners and the composer when that is up. The page
lands on the card's still when that raster matches its width and fades to the
live page, and scrolls under a floating bottom toolbar with Close at the leading edge and Point,
Share and, with more than one version or a pinned earlier one, a version menu
at the trailing edge.
On iOS a page never zooms on its own: every viewport declaration, the page's own
included, is capped at `maximum-scale=1`, which WebKit's focus zoom obeys, so a
small text field does not zoom the page when it takes the keyboard. The web
view ignores viewport scale limits for gestures, so pinch zoom still works in
the viewer.
The title is only the accessibility title. The page has the whole screen until
Point is on: a floating composer on the same draft, without settings or Voice
Mode, then slides up at the bottom and stays while the draft holds pins on this
visual or dictation records or transcribes; its sheets, camera and alerts present over the
cover. The viewer stays open after a send. The
viewer shows what was chosen: on Latest it follows new versions, and an
earlier version stays shown until the version menu says otherwise. While a
text field in the page has focus, `VisualViewerModel` holds the shown version
and a new one waits until the field loses focus; choosing a version releases
the hold. A page that replaces another starts at the scroll offset the earlier
one had and keeps reaching for it for two seconds, or until the user scrolls,
while its content grows. A swipe
down from the top of the page, or the close button, dismisses it, and the
closing cover keeps what it showed last. The chat counts as
not visible while the cover is up. Mac uses the chat inspector beside its
existing composer. Point adds numbered draft attachments with a label and CSS
selector. A pin references
the version it was dropped on. Pinning on another version replaces that visual's
older pins. A new publication leaves the existing pins on the draft. A row's
error control can send a fix request with script error context. Share exports
standalone HTML with the app's base style and current theme.

The web client folds publications, opens a viewer dialog from the caption,
earlier-version rows, context chips and the Visuals list, and folds a card
taller than three times the transcript height into an open row. The viewer has a version
menu, Point, Ask to fix and Export HTML; pins appear as chips above the
composer instead of a floating composer. Its sandboxed visual iframe gets the
same page API through a `MessageChannel` port that the prelude receives once
per frame from its parent; the parent accepts the ready message only from that
frame's window with an opaque origin, and sends only while the browser reports
transient user activation. Point runs inside the frame: it captures trusted
clicks, builds the selector and label there and reports `pin`/`unpin` over the
port, which only the viewer's frame accepts while Point is on for the shown
version; the parent never evaluates a selector. The frame also reports its
scroll offset and whether a text field has focus (`place`), so the web viewer
holds the shown version and carries the scroll offset the same way. No web
frame scrolls sideways, and the viewer's frame carries the same 16-point margin
inside the page.

### Visuals list

The visuals pill above the composer opens a list of the conversation's visuals,
newest publication first. A row shows the title, wrapping up to three lines,
and its version count when it has several; it opens the version that is latest
when tapped. On iOS the list closes without animation when the viewer opens.
The persistent Visuals pill anchors both directions of the zoom so even a
partial swipe reveals the chat with the list already closed.
The list and the counts come from the loaded
history's `VisualCatalog`, so visuals outside the history window are unknown.
Counts are exact only while the window reaches both the verified newest history
and the start of the thread (`VisualCatalog.isComplete`); otherwise they read
`5+`, including in a new chat before its first history read. The gateway's per-visual state records hold no versions, so a complete
list needs a gateway listing ([tracker #1343](https://github.com/emileberhard/tracker/issues/1343)).

## Page API

Feature-detect `window.remotecoder`. The bridge is limited to the visual's own
origin and main frame.

- `send(text)` sends up to 16 KiB as a user message within five seconds of a
  trusted gesture.
- `load()` resolves to the saved JSON value or null when the gateway confirms
  that no value exists. An unavailable read rejects.
- `save(value)` replaces the value. A page posts at most once per 50 ms and
  flushes immediately on send and on page hide. The state actor makes the newest value visible to
  other local surfaces immediately and persists it after 250 ms. It flushes
  pending saves before conversation dispatch and when the app backgrounds.
  Saves require a known read. A refused save rejects its promise. The message
  still sends with any previously confirmed state.
- `run(argv, {cwd, timeoutMs})` collects the output of a [live command](#live-commands).
  When the command runs, its default directory and relative
  paths use the resumed thread's reported directory, or the selected
  directory for a chat started in this session. An unknown directory requires
  an absolute `cwd`. A live page
  can have four calls in flight, with a maximum timeout of 120 seconds and
  1 MiB of output per stream. The response contains `exitCode`, `stdout` and
  `stderr`. Scripts loaded directly into the page have the page's privileges.
  Put commands with effects behind a tap because pages can be recreated.
- `run(argv, {onText, onBytes, signal})` with any of these three streams output
  ([Live commands](#live-commands)). `remotecoder.live` is true where they work.
- `remotecoderstate` delivers another surface or device's saved value in
  `event.detail`. The legacy `sent` property returns null.

### Live commands

Every page command uses one authenticated `POST /commands/live` with
`{visual: {threadId, title, digest}, command, cwd, timeoutMs?}`. The client supplies
the mounted version. The gateway verifies its manifest and scope before each run.
Older pages need republication for commands. Older clients need an update.
Direct WebSocket `command/exec` callers must set `source` to `"direct"` in params.
`rc-gateway rpc` supplies it automatically.

The response body is a sequence of frames with one kind
byte, a big-endian 32-bit length and the payload. Kind 0 is an empty keepalive
every five seconds, 1 stdout, 2 stderr, 3 the exit code as a big-endian 32-bit
integer and 4 an error message. The stream ends after 3 or 4. A refusal before
the stream starts is JSON, `{error}`, with status 400, 403, 500, 502 or 503. A 404 means the gateway
predates live commands.

The connection is the command's lifetime. Closing it kills the process group.
Each command has its own Codex connection, so a page that reads slowly holds back
its own command and nothing else; no layer buffers without a bound or drops
output. A reader that waits 30 seconds without even a keepalive has lost the host
and fails; a page that pauses reading does not. A client that vanishes without
closing, such as a phone that leaves the Wi-Fi, ends its command when TCP gives
up on it. Codex discards output still queued two seconds after a process exits, so
the gateway runs the command under a small shell wrapper that ends both streams
with a random marker and waits for the gateway to have read it. A host runs at
most 32 live commands and journals each as `live_command` with its program,
directory, duration, bytes and outcome. A planned restart ends them, and so does
revoking the installation that started them. `timeoutMs` includes the time the page
takes to read the output, so exit code 124 can mean that the page got only part of it.

The native app reads the stream on a `GatewayRoutes` command session over any
route and never resends a command that may have reached the gateway. The browser
uses the bridge's `commands/live` route and allows four per tab, which leaves
connections for the rest of the client. The host stops commands when the page
is released, when the viewer's
app goes to the background and when the browser tab is hidden. `run` then rejects
with an `AbortError`, as does a live command started while hidden. The bridge
marks its own cancellations, so only they are left out of the reported script
errors. A `run` with a signal but no callback collects its output and keeps the
limits of a plain `run`.

### Microphone consent

Inline and expanded native visuals share one microphone-only choice on this
device across hosts, windows, versions, reconnects and relaunches. The first
eligible request asks about all interactive visuals. **Allow** lets any visual
start recording and transmit audio when shown, including through scripts loaded
into the document. **Don’t Allow** denies subsequent microphone-only requests.
Requests during load wait for the page to appear. Canceling a prompt or
retiring its page saves nothing. Another visible page waiting for the choice
can then present it. Change the choice in
Settings → Interactive Visuals → Microphone (General on Mac). Leaving Allow
reloads pages that received a grant to clear WebKit’s cached permissions.

The workspace owns this choice in local defaults outside preference sync.
Using the OS permission alone would extend an existing dictation grant to
visuals. Sharing an origin would mix storage across versions. Instead, the
WebKit policy matches the requester and main frame to the exact version’s
HTTPS origin and checks live visibility before granting. The system can
still ask for app access or deny it. While Voice Mode is active, RemoteCoder
denies microphone-only decisions that WebKit sends it. Starting Voice Mode
does not interrupt existing recordings or invalidate WebKit’s cached grants.
Camera, combined camera and microphone, motion and orientation use
normal WebKit consent. Previews and background preparation deny sensor access.

An inline page stays mounted through system prompts and retires on background.
Request access from a user action, handle denial and stop tracks when finished.
For example, call
`navigator.mediaDevices.getUserMedia({audio: true})` from a Talk button.
Each version has its own HTTPS origin. Blob AudioWorklets and secure WebSockets
use standard web APIs. The sandbox allows dialogs, file inputs and pointer lock.
External links open outside the visual. A navigation cannot replace the main
document and inherit its command bridge.

The [web client](web-parity.html#WP-072) uses an opaque sandbox origin, which
prevents direct media capture. Feature-detect media APIs before offering them.

## State RPCs and storage

`host/info.visualState` advertises support. `visual/state/read` takes
`{threadId,title}`. `visual/state/write` takes `{threadId,title,json}` where
`json` is JSON text. Both return `{title,revision,json,path}`, using revision
zero and a missing value encoded as null for confirmed absence. A saved JSON
null has a positive revision and returns the string `"null"`.

Each accepted write advances the revision and broadcasts the transient
`visual/state/changed {threadId,title,revision}` pointer. Interested clients
read the value separately. The app's cache keeps up to 64 visuals, dropping
least recently used entries without live listeners. It buffers one newest
change per listener and discards its known values on disconnect, then refreshes
live listeners on reconnect. The app carries JSON text through to WebKit.
Each live page's script parses its own value.

The gateway owns a mode-0600 file for each visual:
`~/.remote-coder/visual-state/<sha256 of thread ID>/<first 32 hex of sha256 of title>.json`.
It stores schema version, exact title, advisory publication count, revision,
timestamp and value. Writes replace the whole value with last-writer-wins
ordering. Existing records can be updated after the limit of 64 records per
conversation. Values are limited to 256 KiB and files to 256 MiB per host in
total. At capacity, growth is refused and existing values stay intact.
Invalid titles and JSON return `-32602`, capacity returns `-32001` and
unavailable state returns `-32603`. Forks copy state before announcing the new
conversation. A failed copy is journalled and the fork proceeds without state.
Conversation deletion removes its records and lock files.

## Message context

The ordinary text input on send, steer and queue can carry up to four
`remotecoder_visual_v1` blocks. The opening tag has a decimal `bytes` attribute
counting the UTF-8 bytes of the one-line JSON body. Closing and opening tags
are separated from that body by newlines.

```text
<remotecoder_visual_v1 bytes="140">
{"title":"Plan","version":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","open":true,"sent":false,"pins":[],"errors":[]}
</remotecoder_visual_v1>
```

A block describes an open visual, a page send or save, a fix request, or pins
on the draft. A pin object contains `n`, `label` and `selector`. There are
at most nine pins per visual, with labels limited to 80 characters, and up to
five errors of at most 500 UTF-8 bytes each. Errors are included when a visual
was otherwise touched. A known saved value adds `state: {revision,path}`. Question
replies can carry those facts after the answer envelope. Only composed messages
carry the draft’s pins.
Pins determine which version the block names when they refer to an older
version. Context clears when the send is accepted locally. Recall and sent
message edits restore the user's text. Editing a queued message restores its
text and pins to the draft. When the gateway lacks the capability,
the client sends ordinary text without context and rejects state calls.

## Document ownership and offline reads

`HTMLVisualDocumentStore` and its verified cache resolve immutable bytes by
physical host and digest. A cached document can reopen without a network
connection. Missing documents and saved state have independent lifetimes.
`VisualCatalog` owns history projection. Each window's `VisualViewerModel`
owns selection and `VisualTouches` owns recent context. Draft attachments
own pins.

## Visibility, interaction and cached geometry

`HTMLVisualRenderer` owns bounded page admission and the snapshot, height and
raster caches keyed by renderer version, digest, width and theme. Inline and
viewer surfaces own one WebKit page each, and the viewer consumes a live
slot. The transcript hands off to the existing still capture during motion and
the viewer's cover hides the transcript on iOS. State changes stay off the
transcript publication path.

## Readiness and background preparation

Each screen's `HTMLVisualPreparation` uses the existing bounded preparation,
geometry and raster budgets. A preparation page is read-only and unavailable
to the bridge. Preparation does not delay conversation opening. On iPhone a newly visible inline
page starts as soon as the row and visual are both in view before the first
scroll. Later scroll arrivals keep the settling delay. Cached pixels cover
startup while the live page loads its own saved state. Pages stay with their
original surface and lose access to state and commands on a conversation switch.
