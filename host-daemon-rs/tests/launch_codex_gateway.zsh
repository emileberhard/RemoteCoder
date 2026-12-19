#!/bin/zsh
set -euo pipefail
trap 'print -u2 -r -- "Gateway launcher fixture failed at line $LINENO"' ZERR

readonly repo_root="${0:A:h:h:h}"
mkdir -p "${repo_root}/host-daemon-rs/target"
readonly scratch="$(mktemp -d "${repo_root}/host-daemon-rs/target/launcher-fixture.XXXXXX")"
trap 'rm -rf "${scratch}"' EXIT
export SSL_CERT_FILE="${scratch}/host-ca.pem"
touch "${SSL_CERT_FILE}"
export HOME="${scratch}/home"
readonly install_dir="${HOME}/localbin/remote-coder-gateway"
readonly env_file="${HOME}/.remote-coder/codex-gateway.env"
readonly arguments="${scratch}/arguments"
readonly ssl_cert_file="${scratch}/ssl-cert-file"
readonly launch_state="${HOME}/.remote-coder/gateway-launch-state"
mkdir -p "${install_dir}" "${env_file:h}"
cp "${repo_root}/host-daemon-rs/scripts/launch-codex-gateway.zsh" "${install_dir}/launch-codex-gateway"
cat >"${install_dir}/remote-coder-codex-gateway" <<EOF
#!/bin/zsh
print -r -- "\${*}" >${(q)arguments}
print -r -- "\${SSL_CERT_FILE:-}" >${(q)ssl_cert_file}
EOF
touch "${env_file}"
chmod 755 "${install_dir}/launch-codex-gateway" "${install_dir}/remote-coder-codex-gateway"

"${install_dir}/launch-codex-gateway"
[[ "$(<"${arguments}")" == "--env-file ${env_file}" ]]
[[ "$(<"${ssl_cert_file}")" == "${SSL_CERT_FILE}" ]]
[[ -f "${launch_state}/last-started-at" ]]

mkdir "${scratch}/clock"
cat >"${scratch}/clock/date" <<'EOF'
#!/bin/zsh
[[ "$*" == "+%s" ]] || exit 1
print 100
EOF
cat >"${scratch}/clock/sleep" <<'EOF'
#!/bin/zsh
print -r -- "$*" >>"${0:h}/delays"
EOF
chmod 755 "${scratch}/clock/"{date,sleep}
relaunch() {
  PATH="${scratch}/clock:${PATH}" RC_CODEX_GATEWAY_RESTART_BACKOFF_SECONDS=5 "${install_dir}/launch-codex-gateway"
}

print -r -- "planned-generation" >"${launch_state}/planned-handoff"
print 98 >"${launch_state}/last-started-at"
relaunch
[[ ! -e "${scratch}/clock/delays" && ! -e "${launch_state}/planned-handoff" ]]
[[ "$(<"${launch_state}/last-started-at")" == 100 ]]

print 98 >"${launch_state}/last-started-at"
relaunch
[[ "$(<"${scratch}/clock/delays")" == 3 ]]

readonly lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
readonly fixture_identifier="com.remote-coder.launcher-fixture.$(uuidgen)"
readonly first_bundle="${scratch}/first version/RemoteCoderGateway.app"
readonly second_bundle="${scratch}/second version/RemoteCoderGateway.app"
trap 'for fixture_bundle in "${first_bundle}" "${second_bundle}"; do "${lsregister}" -u "${fixture_bundle}" >/dev/null 2>&1 || :; done; rm -rf "${scratch}"' EXIT
for fixture_bundle in "${first_bundle}" "${second_bundle}"; do
  mkdir -p "${fixture_bundle:h}"
  cp -R "${repo_root}/host-daemon-rs/RemoteCoderGateway.template" "${fixture_bundle}"
  mkdir -p "${fixture_bundle}/Contents/MacOS"
  plutil -replace CFBundleIdentifier -string "${fixture_identifier}" "${fixture_bundle}/Contents/Info.plist"
done
cp /usr/bin/true "${first_bundle}/Contents/MacOS/remote-coder-codex-gateway"
cp /usr/bin/false "${second_bundle}/Contents/MacOS/remote-coder-codex-gateway"
codesign --force --sign - --timestamp=none "${first_bundle}" "${second_bundle}"
"${lsregister}" -f "${second_bundle}"

registered_fixture_bundles() {
  /usr/bin/osascript -l JavaScript - "${fixture_identifier}" <<'JXA'
ObjC.import('AppKit');
function run(arguments) {
  const urls = $.NSWorkspace.sharedWorkspace.URLsForApplicationsWithBundleIdentifier(arguments[0]);
  const paths = [];
  for (let index = 0; index < Number(urls.count); index++) {
    paths.push(ObjC.unwrap(urls.objectAtIndex(index).path));
  }
  return paths.join('\n');
}
JXA
}

wait_for_fixture_registration() {
  local bundle="$1" registered
  local -i deadline=$(( SECONDS + 60 ))
  while true; do
    registered="$(registered_fixture_bundles)"
    if (( ${${(f)registered}[(Ie)${bundle}]} )); then
      return 0
    fi
    if (( SECONDS >= deadline )); then
      print -u2 -r -- "Expected ${bundle} among registered fixture bundles: ${registered}"
      return 1
    fi
    sleep 0.1
  done
}

wait_for_fixture_registration "${second_bundle}"
ln -sf "${first_bundle}/Contents/MacOS/remote-coder-codex-gateway" "${install_dir}/remote-coder-codex-gateway"
print -r -- "planned-generation" >"${launch_state}/planned-handoff"
"${install_dir}/launch-codex-gateway"
wait_for_fixture_registration "${first_bundle}"

ln -sf "${second_bundle}/Contents/MacOS/remote-coder-codex-gateway" "${install_dir}/remote-coder-codex-gateway"
print -r -- "planned-generation" >"${launch_state}/planned-handoff"
if "${install_dir}/launch-codex-gateway"; then
  echo 'Gateway launcher did not execute the selected second binary' >&2
  exit 1
fi

if (unset SSL_CERT_FILE; "${install_dir}/launch-codex-gateway") >"${scratch}/ca-policy.err" 2>&1; then
  echo 'missing inherited CA policy was accepted' >&2
  exit 1
fi
grep -F 'SSL_CERT_FILE must inherit a readable CA bundle' "${scratch}/ca-policy.err" >/dev/null
if SSL_CERT_FILE="${scratch}/missing-ca.pem" "${install_dir}/launch-codex-gateway" >"${scratch}/ca-policy.err" 2>&1; then
  echo 'unreadable inherited CA policy was accepted' >&2
  exit 1
fi
grep -F 'SSL_CERT_FILE must inherit a readable CA bundle' "${scratch}/ca-policy.err" >/dev/null

echo 'Gateway launcher inherits the host CA bundle and supplies planned restart policy'
echo 'Gateway launcher registers and runs the selected signed bundle'
