#!/usr/bin/env bash
set -euo pipefail
umask 077

worker=$(realpath -- "${1:-src/SSH/Remote/Backup/RemoteBackup.sh}")
fixture_parent=$(realpath -- "$HOME")
fixture=$(mktemp -d -- "$fixture_parent/.t23b-fixture.XXXXXXXX")
fixture_identity=$(stat -c '%d:%i' -- "$fixture")
cleanup_fixture() {
    [[ ${fixture%/*} == "$fixture_parent" && ${fixture##*/} == .t23b-fixture.???????? &&
        ! -L $fixture && $(stat -c '%d:%i' -- "$fixture") == "$fixture_identity" ]] &&
        rm -rf --one-file-system -- "$fixture"
}
trap cleanup_fixture EXIT
export DEVOPS_BACKUP_FIXTURE_HOME=$fixture
sed 's/\$HOME/\$DEVOPS_BACKUP_FIXTURE_HOME/g' "$worker" > "$fixture/worker.sh"
store=$fixture/.devops-cli-backups
restores=$fixture/.devops-cli-test-restores
id=0123456789abcdef0123456789abcdef
second=1123456789abcdef0123456789abcdef
restore=2123456789abcdef0123456789abcdef
first="$fixture/app files/config [prod]' ; \\ test"
other="$fixture/other/${first##*/}"
mkdir -p -- "${first%/*}" "${other%/*}" "$fixture/bin"
printf 'app fixture\n' > "$first"
printf 'config fixture\n' > "$other"

run() { bash "$fixture/worker.sh" "$@"; }
status() {
    local expected=$1
    shift
    local result
    result=$(run "$@")
    if ! grep -Fq "DEVOPS_BACKUP RESULT $(printf %s "$expected" | base64 -w0) " <<< "$result"; then
        printf 'Expected %s from %s. Received:\n%s\n' "$expected" "$1" "$result" >&2
        exit 1
    fi
    printf '%s\n' "$result"
}

status Success List '' '' '' >/dev/null
status Success Plan "$id" '' '1.2 rc' "$first" "$other" >/dev/null
[[ ! -e $store && ! -e $restores ]]
cat > "$fixture/bin/df" <<'SH'
#!/usr/bin/env bash
printf 'Avail IAvail\n0 0\n'
SH
chmod 700 "$fixture/bin/df"
(export PATH="$fixture/bin:$PATH"; status DestinationConflict Plan "$id" '' '' "$first" >/dev/null)
rm -- "$fixture/bin/df"
[[ ! -e $store && ! -e $restores ]]
status InvalidInput Create "$id" '' '' "$first" "$first" >/dev/null
ln -s -- "$first" "$fixture/link"
status InvalidInput Create "$id" '' '' "$fixture/link" >/dev/null
ln -s -- "${first%/*}" "$fixture/parent-link"
status InvalidInput Create "$id" '' '' "$fixture/parent-link/${first##*/}" >/dev/null
[[ ! -e $store && ! -e $restores ]]
ln -s -- "$fixture/bin" "$store"
status AccessRestricted Create "$id" '' '' "$first" >/dev/null
[[ -L $store && -z $(ls -A -- "$fixture/bin") ]]
unlink "$store"

status Success Create "$id" '' '1.2 rc' "$first" "$other" | grep -q 'DEVOPS_BACKUP INTEGRITY'
archive=$store/$id/archive
[[ $(stat -c %a "$archive/manifest.tsv") == 600 && $(stat -c %a "$store") == 700 ]]
cmp "$first" "$archive/files$first"
cmp "$other" "$archive/files$other"
status InvalidInput Plan "$second" '' '' "$archive/files$first" >/dev/null
status Success List '' '' '' | grep -q 'DEVOPS_BACKUP ENTRY'
status Success Verify "$id" '' '' | grep -q 'DEVOPS_BACKUP INTEGRITY'

