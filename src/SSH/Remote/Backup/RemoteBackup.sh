#!/usr/bin/env bash
set -o pipefail
shopt -s nullglob
export LC_ALL=C.UTF-8
umask 077
exec 2>/dev/null

emit() {
    local field
    printf '\nDEVOPS_BACKUP %s' "$1"
    shift
    for field; do
        if [[ -z $field ]]; then printf ' -'; else printf ' %s' "$(printf %s "$field" | base64 -w0)"; fi
    done
    printf '\n'
}

stage= stage_identity= reservation= reservation_identity= published=
status=Failed message='The Ubuntu backup worker stopped unexpectedly.'
finish() {
    local cleanup_failed=
    if [[ -n $stage ]] && { [[ -e $stage || -L $stage ]] || [[ -z $published ]]; }; then
        if [[ -n $stage_identity && ! -L $stage && $(identity "$stage") == "$stage_identity" ]] &&
            rm -rf --one-file-system -- "$stage" && [[ ! -e $stage && ! -L $stage ]]; then
            :
        elif [[ -e $stage || -L $stage ]]; then
            emit CLEANUP "$stage"
            cleanup_failed=1
        fi
    fi
    if [[ -n $reservation && -z $published ]]; then
        if [[ -n $reservation_identity && ! -L $reservation && $(identity "$reservation") == "$reservation_identity" ]] &&
            rmdir -- "$reservation"; then
            :
        else
            emit CLEANUP "$reservation"
            cleanup_failed=1
        fi
    fi
    if [[ -n $cleanup_failed ]]; then
        message="${message:+$message }Cleanup could not be confirmed for the reported location(s)."
    fi
    emit RESULT "$status" "$message"
}
fail() { status=$1; message=$2; exit 0; }
trap finish EXIT
trap 'fail Unverified "The worker was interrupted. Check the reported location before retrying."' HUP INT TERM

identity() { stat -c '%d:%i' -- "$1"; }
exists() { [[ -e $1 || -L $1 ]]; }
valid_text() {
    local invalid=$'[[:cntrl:]]|[\\p{Cf}\\p{Zl}\\p{Zp}]'
    printf %s "$1" | iconv -f UTF-8 -t UTF-8 >/dev/null || return 1
    printf '%s\n' "$1" | grep -Pq "$invalid"
    [[ $? == 1 && $1 != *$'\n'* ]]
}
absolute_path() {
    [[ $1 == /* && $1 != */ && $1 != *//* && $1 != */./* && $1 != */../* &&
        $1 != */. && $1 != */.. ]] && valid_text "$1"
}
canonical() {
    local resolved
    IFS= read -r -d '' resolved < <(realpath -ez -- "$1") && [[ $resolved == "$1" ]]
}
private_dir() {
    [[ -d $1 && -r $1 && -w $1 && -x $1 && ! -L $1 &&
        $(stat -c '%u:%a' -- "$1") == "$EUID:700" ]] && canonical "$1"
}
private_file() {
    [[ -f $1 && -r $1 && ! -L $1 && $(stat -c '%u:%a' -- "$1") == "$EUID:600" ]] && canonical "$1"
}

