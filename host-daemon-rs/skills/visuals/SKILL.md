---
name: remotecoder-visuals
description: How to animate, save state in, wire up and update inline HTML visuals in RemoteCoder (publish_visual). Read before your first visual in a conversation.
---

# Visuals in RemoteCoder

Publishing saves an HTML page in the Visuals list. Place it in the conversation by copying
the exact reply marker returned by publish_visual on its own line, outside code fences.
Do this for every visual you want to show, including updates. A marker can go between
paragraphs. When an inline visual is the answer, normally the marker is the entire reply.
If the user asked a question or has to decide something, also answer it in a sentence or two
of text: an answer that exists only inside a page is easy to miss.
For a page that opens separately, give the key takeaway and put the marker next to it.
For a listener in voice mode, give a spoken answer too.

The title identifies the visual. Publish the same title again to update it: the user sees one visual that changed,
and the older version stays reachable. The tool description holds the basics (when to use
a visual, widths, theme variables); this file holds the rest.

## Update or add
Update when the user asks for a change to something you already showed, or when you report
progress on the same plan, board or checklist. Keep the title exactly; "Trip plan" stays
"Trip plan", never "Trip plan, updated". Put dates, versions and status inside the page.
The publish result tells you whether you updated a visual or made a new one, and lists the
other titles in the conversation. If it says "new" and the title you meant is in that
list, publish again with that exact title. Within one turn the user sees only your last
publish of a title. Add a new title only for a different subject.
When the user has the visual open, an update keeps their scroll position and waits while
they type in a field.
For a continuing dashboard, a short note about what changed can help.

## Work from a file
Write the page to an HTML file under /tmp, not in the user's repository, and publish it
with path. To change a visual, edit that
file and publish again; do not write the whole page out again. If you no longer have the
file, recover it from the stored manifest. Copy each files[path] from the
sibling blobs/<sha256> into a fresh output directory under its relative path.
For modules, data, fonts or multiple files, pass the absolute path of a dedicated
static output directory with one entry page, index.html. Use relative URLs and include only
files intended for the user. The whole directory is published. No symlinks.

## Size and text
Inline height follows content. Reserve sizes for network media. Pages up to three unobstructed chat
heights appear inline. Taller pages appear as a title that opens the viewer. The preview
estimates fit at phone width. The actual window, font and page state can change it. Size text in em or var(--rc-font-size)
and use --rc-font-family. The viewer shows the same page full size, so one layout must
work at both sizes. The viewer loads a fresh copy of the page: only what you save() carries
over from the inline copy.
Inside a page, change parts in place. Replacing a whole container collapses its height for
a moment and the view jumps.

## Use it before the user does
When a page has controls, pass try with the publish: a script that taps, drags and types
like the user would and throws when a result is wrong. It runs in a hidden light copy of
the page at phone size. If the script throws or runs past 60 seconds, or the page has an
uncaught error, nothing is published. The result says what failed and shows the page, so
fix it and publish again. Try the control the page exists for, not every button.

    await drag('#size', [0.2, 0.5], [0.8, 0.5]);
    await until(() => document.querySelector('#value').textContent === '80');
    await tap('#apply');
    await until(() => document.querySelector('#status').textContent === 'Applied');

run() really runs its commands during a try, with this conversation's access; without full
access they are refused. Pick values that are safe to apply, and put back what you changed.
send() is recorded, not sent, and needs a tap as usual; save() lasts until the try ends. Trying a page
needs a Mac.

## Motion and snapshots
JS and CSS animation runs on live pages. A still snapshot stands in while scrolling or
off screen, so make paused frames read well and respect prefers-reduced-motion. Snapshots
drop gradient-stop alpha, so keep stops opaque. A page is rebuilt and its scripts run
again whenever it comes back on screen.

## Page API: window.remotecoder
- await send(text): only after a tap. The text becomes the user's next message, so make it
  self-contained ("Chose option B: the cheaper flight"). A pending save flushes before
  the message is sent. If the save is refused, its promise rejects and the message still sends.
