# Build the matched Codex runtime

RemoteCoder uses the public Apache-2.0 [Codex fork](https://github.com/emileberhard/codex). A stock upstream binary does not implement all of RemoteCoder's history, authentication and restart contracts. The exact source is each target’s `sourceCommit` under `runtimeTargets` in [compatibility.json](compatibility.json); a newer fork `main` is not automatically the matched runtime.

The macOS bootstrap is a source build on an Apple Silicon Mac. Install the Xcode version in `.xcode-version`, Rust/rustup, Python, uv and just. Run the following from the RemoteCoder checkout:

```sh
git clone https://github.com/emileberhard/codex.git ../remotecoder-codex
python3 - <<'PY'
import json
import subprocess
from pathlib import Path
commit = json.loads(Path("docs/codex/compatibility.json").read_text())["runtimeTargets"]["aarch64-apple-darwin"]["sourceCommit"]
subprocess.run(["git", "-C", "../remotecoder-codex", "checkout", "--detach", commit], check=True)
PY
RC_GATEWAY_BUILD_HOST=local just codex-runtime-build ../remotecoder-codex "$HOME/.local/share/remotecoder/codex-package"
just codex-runtime-approve "$HOME/.local/share/remotecoder/codex-package"
```

The builder installs the fork's pinned Rust toolchain through rustup as needed, verifies the pinned OpenAI V8 archive, resolves the checksum-pinned ripgrep distribution, and produces the complete package: `bin/codex`, its `bin/codex-code-mode-host` and `bin/codex-exec-server` siblings, `codex-path/rg`, package metadata, LICENSE, NOTICE and LICENSES. Keep this layout intact. The built package may have different executable hashes from the maintainer's build; approval records the actual local bytes while retaining the exact source/version identity.

Sign in with your own account and create the gateway configuration:

```sh
"$HOME/.local/share/remotecoder/codex-package/bin/codex" login
python3 host-daemon-rs/scripts/setup.py --codex "$HOME/.local/share/remotecoder/codex-package/bin/codex"
```

Then continue with the gateway README's build and startup instructions. The setup helper creates a private gateway token and refuses to overwrite an existing environment. This bootstrap does not require the maintainer's router, hostnames, configuration repository, signing identities or deployed runtime paths.

Do not replace executables or the current package directory under a running daemon. The transactional installer owns exact interruption, recovery, activation and rollback. Maintainer deployments follow the private [RemoteCoder-deploy operations entrypoint](https://github.com/emileberhard/RemoteCoder-deploy/blob/main/AGENTS.md).

Each target approval also records `runtimePackageSHA256`, covering package resources, notices and executable modes. A tagged release resolves that exact fingerprint from the build owner’s bounded immutable package cache and retains a verified copy inside its versioned release cache before compiling or deploying. Missing packages fail early; build-cache eviction cannot remove the release’s retained package. Source/version and executable-hash checks remain mandatory.

The supported targets are `aarch64-apple-darwin` and `x86_64-unknown-linux-musl`. Gateway builds select the approval from their target OS and architecture; the Linux GNU gateway uses the musl Codex package. There is no cross-target fallback.

On Linux, install distribution-managed bubblewrap 0.12.0 or newer and use the
fork package builder's `--system-bwrap` mode with its pinned native musl/V8
toolchain. The package records `linuxSandbox: "system"` and contains no bundled
bubblewrap. Codex uses its supported PATH lookup and capability probe; a missing
or unsuitable system executable fails sandbox creation. Keep `/usr/bin` on the
service PATH. The distribution owns bubblewrap security updates, independently
of the immutable Codex package. The Linux host bundle is built and safely
verified by `scripts/build-linux-host.py`; service installation, private HTTPS
ingress and acceptance belong to the operator.

`protocolSourceCommit` owns the common wire and database contract. A target-only source patch must descend from that commit; approval requires `--source-dir` and permits only explicitly listed process-identity or Linux packaging paths to differ. Protocol or migration changes move the common pin and all targets together. Run Linux package approval on Linux, because approval executes the package against the adoption schema pins. `codex-runtime-approval export --target <target>` emits a flat record for on-host verification; installed immutable records retain their existing format.

For a common source move, run `scripts/codex-runtime-approval evaluate --package <package> --output <receipt>` natively for every target, then `scripts/codex-runtime-approval apply-set --receipt <mac-receipt> --receipt <linux-receipt> --protocol-source-commit <commit> --source-dir <fork-checkout>`. The atomic update rejects missing targets, mixed versions, changed adoption pins or different database migrations before writing any approval.

The checked-in source pins and hashes describe exact matched runtimes. Host-specific acceptance, installed paths and private configuration are operator records outside this repository.

The matched identity also includes `chatgptChromeExtension` beside `chatgptBuild`:
the original Web Store extension ID, version and raw CRX SHA-256. Chrome must not
advance it independently of the approved app's Computer Use runtime. Maintainers
stage the unchanged signed CRX and immutable update feed, then apply and verify
a dedicated managed Chrome policy per Mac through RemoteCoder-deploy's extension
owner in the same upgrade. The policy force-installs this extension, overrides
its update URL and sets its minimum version to the pin. A new app or extension
pair requires live Chrome creation and reacquisition through the bridge on both
Macs. No official app, extension bundle or Chrome preferences are patched.
Self-hosters own their browser-management policy; the gateway's public bootstrap
does not require the maintainer's MDM or hosting.

Before reversing to a runtime without `dictationAudioV1`, fence admission
and finish or remove queued dictated messages on the supporting runtime.
Resolve accepted turns there before switching. The rollback guard checks
the managed home and `CODEX_SQLITE_HOME`. Check any separate `sqlite_home`
in Codex configuration manually. An older queue reader cannot dispatch
`DictatedUserInput` safely. Never rewrite queue rows to force a downgrade.

Linux deployment uses service-free `runtime activate-prepared` and
`runtime restore-prepared` after its service owner has verified shutdown. The
runtime owns package validation, stopped-generation identity and durable swap;
the service owner starts the regular gateway and verifies that exact recovery
generation before `runtime commit`. A retry of the same pending candidate keeps
its source rollback identity. A committed runtime downgrade requires a new
source-approved release. The canonical executable is `current/bin/codex` on both
platforms.