check_home() {
    local directory=$HOME owner mode
    absolute_path "$HOME" && canonical "$HOME" || return 1
    while :; do
        read -r owner mode < <(stat -c '%u %a' -- "$directory") || return 1
        [[ -d $directory && -x $directory && $mode =~ ^[0-7]{3,4}$ ]] || return 1
        if [[ $directory == "$HOME" ]]; then
            [[ $owner == "$EUID" ]] || return 1
        else
            [[ $owner == 0 || $owner == "$EUID" ]] || return 1
        fi
        (( (8#$mode & 0022) == 0 )) || return 1
        [[ $directory == / ]] && return 0
        directory=${directory%/*}
        directory=${directory:-/}
    done
}

check_root() {
    if exists "$1"; then
        private_dir "$1" || fail AccessRestricted "The managed directory must be private, owned by the SSH user, and free of symlinks: $1"
    fi
}
ensure_root() {
    if ! exists "$1"; then
        mkdir -m 700 -- "$1" || exists "$1" || fail AccessRestricted "Cannot create the managed directory: $1"
    fi
    check_root "$1"
}

valid_id() { [[ $1 =~ ^[0-9a-f]{32}$ ]]; }

source_stamp() { stat -c '%d:%i:%f:%s:%y:%z' -- "$1"; }

check_source() {
    local source=$1 parent=$1
    absolute_path "$source" || fail InvalidInput "Use a canonical absolute file path: $source"
    case "$source" in
        "$store"|"$store"/*|"$restores"|"$restores"/*)
            fail InvalidInput "Managed backup and test restore paths cannot be selected: $source" ;;
    esac
    local -a parents=()
    while [[ $parent == */*/* ]]; do
        parent=${parent%/*}
        parents+=("$parent")
    done
    local index
    for ((index=${#parents[@]}-1; index>=0; index--)); do
        parent=${parents[index]}
        [[ -d $parent && ! -L $parent ]] || fail InvalidInput "Missing or unsafe source directory: $parent"
        [[ -x $parent ]] || fail AccessRestricted "Cannot traverse source directory: $parent"
    done
    [[ -f $source && ! -L $source ]] && canonical "$source" ||
        fail InvalidInput "Source is missing, nonregular, or has an unsafe path: $source"
    [[ -r $source ]] || fail AccessRestricted "Source is unreadable: $source"
}

make_stage() {
    stage=$(mktemp -d -- "$1/.stage-$2.XXXXXXXX") || fail "$3" "Cannot create private staging in $1."
    stage_identity=$(identity "$stage")
    [[ -n $stage_identity ]] && private_dir "$stage" || fail "$3" "Cannot validate private staging: $stage"
}

make_payload_directory() {
    local directory=$1 remaining
    if [[ $2 == "$directory" ]]; then return 0; fi
    remaining=${2#"$directory"/}
    while :; do
        directory+=/${remaining%%/*}
        if ! exists "$directory"; then mkdir -m 700 -- "$directory" || return 1; fi
        private_dir "$directory" || return 1
        [[ $remaining == */* ]] || return 0
        remaining=${remaining#*/}
    done
}

# Explicit modes also apply on hosts whose parent directories carry default ACLs.
create_private_file() {
    local path=$1 temporary
    temporary=$(mktemp -- "${path%/*}/.file.XXXXXXXX") &&
        mv -T -- "$temporary" "$path" && private_file "$path"
}

# mkdir reserves the public name exclusively, including when it appeared after preview.
# The rename exposes the complete tree in one operation inside that reservation.
publish() {
    local destination=$1 tree=$2 failure=$3
    if ! mkdir -m 700 -- "$destination"; then
        if exists "$destination"; then fail DestinationConflict "Destination already exists: $destination"; fi
        fail "$failure" "Cannot reserve destination: $destination"
    fi
    reservation=$destination
    reservation_identity=$(identity "$destination")
    [[ -n $reservation_identity ]] && private_dir "$destination" ||
        fail "$failure" "Cannot validate destination reservation: $destination"
    if ! mv -T -n -- "$stage" "$destination/$tree" || exists "$stage"; then
        fail "$failure" "Cannot publish the verified tree: $destination"
    fi
    published=1
}

file_digest() {
    local digest
    digest=$(sha256sum < "$1") || return 1
    printf '%s' "${digest%% *}"
}
check_payload() {
    local root=$1 relative=$2 size=$3 hash=$4 file parent
    file=$root/$relative
    parent=${file%/*}
    while [[ $parent != "$root" ]]; do
        private_dir "$parent" || return 1
        parent=${parent%/*}
    done
    private_file "$file" && [[ $(stat -c '%s' -- "$file") == "$size" &&
        $(file_digest "$file") == "$hash" ]]
}

read_manifest() {
    local archive=$1 expected=$2 manifest line size hash source relative parent stamp bytes
    local header_pattern row_pattern
    local -A seen=()
    manifest=$archive/manifest.tsv
    manifest_error='Missing, unreadable, or unsafe manifest.'
    private_dir "$archive" && private_file "$manifest" || return 1
    bytes=$(stat -c '%s' -- "$manifest") || return 1
    manifest_error='Manifest exceeds the supported size or contains invalid data.'
    [[ $bytes -le 1048576 ]] || return 1
    # read returns success only if it sees a NUL delimiter.
    if IFS= read -r -d '' line < "$manifest"; then return 1; fi
    manifest_error='Invalid manifest header or unsupported format version.'
    header_pattern=$'^DEVOPS_BACKUP\t1\t([0-9a-f]{32})\t([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)\t([^\t]*)$'
    row_pattern=$'^(0|[1-9][0-9]{0,18})\t([0-9a-f]{64})\t([^\t]+)\t([^\t]+)$'
    paths=() sizes=() hashes=() stored=()
    {
        IFS= read -r line && [[ $line =~ $header_pattern ]] || return 1
        [[ ${BASH_REMATCH[1]} == "$expected" ]] || return 1
        stamp=${BASH_REMATCH[2]}
        version=${BASH_REMATCH[3]}
        valid_text "$version" && [[ $(date -u -d "$stamp" '+%Y-%m-%dT%H:%M:%SZ') == "$stamp" ]] || return 1
        creation=$stamp
        manifest_error='Invalid, duplicate, or conflicting manifest file entry.'
        while line=; IFS= read -r line; do
            [[ $line =~ $row_pattern ]] || return 1
            size=${BASH_REMATCH[1]} hash=${BASH_REMATCH[2]}
            source=${BASH_REMATCH[3]} relative=${BASH_REMATCH[4]}
            absolute_path "$source" && [[ $relative == "files$source" &&
                -z ${seen["$source"]+present} ]] || return 1
            if [[ ${#size} == 19 && $size > 9223372036854775807 ]]; then return 1; fi
            seen["$source"]=1
            paths+=("$source") stored+=("$relative") sizes+=("$size") hashes+=("$hash")
        done
        [[ -z $line && ${#paths[@]} -gt 0 ]] || return 1
    } < "$manifest"
    for source in "${paths[@]}"; do
        parent=${source%/*}
        while [[ -n $parent ]]; do
            [[ -z ${seen["$parent"]+present} ]] || return 1
            parent=${parent%/*}
        done
    done
}

verify_payload() {
    local archive=$1 index
    for index in "${!stored[@]}"; do
        check_payload "$archive" "${stored[index]}" "${sizes[index]}" "${hashes[index]}" ||
            fail IntegrityFailure "Missing, unreadable, unsafe, or altered payload: ${stored[index]}"
    done
}

action=$1 id=$2 restore_id=$3 application_version=$4
shift 4
check_home || fail AccessRestricted 'The SSH home must be canonical, user-owned, and protected from writes by other users.'
store=$HOME/.devops-cli-backups
restores=$HOME/.devops-cli-test-restores
emit LOCATION "$store"
emit RESTORE_ROOT "$restores"
if [[ $action != List ]]; then
    valid_id "$id" || fail InvalidInput 'Invalid backup ID.'
    backup=$store/$id
    emit BACKUP_LOCATION "$backup"
    emit LOCATION "$backup"
fi
check_root "$store"

case "$action" in
    Plan|Create)
        check_root "$restores"
        valid_text "$application_version" && [[ $# -gt 0 ]] || fail InvalidInput 'Supply at least one file and a printable optional application version.'
        if exists "$backup"; then fail DestinationConflict "Destination already exists: $backup"; fi
        if ! exists "$store" && [[ ! -w $HOME ]]; then
            fail AccessRestricted 'The SSH user cannot create the backup store in its home.'
        fi
        declare -A stamps=()
        for source; do
            check_source "$source"
            [[ -z ${stamps["$source"]+present} ]] || fail InvalidInput "Duplicate source: $source"
            stamps["$source"]=$(source_stamp "$source") || fail AccessRestricted "Cannot inspect source: $source"
        done
        if [[ $action == Plan ]]; then
            # Compare only a lower bound. Archive overhead, quota, and future writes remain unverified.
            capacity_path=$store
            exists "$store" || capacity_path=$HOME
            capacity=$(df -B1 --output=avail,iavail -- "$capacity_path" | tail -n 1) &&
                read -r available inodes <<< "$capacity" &&
                [[ $available =~ ^[0-9]+$ && $inodes =~ ^[0-9]+$ && ${#available} -le 18 && ${#inodes} -le 18 ]] ||
                fail Unverified 'Available bytes and inodes for the backup store could not be measured.'
            for source; do
                IFS=: read -r device inode mode size remainder <<< "${stamps["$source"]}"
                [[ $size =~ ^[0-9]+$ && ${#size} -le 18 ]] ||
                    fail Unverified 'The backup source size could not be evaluated.'
                (( available >= size )) || fail DestinationConflict 'The backup filesystem lacks space for the selected file sizes.'
                ((available-=size))
            done
            (( inodes > $# && available > 0 )) ||
                fail DestinationConflict 'The backup filesystem has insufficient free space or inodes for the files and manifest.'
        fi
        if [[ $action == Create ]]; then
            ensure_root "$store"
            make_stage "$store" "$id" CopyFailure
            creation=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || fail CopyFailure 'Cannot obtain the UTC time.'
            manifest=$stage/manifest.tsv
            create_private_file "$manifest" &&
                printf 'DEVOPS_BACKUP\t1\t%s\t%s\t%s\n' "$id" "$creation" "$application_version" > "$manifest" ||
                fail CopyFailure 'Cannot write the manifest header.'
            for source; do
                relative=files$source
                file=$stage/$relative
                make_payload_directory "$stage" "${file%/*}" && create_private_file "$file" &&
                    dd "if=$source" "of=$file" bs=1M iflag=nofollow,nonblock status=none ||
                    fail CopyFailure "Cannot copy source: $source"
                hash=$(file_digest "$file") && size=$(stat -c '%s' -- "$file") &&
                    printf '%s\t%s\t%s\t%s\n' "$size" "$hash" "$source" "$relative" >> "$manifest" ||
                    fail CopyFailure "Cannot record staged payload: $relative"
            done
            read_manifest "$stage" "$id" || fail IntegrityFailure "$manifest_error"
            verify_payload "$stage"
            for source; do
                canonical "$source" && [[ $(source_stamp "$source") == "${stamps["$source"]}" ]] ||
                    fail CopyFailure "Source changed or disappeared during collection: $source"
            done
            publish "$backup" archive CopyFailure
            emit METADATA "$creation" "$version" "$#"
            emit INTEGRITY
        fi
        ;;
    List)
        for backup in "$store"/*; do
            id=${backup##*/}
            valid_id "$id" || continue
            if [[ -L $backup ]] || ! private_dir "$backup"; then
                emit ENTRY "$id" "$backup" InvalidManifest '' '' 'Unsafe or inaccessible backup directory.'
            elif exists "$backup/archive"; then
                if read_manifest "$backup/archive" "$id"; then
                    emit ENTRY "$id" "$backup" Available "$creation" "$version" ''
                else
                    emit ENTRY "$id" "$backup" InvalidManifest '' '' "$manifest_error"
                fi
            fi
        done
        ;;
    Verify|Restore)
        if [[ $action == Restore ]]; then
            valid_id "$restore_id" || fail InvalidInput 'Invalid restore ID.'
            destination=$restores/$id-$restore_id
            emit LOCATION "$destination"
            check_root "$restores"
            if exists "$destination"; then fail DestinationConflict "Destination already exists: $destination"; fi
        fi
        exists "$backup" || fail NotFound "No backup exists at $backup."
        private_dir "$backup" || fail AccessRestricted "Unsafe or inaccessible backup: $backup"
        archive=$backup/archive
        read_manifest "$archive" "$id" || fail InvalidManifest "$manifest_error"
        emit METADATA "$creation" "$version" "${#stored[@]}"
        verify_payload "$archive"
        emit INTEGRITY
        if [[ $action == Restore ]]; then
            ensure_root "$restores"
            make_stage "$restores" "$restore_id" RestoreFailure
            for index in "${!stored[@]}"; do
                relative=${stored[index]}
                file=$stage/${relative#files/}
                make_payload_directory "$stage" "${file%/*}" && create_private_file "$file" &&
                    dd "if=$archive/$relative" "of=$file" bs=1M iflag=nofollow,nonblock status=none ||
                    fail RestoreFailure "Cannot restore payload: $relative"
                check_payload "$stage" "${relative#files/}" "${sizes[index]}" "${hashes[index]}" ||
                    fail RestoreFailure "Restored payload failed verification: $relative"
            done
            publish "$destination" files RestoreFailure
            emit RESTORED
        fi
        ;;
    *) fail InvalidInput 'Unknown backup operation.' ;;
esac
fail Success ''