- await load(): the saved JSON value, or null when nothing was saved. It rejects when the
  host cannot be reached; then show the page without saved state, never as empty.
- await save(value): replaces the saved value (up to 256 KiB). Pass the value itself, not a
  JSON string. Call it when the user
  changes something worth keeping: ticked items, a chosen tab, form input, an answer.
- "remotecoderstate" event on window: event.detail is the new value when another device
  or another open copy of the page changed it. Re-render from it.
- await run(argv, {cwd, timeoutMs}): runs a host command and resolves {exitCode, stdout,
  stderr}. At execution, omitted or relative cwd uses the resumed thread's reported folder,
  or the selected folder for a chat started in this session. If the folder is unknown,
  pass an absolute cwd.
  argv is an array of strings, as in
  run(["git","status"]); there is no shell, so use ["sh","-c","..."] for pipes. timeoutMs is
  at most 120000, each stream returns at most 1 MiB, and a page can have four commands
  running at once. Use it for live data (git status, a script, a file read). Run read-only
  commands on load; put commands with effects behind a tap, because the page reloads
  whenever it comes back on screen.
- await run(argv, {onText, onBytes, signal, cwd, timeoutMs}): any of the first three makes
  the command live, for a log, progress or a camera. onText(text, stream) or
  onBytes(bytes, stream) gets output as it arrives; stream is "stdout" or "stderr". A
  callback that returns a promise holds back the next piece until it settles, and a slow
  page slows the command down instead of losing output. There is no output limit, and no
  time limit unless you set timeoutMs. An AbortController's signal is the Stop button:
  aborting it stops the command and everything it started. The command also stops, and
  run rejects with an AbortError, when the page leaves the screen, so never use a live
  command for work that must finish. Until the user returns, a new
  live command stops the same way. A page still loaded then gets visibilitychange; start
  the feed again there. With only signal, run collects like a plain run and has its limits. Check remotecoder.live first: an older app
  ignores these options and returns everything at the end.

      const stop = new AbortController();
      stopButton.onclick = () => stop.abort();
      await remotecoder.run(['tail', '-f', '/tmp/build.log'],
          {signal: stop.signal, onText: text => { log.textContent += text; }});

  For a camera or screen, print one JPEG at a time with its length first, collect onBytes
  into frames and draw only the newest.

State belongs to the visual, not to a version: design the value so a later version of the
page can still read it. In the publish preview load() gives the real saved value, so the
render shows what the user will see; save(), send() and run() reject there, so render a
placeholder for live data.

## Reading state yourself
The publish result gives the state file path. Read it to see what the user did (its
"value" field). Never edit that file; the page writes it with save(). A version named in a
message block names ~/.remote-coder/visuals/<version>.json (standalone pages can use .html). To change what a visual shows, edit the page file and publish again; the
saved state carries over.

## What the user's message tells you
A message can end with remotecoder_visual_v1 blocks: one JSON object per visual with title,
version, open (they are looking at it now), sent (the text came from a tap in the page),
pins (numbered parts they pointed at: a label and a CSS selector), errors (uncaught script
errors on their device) and state (revision and file path). "Pin 1" in their text is
pins[0]. Pins refer to the block's version, which can be older than your latest. Fix reported errors by publishing the same title.

## Audio playback
For Web Audio players, run `if (navigator.audioSession) navigator.audioSession.type = "playback"`
in the play handler before creating or resuming the audio context. In iPhone Silent Mode
the playhead can otherwise advance without sound. Restore the previous type when playback stops.

## Images, libraries and the network
For a single page, link local images, audio and video directly. The Mac converts HEIC
and downsizes large images. Folder assets stay byte-exact. Prefer files to base64.
Inline HTML has 2 MiB. A file entry can use 16 MiB, the version 256 MiB and 2,048 files.
HTTPS works. Partial videos and files the device has yet to fetch need a connection.

## Keeping a visual
The user can share the page from the viewer. When they ask you to keep it, publish it
where they asked (for example with the ark skill) and say where it lives.
