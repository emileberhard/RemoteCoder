# Native release ownership

The canonical migration preserves app/extension identities, iOS/macOS 27 floors,
package revisions, entitlements, public contributor isolation, fleet delivery and
planned gateway recovery. It removes project generation and Fastlane without
moving product sources or changing runtime behavior.

The committed JSON Xcode project owns target membership and schemes. Synchronized
folders discover new Swift files. Mac exclusions remain explicit for iOS-only
files. Shared subsets compiled by extensions retain explicit membership. Plists
live in Config/InfoPlists; private local configuration stays ignored by filename.

Public CI checks native source rules before scheduling Apple builds. Each
successful job records its input key immediately so later pushes can reuse
a result without waiting for unrelated work. A marker from a fork, a failed
or unfinished job, or an unavailable lookup cannot skip a check.

A release candidate gets a draft pull request when its review starts, so hosted
CI runs beside the review. The tag follows green main CI, which reuses the lanes
the pull request already passed on the same inputs.

Hosted CI compiles the iOS app and both test schemes for the generic simulator
and never boots one. From 2026-12-17 to 2026-12-22 the hosted simulator run hung
or lost its runner in 20 of 49 `apps-ios` jobs, once after every test had passed,
and no other lane lost a runner. The private build host runs those suites: it
boots the simulator and waits for readiness before launching its concurrent
lanes. Deferring first boot until test execution there failed to launch the app
under concurrent load. The build-only path needs no running simulator.

A tag starts two public workflows.
`Delivery` hands the admitted tag to private delivery at once and has no
concurrency group, so a newer tag's handoff never queues behind an earlier
release's store track; the private workflow serializes delivery and re-admits
the tag. `Release` admits
the exact green main commit before exposing signing credentials. Admission
has a 90-minute bound covering runner queueing and the longest CI job
(60 minutes). A failed CI verdict ends the wait early. A newer tag cancels the
older run through the shared concurrency group, so an overtaken release ends
cancelled instead of failed. Never rerun an overtaken release: GitHub applies the
same cancellation to reruns, so it would stop the newer one before being refused
itself. Every upload and store change still rechecks the tag and fails if it is
no longer the highest. It reserves
one ASC build number shared by both platforms and persists
one reservation artifact per run. Archives, verified exports and signed entitlement
checks run on hosted macOS. This keeps public repositories free of personal
runners and avoids billed hosted builds in the private deployment repository.

The private workflow independently checks tag identity, main ancestry, ordering,
the public release run and the commit's green main CI. It repeats none of those
checks: the gateway deploy, the Linux host and the direct apps start together as
soon as the tag is admitted. The operator's release command waits for the same CI
result before it creates the tag, and runs `just simulator-suites` beside that wait
when app inputs changed since the last release, so a failure shows before the tag.
Repeating the checks on the operator's hosts after the tag took 5 to 15 minutes and
held back the gateway deploy. Only the private workflow may use personal runners. The Linux lane uses a private
runner and the public `scripts/build-linux-host.py` bundle contract: one native
gateway, the target-approved complete Codex package, the verified Claude
executable, licenses and the user systemd unit. The tag supplies the same version
and source identity as the Apple artifacts. The operator retains immutable
archives, admits deployment and owns ingress, credentials, supervision and exact
provider recovery. Linux Codex packages require the distribution-maintained
bubblewrap executable and contain no bundled fallback.

Mac gateway build/deploy uses the existing installer and exact-turn recovery. A separate job
archives the same admitted commit locally for ad hoc iOS and Developer ID Mac
delivery, using the local signing keychain, existing cache/capacity leases and
four-job host cap. The tag is the version in both paths. Direct delivery keeps
the existing monotonic semver-derived build numbers; hosted App Store builds use
the ASC reservation. Neither path depends on the other's build numbers.

The release cache publishes the direct artifacts and dSYMs for fleet catch-up.
The gateway deploy and the direct deliveries may finish in either order: a
delivered platform joins the publication when the gateway publishes, or
attaches to it afterwards.
The Mac direct completion marker replaces the old App Store package as the
publication boundary. Existing releases through 3.73.0 keep their old package
marker so retained signed cache entries remain readable. Both paths verify
source/version/build stamps, signatures and required entitlements before delivery.

