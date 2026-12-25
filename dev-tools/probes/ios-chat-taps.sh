#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 6 || $3 == "$5" || ${4%%|*} == "${6%%|*}" ]]; then
    echo 'Usage: ios-chat-taps.sh SIMULATOR_UDID BUNDLE_ID FIRST_HOST "UUID|THREAD" SECOND_HOST "UUID|THREAD"' >&2
    exit 2
fi

device() { agent-device "$@" --session "chat-taps-$$"; }
select_chat() {
    device wait 'id=open-conversations hittable'
    device press id=open-conversations
    device wait "id=\"conversation-row-$2\" hittable"
    device press "id=\"conversation-row-$2\""
    device wait "id=active-host label=\"Running on $1\" hittable"
}

xcrun simctl get_app_container "$1" "$2" app >/dev/null
trap 'device close' EXIT
device open "$2" --platform ios --udid "$1" --no-snapshot
select_chat "$3" "$4"
select_chat "$5" "$6"
select_chat "$3" "$4"

device wait 'id=conversation-reasoning-control value=High'
device press id=codex-composer-input --settle
device keyboard status --json | jq -e '.data.visible'
device press id=conversation-reasoning-control
device wait id=conversation-reasoning-slider
device keyboard status --json | jq -e '.data.visible'
device press id=close-reasoning-slider
device wait absent id=conversation-reasoning-slider
device gesture drag id=conversation-reasoning-control id=active-host 400
device wait absent id=conversation-reasoning-slider
device wait 'id=conversation-reasoning-control value=High'
device keyboard status --json | jq -e '.data.visible'