# Inject a destination after the worker's initial check, at the actual mkdir.
cat > "$fixture/bin/mkdir" <<'SH'
#!/usr/bin/env bash
if [[ ${!#} == "$T23B_COLLISION" ]]; then
    /usr/bin/mkdir -m 700 -- "$T23B_COLLISION"
    printf 'existing data\n' > "$T23B_COLLISION/existing"
    exit 1
fi
exec /usr/bin/mkdir "$@"
SH
chmod 700 "$fixture/bin/mkdir"
(
    export PATH="$fixture/bin:$PATH" T23B_COLLISION="$store/$second"
    status DestinationConflict Create "$second" '' '' "$first" >/dev/null
    [[ $(cat "$T23B_COLLISION/existing") == 'existing data' ]]
)
(
    export PATH="$fixture/bin:$PATH" T23B_COLLISION="$restores/$id-$restore"
    status DestinationConflict Restore "$id" "$restore" '' >/dev/null
    [[ $(cat "$T23B_COLLISION/existing") == 'existing data' ]]
)
status DestinationConflict Restore "$id" "$restore" '' >/dev/null
status Success Restore "$id" "$second" '' | grep -q 'DEVOPS_BACKUP RESTORED'
destination=$restores/$id-$second/files
cmp "$first" "$destination$first"
cmp "$other" "$destination$other"
[[ $(stat -c %a "$destination$first") == 600 && $(stat -c %a "$restores") == 700 ]]
[[ $(cat "$first") == 'app fixture' && $(cat "$other") == 'config fixture' ]]

printf 'bad fixture\n' > "$archive/files$first"
status IntegrityFailure Verify "$id" '' '' >/dev/null
rm -- "$archive/files$first"
ln -s -- "$first" "$archive/files$first"
status IntegrityFailure Verify "$id" '' '' >/dev/null
rm -- "$archive/files$first"
cat "$first" > "$archive/files$first"
cp -- "$archive/manifest.tsv" "$fixture/original-manifest"
sed -i '1s/\t1\t/\t9\t/' "$archive/manifest.tsv"
status InvalidManifest Verify "$id" '' '' >/dev/null
status Success List '' '' '' | grep -q "$(printf %s InvalidManifest | base64 -w0)"
sed '2s|\tfiles/|\tfiles/../|' "$fixture/original-manifest" > "$archive/manifest.tsv"
status InvalidManifest Verify "$id" '' '' >/dev/null
sed '2s/^[0-9][0-9]*/9223372036854775808/' "$fixture/original-manifest" > "$archive/manifest.tsv"
status InvalidManifest Verify "$id" '' '' >/dev/null
cat "$fixture/original-manifest" > "$archive/manifest.tsv"
sed -n '2p' "$fixture/original-manifest" >> "$archive/manifest.tsv"
status InvalidManifest Verify "$id" '' '' >/dev/null
cat "$fixture/original-manifest" > "$archive/manifest.tsv"

cat > "$fixture/bin/dd" <<'SH'
#!/usr/bin/env bash
/usr/bin/dd "$@" || exit
case "$T23B_COPY" in
    fail) exit 1 ;;
    change) printf 'changed\n' >> "${1#if=}" ;;
    interrupt) kill -KILL "$PPID" ;;
esac
SH
chmod 700 "$fixture/bin/dd"
third=3123456789abcdef0123456789abcdef
(
    export PATH="$fixture/bin:$PATH" T23B_COPY=fail
    status CopyFailure Create "$third" '' '' "$first" >/dev/null
    [[ ! -e $store/$third && -z $(find "$store" -maxdepth 1 -name '.stage-*' -print) ]]
    printf 'changing source\n' > "$fixture/changing"
    T23B_COPY=change status CopyFailure Create "$third" '' '' "$fixture/changing" >/dev/null
    [[ ! -e $store/$third && -z $(find "$store" -maxdepth 1 -name '.stage-*' -print) ]]
    T23B_COPY=interrupt run Create "$third" '' '' "$first" > "$fixture/interrupted-output" 2>/dev/null && exit 1
    [[ -n $(find "$store" -maxdepth 1 -name ".stage-$third.*" -print) ]]
    [[ ! -e $store/$third ]]
    result=$(status Success List '' '' '')
    [[ $(grep -c 'DEVOPS_BACKUP ENTRY' <<< "$result") == 1 ]]
    status Success Verify "$id" '' '' >/dev/null
)
printf 'Backup worker fixture passed.\n'