The app has no minimum gateway release-version gate. The existing protocol and
capability compatibility remains authoritative, so app upload and gateway deploy
run independently. The public workflow publishes the GitHub release after both platforms finish
store preparation, using its own contents-write job token. The public release
has no uploaded assets. A retry verifies an existing published release's title
and notes, skips it on a match, and fails on a mismatch; it never edits a
published release. The private run ends after direct delivery, triggering
MacBook catch-up independently of Apple processing. An install, upload,
processed build, store preparation, fleet catch-up and user acceptance remain
separate outcomes.

A same-run retry restores the build reservation. The template's upload fence
checks whether any earlier run attempt started the platform's upload step before
configuration, archive or export. An already-uploaded platform skips all that work. A
later attempt checks ASC for the exact reserved identity for up to 15 minutes;
when an upload started but Apple exposes no matching build, it stops for
reconciliation instead of uploading again. Artifacts expire after bounded retention; an expired reservation
is not permission to upload that release again. A code change requires the next
patch tag. Published tags never move.

RemoteCoder has never been submitted to the App Store. Its editable iOS and Mac
1.0 drafts become the tag version with manual release. Before the first release, noneditable versions are preserved. Existing screenshots and internal TestFlight distribution
policy are preserved because this repository has no screenshot capture source.
Once the app has a release, the pipeline submits each version for App Review;
it never presses Release.

Rejected alternatives: putting cloud signing on the Mini uses its installed
Distribution certificate and defeats cloud signing; putting hosted archives in
the private repository multiplies billed minutes. Transferring hosted archives
would avoid the local archives, but GitHub artifact downloads require an Actions
read credential for the public repository. Archive transfer would require another permission boundary. Keep the established independent direct builds; revisit archive transfer only
if measured Mini build time justifies that credential boundary. No new token,
permission or runtime protocol change is required. The private publication token
has no remaining consumer and is retained unused until separately authorized removal.

Every resumable signing, upload, store-update and release-publication boundary
rechecks remote tag identity, main ancestry and highest-version ordering. Full
public reruns restore the private run ID returned by dispatch from a same-run artifact,
paired with version, commit and the explicit public-run input;
private failures are retried in that existing run. An earlier dispatch attempt
without a receipt requires reconciliation and cannot dispatch again blindly. Run
titles are presentation only. The receipt reuses the existing release-state
artifact owner and needs no additional cross-repository token permission. Main
CI uses a distinct group per pushed SHA and never cancels an admitted commit
when a newer push arrives. The explicit `gateway-release` build kind builds its binary
and checks runtime approval without repeating the gate's fmt, clippy or tests.
Retained gateway copies are signature/identity checked before reuse; new copies
are verified under a .partial sibling and renamed before deployment.

## Deferred product observation

On iPhone Duo / iOS 27.1,
`RemoteCoderTests/TranscriptScrollRenderingTests/aShortReplyUnderATallComposerShowsNoJumpControl()`
renders a jump-to-latest control beneath a short reply when the fixture's composer
is 400 points tall. The view is 466 × 678 points and its adjusted transcript
viewport is 175.67 points tall. The control is visible in the
[captured screenshot](images/duo-27.1-short-reply-jump-control.png) from
[the hosted test failure](https://github.com/emileberhard/RemoteCoder/actions/runs/40565329077).
Product Swift is unchanged from 3.73.0; the old Tuist project has not been tested
on this device/runtime combination. Keep this as separate product work after
the migration. The migration retains all 70 checks on the existing iOS 27.0
baseline rather than changing jump-control behavior.

The precreated hosted iPhone 18 Pro / iOS 27.0 also timed out on
`RemoteCoderTests/ChatHistoryReadTests/aPageReadThatOutlivesInvalidationLeavesTheReplacementSessionEmpty()`
in [both attempts of the baseline run](https://github.com/emileberhard/RemoteCoder/actions/runs/40569114222).
Each attempt passed 69 of 70 tests; the first history fixture reported localhost
WebSocket timeouts. The cause is not established. The same seven history tests
and two jump-control tests passed on the existing iPhone 17 Pro / iOS 27.0
worker.
