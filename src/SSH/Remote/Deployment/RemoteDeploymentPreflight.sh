#!/usr/bin/env bash
set -o pipefail
export LC_ALL=C
exec 2>/dev/null

emit() { printf 'DEVOPS_PREFLIGHT %s\n' "$*"; }
uid=$(id -u) || exit 70
emit SSH OK "$uid"

target=$1 deployment=$2 allow_create=$3 runtime=$4 image=$5
shift 5

if [[ ! -r /etc/os-release ]]; then
    emit Ubuntu Unknown
elif grep -qxE 'ID=(ubuntu|"ubuntu")' /etc/os-release; then
    emit Ubuntu OK
else
    emit Ubuntu Other
fi

inspect_target() {
    local current=/ child part metadata contents
    local -a parts
    IFS=/ read -r -a parts <<< "${target#/}"
    for part in "${parts[@]}"; do
        child="${current%/}/$part"
        if [[ ! -x $current ]]; then emit Destination Restricted; return; fi
        if [[ -L $child ]]; then emit Destination Unsafe; return; fi
        if metadata=$(stat -- "$child" 2>&1); then
            if [[ ! -d $child ]]; then emit Destination Unsafe; return; fi
            current=$child
        elif [[ $metadata == *': No such file or directory' ]]; then
            if [[ $allow_create != yes ]]; then
                emit Destination Missing
                if [[ $deployment == First ]]; then emit FirstState Absent; fi
                return
            fi
            break
        else
            emit Destination Unknown
            return
        fi
    done

    if [[ $current == "$target" ]]; then
        emit Destination Present
    elif [[ -w $current && -x $current ]]; then
        emit Destination Creatable
    else
        emit Destination Restricted
    fi
    if [[ $deployment == First ]]; then
        if [[ $current != "$target" ]]; then emit FirstState Absent
        elif contents=$(find "$current" -mindepth 1 -maxdepth 1 -printf x -quit); then
            if [[ -z $contents ]]; then emit FirstState Empty; else emit FirstState Occupied; fi
        else
            emit FirstState Unknown
        fi
    fi

    local filesystem capacity available inodes
    if filesystem=$(stat -f -c '%i' -- "$current") &&
        capacity=$(df -B1 --output=avail,iavail -- "$current" | tail -n 1) &&
        read -r available inodes <<< "$capacity" &&
        [[ $filesystem =~ ^[a-fA-F0-9]+$ && $available =~ ^[0-9]+$ && $inodes =~ ^[0-9]+$ ]]; then
        emit Storage OK "$available" "$inodes" "$filesystem"
    else
        emit Storage Unknown
    fi
}
inspect_target

if [[ -n $runtime ]]; then
    if executable=$(type -P -- "$runtime") && [[ -f $executable && -x $executable ]]; then emit Runtime OK
    else emit Runtime Missing
    fi
fi
index=0
for file; do
    ((index+=1))
    if [[ -f $file && -r $file ]]; then emit "Environment.$index" OK
    else emit "Environment.$index" Unknown
    fi
done
if [[ -n $image ]]; then
    # Inspect only the same local engine checked by T23. Emit no image metadata.
    if inspected=$(timeout --kill-after=1s 5s docker --host unix:///var/run/docker.sock image inspect --format '{{.Id}}' -- "$image") &&
        [[ $inspected =~ ^sha256:[a-f0-9]{64}$ ]]; then emit ImageCache OK
    else emit ImageCache Unknown
    fi
fi

if [[ -e /run/reboot-required || -L /run/reboot-required ]]; then emit Reboot Required
elif [[ -x /run ]]; then emit Reboot Clear
else emit Reboot Unknown
fi

stamp=/var/lib/apt/periodic/update-success-stamp
if modified=$(stat -c '%Y' -- "$stamp") && now=$(date +%s) &&
    [[ $modified =~ ^[0-9]+$ && $now =~ ^[0-9]+$ ]] && (( modified <= now )); then
    emit AptMetadata OK "$modified" "$((now - modified))"
else
    emit AptMetadata Unknown
fi
if package_index=$(find /var/lib/apt/lists -maxdepth 1 -type f \( -name '*_Packages' -o -name '*_Packages.*' \) -printf x -quit) &&
    [[ -n $package_index ]] &&
    upgrades=$(timeout --kill-after=1s 8s apt -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= list --upgradable |
        awk 'NR == 1 && /^Listing[.][.][.]/ { header = 1; next } NF { count++ } END { if (!header) exit 1; print count+0 }'); then
    emit AptUpdates OK "$upgrades"
else
    emit AptUpdates Unknown
fi
