export LC_ALL=C SYSTEMD_COLORS=0
umask 077
scratch=$(mktemp -d) || exit 70
trap 'rm -f -- "$scratch/data" "$scratch/error"; rmdir -- "$scratch"' EXIT
if [[ $privileged == yes ]]; then
    # Keep the terminal for sudo and suppress echo even before its first prompt.
    stty -echo opost onlcr -ocrnl 2>/dev/null || sudo_rejected=yes
fi

emit() {
    printf '\nDEVOPS_LOG %s %s %s ' "$1" "$2" "$3"
    base64 -w 0 < "$scratch/data"
    printf '\n'
}

query() {
    local category=$1 kind=$2 state=OK limited=0 rc
    shift 2
    if ! command -v "$1" >/dev/null 2>&1 || [[ $kind == journal && $privileged == yes && ! -x /usr/bin/journalctl ]]; then
        : > "$scratch/data"
        emit "$category" UNAVAILABLE 0
        return
    fi
    if [[ $kind == journal && $privileged == yes && $sudo_rejected == yes ]]; then
        : > "$scratch/data"
        emit "$category" RESTRICTED 0
        return
    fi
    timeout --foreground --kill-after=2s "$query_timeout" "$@" 2>"$scratch/error" |
        head -c 524289 >"$scratch/data"
    rc=${PIPESTATUS[0]}
    if (( $(wc -c < "$scratch/data") > 524288 )); then
        limited=1
        state=PARTIAL
    elif grep -Eqi 'permission denied|insufficient permission|access denied|not allowed|not in the sudoers|a password is required|incorrect password|authentication failure|wrong password|a terminal is required|no password was provided|timed out reading password' "$scratch/error"; then
        state=RESTRICTED
        if [[ $kind == journal && $privileged == yes ]]; then sudo_rejected=yes; fi
        if [[ -s $scratch/data ]]; then state=ACCESSPARTIAL; fi
    elif grep -Eqi 'unrecognized option|unknown option|invalid option|cannot find.*boot|boot.*not available|no journal files|no such boot|no such file|no data available|not found' "$scratch/error"; then
        state=UNAVAILABLE
    elif (( rc == 124 )) && [[ $kind == journal && $privileged == yes ]]; then
        state=RESTRICTED
        sudo_rejected=yes
    elif (( rc != 0 )); then
        state=FAIL
    fi
    if [[ $kind == journal && $state == OK && ! -s $scratch/data ]]; then
        if [[ $journal_access != OK ]]; then
            state=$journal_access
        fi
    fi
    if [[ $kind == journal && $state == OK && $journal_access == RESTRICTED ]]; then
        state=ACCESSPARTIAL
    fi
    if [[ $state != OK && $state != PARTIAL && $state != ACCESSPARTIAL ]]; then : > "$scratch/data"; fi
    emit "$category" "$state" "$limited"
}

journal() {
    local category=$1
    shift
    query "$category" journal "${journal_command[@]}" --system --no-pager --quiet \
        --output=json --output-fields=MESSAGE,PRIORITY,_SYSTEMD_UNIT,SYSLOG_IDENTIFIER,_COMM,_TRANSPORT \
        --reverse --lines="$sample_limit" "$@"
}

# Probe unprivileged visibility once. An empty filtered result alone cannot prove
# system journal access. No group assumptions are needed when the probe sees data.
journal_access=OK
if [[ $privileged == no ]] && command -v journalctl >/dev/null; then
    timeout --foreground 6s journalctl --system --no-pager -n 1 -o json \
        2>"$scratch/error" | head -c 1 >"$scratch/data"
    if grep -Eqi 'insufficient permission|permission denied|not seeing messages' "$scratch/error"; then
        journal_access=RESTRICTED
    elif [[ ! -s $scratch/data ]]; then
        if [[ $(id -u) != 0 && ! " $(id -Gn) " =~ \ (adm|systemd-journal|wheel)\  ]]; then
            journal_access=RESTRICTED
        else
            journal_access=UNAVAILABLE
        fi
    fi
fi

service_exists() {
    local state
    if ! command -v systemctl >/dev/null 2>&1; then return 0; fi
    state=$(timeout --foreground 5s systemctl show --property=LoadState --value -- "$1" 2>/dev/null)
    if [[ $state != not-found ]]; then return 0; fi
    : > "$scratch/data"
    emit Service MISSING 0
    return 1
}
