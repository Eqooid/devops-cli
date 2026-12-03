#!/usr/bin/env bash
set -euo pipefail

worker=$1
fixture=$(mktemp -d /dev/shm/devops-t24.XXXXXXXX)
target="$fixture/app's [1]"
secret_file="$fixture/env [prod]"
trap 'rm -f -- "$target/.prior-state" "$secret_file" "$fixture/link"; rmdir -- "$target" "$fixture"' EXIT
mkdir -- "$target"
printf 'fixture environment contents\n' > "$secret_file"
checksum=$(sha256sum < "$secret_file")
filesystem=$(stat -f -c %i -- "$target")

probe() {
    bash "$worker" "$1" "$2" "$3" bash '' "$secret_file"
}

result=$(probe "$target" First no)
grep -qx 'DEVOPS_PREFLIGHT Ubuntu OK' <<< "$result"
grep -qx 'DEVOPS_PREFLIGHT Destination Present' <<< "$result"
grep -qx 'DEVOPS_PREFLIGHT FirstState Empty' <<< "$result"
grep -qxE "DEVOPS_PREFLIGHT Storage OK [0-9]+ [0-9]+ $filesystem" <<< "$result"
grep -qx 'DEVOPS_PREFLIGHT Runtime OK' <<< "$result"
grep -qx 'DEVOPS_PREFLIGHT Environment.1 OK' <<< "$result"
[[ $result != *'fixture environment contents'* ]]

result=$(probe "$target/sub/child" First yes)
grep -qx 'DEVOPS_PREFLIGHT Destination Creatable' <<< "$result"
grep -qx 'DEVOPS_PREFLIGHT FirstState Absent' <<< "$result"
grep -qxE "DEVOPS_PREFLIGHT Storage OK [0-9]+ [0-9]+ $filesystem" <<< "$result"
[[ ! -e $target/sub ]]

result=$(probe "$target/sub" Update no)
grep -qx 'DEVOPS_PREFLIGHT Destination Missing' <<< "$result"

ln -s -- "$target" "$fixture/link"
result=$(probe "$fixture/link" First no)
grep -qx 'DEVOPS_PREFLIGHT Destination Unsafe' <<< "$result"

printf 'state to preserve\n' > "$target/.prior-state"
result=$(probe "$target" First no)
grep -qx 'DEVOPS_PREFLIGHT FirstState Occupied' <<< "$result"
[[ $(sha256sum < "$secret_file") == "$checksum" ]]
[[ $(cat "$target/.prior-state") == 'state to preserve' ]]
printf 'Deployment preflight worker fixtures passed.\n'
