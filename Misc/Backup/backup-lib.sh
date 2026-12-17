#!/usr/bin/env bash
# backup-lib.sh — shared helpers for backup-system.sh and restore-system.sh.
# Source this file; do not execute it directly.
#
# Conventions:
#   - All log_* output goes to stderr so stdout is reserved for tool data.
#   - Functions are pure-bash where practical and avoid external commands
#     in tight loops.
#   - DRY_RUN=1 (default in callers) gates every state-mutating action via
#     run() / run_capture().

# guard against double-source
[[ -n "${_SCROLLS_BACKUP_LIB:-}" ]] && return 0
_SCROLLS_BACKUP_LIB=1

# ---------------------------------------------------------------
# colour
# ---------------------------------------------------------------
if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
    C_RED=$'\033[31m'
    C_YEL=$'\033[33m'
    C_GRN=$'\033[32m'
    C_BLU=$'\033[34m'
    C_DIM=$'\033[2m'
    C_RST=$'\033[0m'
else
    C_RED="" C_YEL="" C_GRN="" C_BLU="" C_DIM="" C_RST=""
fi

# Every line carries a wall-clock timestamp so a multi-hour run can be
# correlated with kernel/journal events afterwards. %(...)T is a bash
# builtin (no fork per log line).
_log() { printf '%(%F %T)T %s%s%s %s\n' -1 "$1" "$2" "$C_RST" "$3" >&2; }
log_info()  { _log "$C_BLU" '[info]' "$*"; }
log_warn()  { _log "$C_YEL" '[warn]' "$*"; }
log_error() { _log "$C_RED" '[err ]' "$*"; }
log_ok()    { _log "$C_GRN" '[ ok ]' "$*"; }
log_dry()   { _log "$C_DIM" '[dry ]' "$*"; }
log_cmd()   { _log "$C_DIM" '[ $ ]'  "$*"; }

die() { log_error "$*"; exit 1; }

require_cmd() {
    # require_cmd <cmd> [pkg-hint]
    local cmd="$1"
    local pkg="${2:-$1}"
    command -v "$cmd" &>/dev/null \
        || die "missing command: $cmd  (try installing: $pkg)"
}

have_cmd() { command -v "$1" &>/dev/null; }

dry()       { (( ${DRY_RUN:-1} == 1 )); }
dry_label() { dry && printf 'DRY RUN' || printf 'EXECUTE'; }

# ---------------------------------------------------------------
# run helpers — every disk-touching call routes through here
# ---------------------------------------------------------------
run() {
    if dry; then
        log_dry "$*"
        return 0
    fi
    (( ${VERBOSE:-0} )) && log_cmd "$*"
    "$@"
}

run_capture() {
    # run_capture <out_file> <cmd...>
    # Captures stdout to file. Stderr is suppressed; failure is logged but
    # non-fatal so a single missing tool does not abort the whole backup.
    local out="$1"; shift
    if dry; then
        log_dry "$* > $out"
        return 0
    fi
    (( ${VERBOSE:-0} )) && log_cmd "$* > $out"
    if ! "$@" >"$out" 2>/dev/null; then
        log_warn "(non-fatal) command failed, leaving $out empty: $*"
        : >"$out"
        return 0
    fi
}

mkdir_p() { run mkdir -p "$@"; }

# ---------------------------------------------------------------
# TUI helpers (whiptail; degrade to plain prompts if absent)
# ---------------------------------------------------------------
# Each tui_* function:
#   - writes the user's choice (if any) to stdout
#   - returns 0 on OK, 1 on Cancel, 2 on Esc, 3 on size/runtime error
#   - captures whiptail's exit code explicitly so set -e never silently
#     swallows a Cancel/Esc inside a command substitution
have_tui() {
    [[ "${USE_TUI:-auto}" == "no" ]] && return 1
    [[ "${USE_TUI:-auto}" == "yes" ]] && return 0
    have_cmd whiptail && [[ -t 0 && -t 1 ]] || return 1
    # Once log_start has run, fd 2 is the log pipe, not the terminal; the
    # original terminal fd is kept in LOG_ORIG_FD.
    [[ -t 2 ]] || [[ -n "${LOG_ORIG_FD:-}" && -t "$LOG_ORIG_FD" ]]
}

# Whiptail wants at least height 24, width 80. Without this, dialogs may
# launch and immediately close on small terminals — the failure mode that
# looks like "TUI exits silently".
tui_check_term_size() {
    local rows cols
    if [[ -n "${LINES:-}" && -n "${COLUMNS:-}" ]]; then
        rows="$LINES"; cols="$COLUMNS"
    else
        read -r rows cols < <(stty size 2>/dev/null || echo "0 0")
    fi
    if (( rows < 24 || cols < 80 )); then
        log_error "terminal too small for TUI: ${rows}x${cols} (need at least 24x80)"
        log_error "either resize the terminal or pass --no-tui with explicit flags"
        return 1
    fi
    return 0
}

# Internal: run whiptail and capture (stdout-from-stderr-swap, exit-code).
# Caller passes whiptail args; we redirect so the result text is on fd 1.
# The UI is drawn on /dev/tty, never on fd 2: fd 2 may be the log pipe,
# and screen-drawing escape codes must not end up in run.log.
_whiptail() {
    local rc=0 out
    out="$(whiptail "$@" 3>&1 1>/dev/tty 2>&3)" || rc=$?
    case "$rc" in
        0)   printf '%s' "$out"; return 0 ;;
        1)   return 1 ;;     # Cancel
        255) return 2 ;;     # ESC
        *)   log_error "whiptail returned unexpected exit code $rc"; return 3 ;;
    esac
}

tui_msg()      { whiptail --title "$1" --msgbox  "$2" 14 78 || true; }
tui_yesno()    { whiptail --title "$1" --yesno   "$2" 14 78; }
tui_input()    { _whiptail --title "$1" --inputbox    "$2" 14 78 "${3:-}"; }
tui_password() { _whiptail --title "$1" --passwordbox "$2" 14 78; }
tui_menu() {
    local title="$1" prompt="$2"; shift 2
    _whiptail --title "$title" --menu "$prompt" 22 78 14 "$@"
}
tui_checklist() {
    local title="$1" prompt="$2"; shift 2
    _whiptail --title "$title" --checklist "$prompt" 22 78 14 \
        --separate-output "$@"
}

# Pretty wrapper: explain why the TUI bailed in user-readable terms, so
# the script never exits silently after a cancelled prompt.
tui_explain_rc() {
    case "${1:-0}" in
        0) ;;
        1) log_warn "TUI: cancelled" ;;
        2) log_warn "TUI: closed (Esc)" ;;
        3) log_error "TUI: whiptail failed unexpectedly — see error above" ;;
        *) log_error "TUI: unexpected return code $1" ;;
    esac
}

# ---------------------------------------------------------------
# cleanup hooks — multiple cleanups can register without clobbering
# each other (a single EXIT/INT/TERM/HUP trap calls them all in order)
# ---------------------------------------------------------------
declare -ga _CLEANUP_HOOKS=()
add_cleanup_hook() { _CLEANUP_HOOKS+=("$1"); }
_run_cleanup_hooks() {
    local rc=$? hook
    for hook in "${_CLEANUP_HOOKS[@]}"; do
        # shellcheck disable=SC2086  # hook is a single function name
        $hook || true
    done
    # Order matters: the log is finalized (and copied into the session dir)
    # after the other hooks have stopped writing to it, but before a remote
    # destination is unmounted.
    _log_finalize "$rc" || true
    cleanup_remote_mount || true
}
trap _run_cleanup_hooks EXIT
trap 'log_warn "interrupted (SIGINT)"; exit 130' INT
trap 'log_warn "terminated (SIGTERM)"; exit 143' TERM
trap 'log_warn "hangup (SIGHUP): controlling terminal went away"; exit 129' HUP

# ---------------------------------------------------------------
# run log + evidence
#
# log_start tees everything written to fd 2 (all log_* output, rsync/tar/
# gpg error messages, set -x traces) into a plain-text log file with ANSI
# colour stripped. Tool stdout (rsync --info=progress2) is NOT logged; it
# is high-volume and carries no evidence the stats/error lines don't.
#
# The log lives on the SOURCE machine (/var/tmp survives reboots on both
# Debian- and Fedora-family systems; /tmp is tmpfs on Fedora), so it
# survives the destination disk dropping off the bus. On exit it is also
# copied into the session dir, when one was attached.
#
# A second file, *.context.txt, holds the environment snapshot taken at
# start and the failure evidence (kernel log tail, df, mounts) appended
# on any non-zero exit.
# ---------------------------------------------------------------
LOG_FILE=""
LOG_CONTEXT_FILE=""
LOG_ORIG_FD=""
LOG_PIPE_PID=""
LOG_SESSION_DIR=""
declare -ga LOG_WATCH_PATHS=()
declare -ga LOG_EXTRA_FILES=()     # also copied into the session dir on exit

log_start() {
    # log_start <tool-name> [argv...]
    local name="$1"; shift
    local dir="${SCROLLS_LOG_DIR:-/var/tmp}" ts
    [[ -d "$dir" && -w "$dir" ]] || dir="${TMPDIR:-/tmp}"
    ts="$(date -u +%Y%m%dT%H%M%SZ)"
    LOG_FILE="$dir/scrolls-${name}-${ts}-$$.log"
    LOG_CONTEXT_FILE="${LOG_FILE%.log}.context.txt"

    if ! ( umask 077 && : >"$LOG_FILE" && : >"$LOG_CONTEXT_FILE" ) 2>/dev/null; then
        log_warn "cannot create log files in $dir; continuing WITHOUT a run log"
        LOG_FILE="" LOG_CONTEXT_FILE=""
        return 0
    fi
    if ! have_cmd sed || ! have_cmd tee; then
        log_warn "sed/tee missing; continuing WITHOUT a run log"
        LOG_FILE="" LOG_CONTEXT_FILE=""
        return 0
    fi

    log_grant_target_read "$LOG_FILE" "$LOG_CONTEXT_FILE"
    {
        printf 'started : %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'argv    : %q' "$0"; printf ' %q' "$@"; printf '\n'
    } >>"$LOG_CONTEXT_FILE"

    # Keep the terminal reachable (TUI, final messages) and swap fd 2 for a
    # tee: original text to the terminal, colour-stripped text to the file.
    #
    # The logger must outlive everything it is recording:
    #  - Ctrl-C and `kill -- -PGID` signal the whole process group, and a
    #    closing terminal sends HUP to its session. If the logger died
    #    there, bash's next log line would get SIGPIPE (exit 141) and the
    #    cleanup hooks would never run. So tee and sed run under setsid,
    #    in their own session, where none of those signals reach them.
    #  - The `trap ''` is a second layer only. Bash 5.3 (Fedora 45) does
    #    not keep an ignored SIGINT across `exec` in a process
    #    substitution (SigIgn shows INT cleared on tee), so it can't be
    #    the only guard.
    #  - PIPE is ignored and tee runs with --output-error=warn, so losing
    #    the terminal (closed window, dropped SSH) leaves the file intact.
    #  - The file side is a separate sed, so a terminal write error never
    #    touches it. sed -u writes each line as it arrives.
    local detach=()
    have_cmd setsid && detach=(setsid)
    exec {LOG_ORIG_FD}>&2
    exec 2> >(
        trap '' INT TERM HUP PIPE
        exec "${detach[@]}" tee --output-error=warn \
            >(exec "${detach[@]}" sed -u 's/\x1b\[[0-9;]*m//g' >>"$LOG_FILE") \
            >&"$LOG_ORIG_FD"
    )
    LOG_PIPE_PID=$!
    (( ${#detach[@]} )) || log_warn "setsid not found: Ctrl-C may kill the run log before cleanup runs"

    log_info "run log: $LOG_FILE"
}

log_grant_target_read() {
    # log_grant_target_read <file...> — let the user being backed up read
    # the run's logs (ACL), so following a run needs no sudo. Nobody else.
    [[ -n "${TARGET_UID:-}" && "${TARGET_UID}" != 0 ]] || return 0
    have_cmd setfacl || return 0
    setfacl -m "u:$TARGET_UID:r" "$@" 2>/dev/null || true
}

log_attach_session() {
    # log_attach_session <session_dir> — copy the logs here on exit.
    LOG_SESSION_DIR="$1"
}

_ctx() {
    # _ctx <title> <cmd...> — append one titled command output block to the
    # context file. Never fails (it runs from traps and under set -e).
    local title="$1"; shift
    {
        printf '\n----- %s -----\n$ %s\n' "$title" "$*"
        "$@" 2>&1 || printf '(exit %s)\n' "$?"
    } >>"$LOG_CONTEXT_FILE" 2>&1 || true
}

_first_line() { "$@" 2>&1 | sed -n 1p; }

_existing_parent() {
    # Nearest existing ancestor of a path (dry-run destinations may not exist).
    local p="$1"
    while [[ -n "$p" && ! -e "$p" ]]; do p="${p%/*}"; done
    printf '%s' "${p:-/}"
}

log_context_snapshot() {
    # log_context_snapshot <dest> <source paths...>
    # Environment and storage state at start, for post-mortems.
    [[ -n "$LOG_CONTEXT_FILE" ]] || return 0
    local dest="$1"; shift
    local -a paths=()
    local p
    for p in "$dest" "$@"; do paths+=("$(_existing_parent "$p")"); done
    LOG_WATCH_PATHS=("${paths[@]}")

    _ctx "identity" id
    _ctx "sudo"     printf 'SUDO_USER=%s HOME=%s\n' "${SUDO_USER:-}" "${HOME:-}"
    _ctx "target user" printf 'TARGET_USER=%s TARGET_UID=%s TARGET_GID=%s TARGET_HOME=%s runtime_dir=%s\n' \
        "$TARGET_USER" "$TARGET_UID" "$TARGET_GID" "$TARGET_HOME" "$(target_runtime_dir || echo none)"
    _ctx "kernel"   uname -a
    _ctx "os"       cat /etc/os-release
    _ctx "bash"     printf '%s\n' "$BASH_VERSION"
    local t
    for t in rsync tar zstd gpg sed findmnt lsblk; do
        have_cmd "$t" && _ctx "version: $t" _first_line "$t" --version
    done
    _ctx "power supplies (online=1 means on AC)" \
        sh -c 'for f in /sys/class/power_supply/*/online; do [ -r "$f" ] && printf "%s=%s\n" "$f" "$(cat "$f")"; done; true'
    have_cmd systemd-inhibit && _ctx "sleep inhibitors" systemd-inhibit --list --no-pager
    for p in "${paths[@]}"; do
        have_cmd findmnt && _ctx "mount of $p" findmnt -T "$p" -o TARGET,SOURCE,FSTYPE,OPTIONS
    done
    _ctx "space" df -hT "${paths[@]}"
    _ctx "inodes" df -i "${paths[@]}"

    # Block-device chain under the destination: shows LUKS (crypt), the
    # USB transport, and the drive model in one view.
    if have_cmd findmnt && have_cmd lsblk; then
        local src
        src="$(findmnt -no SOURCE -T "${paths[0]}" 2>/dev/null || true)"
        src="${src%%\[*}"          # btrfs reports /dev/x[/subvol]
        if [[ "$src" == /dev/* ]]; then
            _ctx "destination device chain" lsblk -s -o NAME,TYPE,FSTYPE,SIZE,TRAN,MODEL,MOUNTPOINT "$src"
        fi
    fi
}

_log_failure_evidence() {
    local rc="$1"
    [[ -n "$LOG_CONTEXT_FILE" ]] || return 0
    printf '\n===== failure evidence: exit %s at %s =====\n' \
        "$rc" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$LOG_CONTEXT_FILE" 2>/dev/null || true
    if (( ${#LOG_WATCH_PATHS[@]} )); then
        _ctx "space at failure" df -hT "${LOG_WATCH_PATHS[@]}"
        have_cmd findmnt && _ctx "destination mount at failure" \
            findmnt -T "${LOG_WATCH_PATHS[0]}" -o TARGET,SOURCE,FSTYPE,OPTIONS
    fi
    # Kernel ring buffer for this boot: USB resets, I/O errors, ENOSPC,
    # and "PM: suspend entry" lines all land here. journalctl -k needs
    # root or membership in adm/systemd-journal/wheel; dmesg needs root
    # where kernel.dmesg_restrict=1 (Ubuntu default).
    if have_cmd journalctl; then
        _ctx "kernel log tail (this boot)" journalctl -k -b -n 100 --no-pager -o short-iso
    elif have_cmd dmesg; then
        _ctx "kernel log tail" sh -c 'dmesg | tail -n 100'
    fi
    log_error "failure evidence (kernel log, df, mounts) appended to $LOG_CONTEXT_FILE"
}

_log_finalize() {
    local rc="$1"
    [[ -n "$LOG_FILE" ]] || return 0
    if (( rc != 0 )); then
        _log_failure_evidence "$rc"
    fi
    log_info "exit status $rc"

    # Close our end of the tee pipe and let tee/sed drain. Other holders of
    # fd 2 (a daemonized gpg-agent, say) can keep tee alive; lines are
    # written through as they arrive, so the bounded wait only covers
    # pipeline latency. The short trailing sleep covers the inner sed,
    # whose pid we don't have.
    exec 2>&"$LOG_ORIG_FD"
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 "$LOG_PIPE_PID" 2>/dev/null || break
        sleep 0.2
    done
    sleep 0.2

    if [[ -n "$LOG_SESSION_DIR" && -d "$LOG_SESSION_DIR" ]]; then
        local mode=""
        if [[ ! -w "$LOG_SESSION_DIR" && -O "$LOG_SESSION_DIR" ]]; then
            mode="$(stat -c %a "$LOG_SESSION_DIR" 2>/dev/null || true)"
            chmod u+w "$LOG_SESSION_DIR" 2>/dev/null || true
        fi
        if cp -f "$LOG_FILE" "$LOG_SESSION_DIR/run.log" 2>/dev/null \
            && cp -f "$LOG_CONTEXT_FILE" "$LOG_SESSION_DIR/run-context.txt" 2>/dev/null; then
            chmod 0444 "$LOG_SESSION_DIR/run.log" "$LOG_SESSION_DIR/run-context.txt" 2>/dev/null || true
            local f
            for f in "${LOG_EXTRA_FILES[@]}"; do
                [[ -f "$f" ]] || continue
                cp -f "$f" "$LOG_SESSION_DIR/" 2>/dev/null \
                    && chmod 0444 "$LOG_SESSION_DIR/${f##*/}" 2>/dev/null || true
            done
        else
            log_warn "could not copy logs into $LOG_SESSION_DIR (destination gone or read-only?)"
        fi
        if [[ -n "$mode" ]]; then
            chmod "$mode" "$LOG_SESSION_DIR" 2>/dev/null || true
        fi
    fi
    log_info "logs kept on this machine: $LOG_FILE (+ ${LOG_CONTEXT_FILE##*/})"
}

# ---------------------------------------------------------------
# target user
#
# The scripts usually run as root (sudo) so /etc and other users' files
# are readable, but "home" and every per-user probe (dconf, flatpak --user,
# systemctl --user, pipx, cargo, ...) must describe the human whose
# machine this is, not root. sudo resets HOME to /root, so $HOME and
# $EUID are never used for that. Everything per-user goes through
# TARGET_* and as_target instead.
# ---------------------------------------------------------------
TARGET_USER="" TARGET_UID="" TARGET_GID="" TARGET_HOME="" TARGET_PATH=""
TARGET_USER_EXPLICIT=0

resolve_target_user() {
    # resolve_target_user [user]
    # Without an argument: the user who invoked sudo/doas/pkexec, else
    # whoever is running the script.
    local u="${1:-}" ent
    if [[ -n "$u" ]]; then
        TARGET_USER_EXPLICIT=1
    elif (( EUID == 0 )) && [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != root ]]; then
        u="$SUDO_USER"
    elif (( EUID == 0 )) && [[ -n "${DOAS_USER:-}" && "${DOAS_USER}" != root ]]; then
        u="$DOAS_USER"
    elif (( EUID == 0 )) && [[ -n "${PKEXEC_UID:-}" && "${PKEXEC_UID}" != 0 ]]; then
        u="$(id -un "$PKEXEC_UID" 2>/dev/null)" || die "cannot resolve PKEXEC_UID=$PKEXEC_UID"
    else
        u="$(id -un)"
    fi

    ent="$(getent passwd "$u")" || die "unknown user: $u"
    IFS=: read -r TARGET_USER _ TARGET_UID TARGET_GID _ TARGET_HOME _ <<<"$ent"
    [[ -n "$TARGET_HOME" && "$TARGET_HOME" == /* ]] \
        || die "user $TARGET_USER has no usable home directory in passwd ('$TARGET_HOME')"

    if (( EUID != 0 && TARGET_UID != EUID )); then
        die "--user $TARGET_USER: reading another user's files needs root (run with sudo)"
    fi

    # Per-user tool dirs first, so probes find ~/.local/bin/pipx,
    # ~/.cargo/bin/cargo etc. even though sudo's secure_path drops them.
    local h="$TARGET_HOME"
    TARGET_PATH="$h/.local/bin:$h/.cargo/bin:$h/go/bin:$h/.asdf/shims:$h/.asdf/bin:${PATH:-/usr/local/bin:/usr/bin:/bin}"
}

target_is_self() { [[ "$TARGET_UID" == "$EUID" ]]; }

target_runtime_dir() {
    # Prints /run/user/<uid> when the target has a live systemd user
    # instance (logged in, or lingering); returns 1 otherwise.
    local rt="/run/user/$TARGET_UID"
    [[ -d "$rt" ]] && printf '%s' "$rt"
}

target_have_cmd() {
    # command -v as the target would see it (their PATH, not root's).
    ( PATH="$TARGET_PATH"; command -v "$1" ) &>/dev/null
}

as_target() {
    # as_target <cmd...> — run a command as the target user, with their
    # HOME and, when they have a session, their XDG_RUNTIME_DIR and D-Bus
    # session bus (dconf writes, gnome-extensions, systemctl --user and
    # flatpak --user all need those). Stdout/stderr pass through, so this
    # composes with run_capture. PATH is TARGET_PATH in every branch, so
    # whatever target_have_cmd found is what runs.
    local -a envs=(
        "HOME=$TARGET_HOME" "USER=$TARGET_USER" "LOGNAME=$TARGET_USER"
        "PATH=$TARGET_PATH" "LANG=${LANG:-C.UTF-8}"
    )
    local rt
    if rt="$(target_runtime_dir)"; then
        envs+=("XDG_RUNTIME_DIR=$rt")
        [[ -S "$rt/bus" ]] && envs+=("DBUS_SESSION_BUS_ADDRESS=unix:path=$rt/bus")
    fi
    [[ -n "${DISPLAY:-}" ]] && envs+=("DISPLAY=$DISPLAY")
    [[ -n "${WAYLAND_DISPLAY:-}" ]] && envs+=("WAYLAND_DISPLAY=$WAYLAND_DISPLAY")
    (
        # Tools that stat or write the cwd misbehave in /root.
        cd "$TARGET_HOME" 2>/dev/null || cd /
        if target_is_self; then
            exec env "${envs[@]}" "$@"
        elif have_cmd runuser; then
            exec runuser -u "$TARGET_USER" -- env "${envs[@]}" "$@"
        elif have_cmd setpriv; then
            exec setpriv --reuid="$TARGET_UID" --regid="$TARGET_GID" --init-groups \
                env "${envs[@]}" "$@"
        else
            exec sudo -u "$TARGET_USER" -- env "${envs[@]}" "$@"
        fi
    )
}

log_target_user() {
    local rt
    rt="$(target_runtime_dir)" || rt="none (not logged in: desktop and systemctl --user probes will be partial)"
    log_info "target user: $TARGET_USER (uid $TARGET_UID, gid $TARGET_GID, home $TARGET_HOME)"
    log_info "target user session: $rt"
}

# ---------------------------------------------------------------
# preflight helpers (policy lives in the calling script)
# ---------------------------------------------------------------
DEST_FSTYPE="" DEST_SOURCE="" DEST_TARGET=""

dest_mount_info() {
    # dest_mount_info <path> — sets DEST_FSTYPE/DEST_SOURCE/DEST_TARGET for
    # the filesystem the path is (or would be) on. Returns 1 without findmnt.
    DEST_FSTYPE="" DEST_SOURCE="" DEST_TARGET=""
    have_cmd findmnt || return 1
    local p
    p="$(_existing_parent "$1")"
    DEST_FSTYPE="$(findmnt -no FSTYPE -T "$p" 2>/dev/null | head -n1)"
    DEST_SOURCE="$(findmnt -no SOURCE -T "$p" 2>/dev/null | head -n1)"
    DEST_TARGET="$(findmnt -no TARGET -T "$p" 2>/dev/null | head -n1)"
    [[ -n "$DEST_FSTYPE" ]]
}

block_chain_has_crypt() {
    # block_chain_has_crypt <device> — true when the device or anything it
    # sits on is a dm-crypt mapping (LUKS, LVM-on-LUKS, LUKS-on-LVM, ...).
    local src="${1%%\[*}"            # btrfs reports /dev/x[/subvol]
    [[ "$src" == /dev/* ]] && have_cmd lsblk || return 1
    lsblk -s -r -n -o TYPE "$src" 2>/dev/null | grep -qx crypt
}

list_encrypted_mounts() {
    # Mounted filesystems that sit on dm-crypt, one per line:
    #   <mountpoint> TAB <source> TAB <fstype> TAB <avail bytes>
    # Skips the filesystem holding the target's home (that's the system
    # disk, never a backup destination) and non-POSIX filesystems.
    have_cmd findmnt || return 0
    local target src fstype avail home_mnt="" seen=" "
    [[ -n "${TARGET_HOME:-}" ]] && home_mnt="$(findmnt -no TARGET -T "$TARGET_HOME" 2>/dev/null || true)"
    while read -r target src fstype; do
        target="$(printf '%b' "$target")"       # findmnt -r escapes spaces as \x20
        case "$fstype" in ext4|ext3|xfs|btrfs|f2fs) ;; *) continue ;; esac
        [[ "$target" == "$home_mnt" || "$target" == / ]] && continue
        [[ "$seen" == *" ${src%%\[*} "* ]] && continue    # btrfs subvolumes of one device
        block_chain_has_crypt "$src" || continue
        seen+="${src%%\[*} "
        avail="$(df -P -B1 -- "$target" 2>/dev/null | awk 'NR==2 {print $4}')"
        printf '%s\t%s\t%s\t%s\n' "$target" "${src%%\[*}" "$fstype" "${avail:-0}"
    done < <(findmnt -rn -o TARGET,SOURCE,FSTYPE 2>/dev/null)
}

path_is_within() {
    # path_is_within <path> <dir> — both already canonical (realpath).
    [[ "$1" == "$2" || "$1" == "${2%/}/"* ]]
}

POWER_STATE=""        # ac | battery | unknown
BATTERY_PERCENT=""
read_power_state() {
    # Laptops expose a Mains adapter and/or USB-C (type USB) supplies;
    # any of them online means external power.
    POWER_STATE="unknown" BATTERY_PERCENT=""
    local d type have_batt=0 on_ac=0
    for d in /sys/class/power_supply/*; do
        [[ -r "$d/type" ]] || continue
        type="$(<"$d/type")"
        case "$type" in
            Mains|USB*)
                [[ -r "$d/online" && "$(<"$d/online")" == 1 ]] && on_ac=1 ;;
            Battery)
                # Peripherals (mice, headsets) also report Battery; only
                # count system batteries.
                [[ -r "$d/scope" && "$(<"$d/scope")" == Device ]] && continue
                have_batt=1
                [[ -z "$BATTERY_PERCENT" && -r "$d/capacity" ]] && BATTERY_PERCENT="$(<"$d/capacity")" ;;
        esac
    done
    if (( on_ac )); then POWER_STATE=ac
    elif (( have_batt )); then POWER_STATE=battery
    fi
}

SLEEP_INHIBIT_PID=""
take_sleep_inhibitor() {
    # take_sleep_inhibitor <why> — block suspend, idle actions and the lid
    # switch until this script exits. The lock is held by a helper that
    # exits on its own when this shell does (tail --pid), so a SIGKILLed
    # run can't leave the machine unable to sleep.
    have_cmd systemd-inhibit || return 1
    systemd-inhibit --what=sleep:idle:handle-lid-switch --mode=block \
        --who="scrolls backup" --why="$1" \
        tail --pid=$$ -f /dev/null &
    SLEEP_INHIBIT_PID=$!
    sleep 0.5
    if ! kill -0 "$SLEEP_INHIBIT_PID" 2>/dev/null; then
        wait "$SLEEP_INHIBIT_PID" 2>/dev/null || true
        SLEEP_INHIBIT_PID=""
        return 1
    fi
}
release_sleep_inhibitor() {
    [[ -n "$SLEEP_INHIBIT_PID" ]] || return 0
    kill "$SLEEP_INHIBIT_PID" 2>/dev/null || true
    SLEEP_INHIBIT_PID=""
}
add_cleanup_hook release_sleep_inhibitor

# ---------------------------------------------------------------
# destination URL handling (file://, smb://, cifs://, nfs://, plain path)
# ---------------------------------------------------------------
REMOTE_MOUNT_DIR=""
REMOTE_MOUNTED=0

cleanup_remote_mount() {
    if (( REMOTE_MOUNTED )); then
        log_info "unmounting remote: $REMOTE_MOUNT_DIR"
        sudo umount "$REMOTE_MOUNT_DIR" 2>/dev/null \
            || sudo umount -l "$REMOTE_MOUNT_DIR" 2>/dev/null \
            || true
        rmdir "$REMOTE_MOUNT_DIR" 2>/dev/null || true
        REMOTE_MOUNTED=0
    fi
}

mount_remote() {
    # mount_remote <url>
    # On success sets MOUNTED_DEST to a usable local path.
    local url="$1"
    local scheme rest
    scheme="${url%%://*}"
    rest="${url#*://}"

    # Unmount is called explicitly (last) by _run_cleanup_hooks, after the
    # run log has been copied onto the mounted destination.
    REMOTE_MOUNT_DIR="$(mktemp -d -t scrolls-bk-mnt.XXXXXX)"

    case "$scheme" in
        smb|cifs)
            local userpart="" hostpath="$rest"
            if [[ "$hostpath" == *"@"* ]]; then
                userpart="${hostpath%%@*}"
                hostpath="${hostpath#*@}"
            fi
            local host="${hostpath%%/*}"
            local sharepath="${hostpath#*/}"
            local share="${sharepath%%/*}"
            local subpath=""
            [[ "$sharepath" == */* ]] && subpath="/${sharepath#*/}"

            require_cmd mount.cifs cifs-utils
            local uid gid opts
            # Files on the share show up as owned by the target user, so the
            # backup stays usable by that user after the run.
            uid="${TARGET_UID:-$(id -u)}"
            gid="${TARGET_GID:-$(id -g)}"
            opts="rw,uid=${uid},gid=${gid},iocharset=utf8,vers=3.0"
            if [[ -n "${SMB_CREDENTIALS:-}" ]]; then
                opts+=",credentials=$SMB_CREDENTIALS"
            elif [[ -n "$userpart" ]]; then
                opts+=",username=$userpart"
            fi

            if dry; then
                log_dry "sudo mount -t cifs //${host}/${share} $REMOTE_MOUNT_DIR -o $opts"
                MOUNTED_DEST="$REMOTE_MOUNT_DIR$subpath"
                return 0
            fi

            log_info "mounting //${host}/${share} → $REMOTE_MOUNT_DIR"
            sudo mount -t cifs "//${host}/${share}" "$REMOTE_MOUNT_DIR" -o "$opts" \
                || die "cifs mount failed (//${host}/${share})"
            REMOTE_MOUNTED=1
            MOUNTED_DEST="$REMOTE_MOUNT_DIR$subpath"
            mkdir -p "$MOUNTED_DEST" \
                || die "could not create $MOUNTED_DEST under remote share"
            ;;
        nfs)
            local host="${rest%%/*}"
            local subpath="/${rest#*/}"
            require_cmd mount.nfs nfs-common
            if dry; then
                log_dry "sudo mount -t nfs ${host}:${subpath} $REMOTE_MOUNT_DIR"
                MOUNTED_DEST="$REMOTE_MOUNT_DIR"
                return 0
            fi
            log_info "mounting ${host}:${subpath} → $REMOTE_MOUNT_DIR"
            sudo mount -t nfs "${host}:${subpath}" "$REMOTE_MOUNT_DIR" \
                || die "nfs mount failed (${host}:${subpath})"
            REMOTE_MOUNTED=1
            MOUNTED_DEST="$REMOTE_MOUNT_DIR"
            ;;
        file)
            MOUNTED_DEST="$rest"
            ;;
        *)
            die "unknown destination scheme: $scheme  (expected file://, smb://, cifs://, nfs://, or a plain local path)"
            ;;
    esac
}

resolve_dest() {
    # Translate a user-supplied destination into a local path; mounts remote
    # filesystems on demand. Sets DEST (consumed by the calling script).
    local raw="$1"
    # shellcheck disable=SC2034  # DEST is consumed by sourcing scripts
    if [[ "$raw" =~ ^(smb|cifs|nfs|file):// ]]; then
        mount_remote "$raw"
        DEST="$MOUNTED_DEST"
    else
        DEST="$raw"
    fi
}

# ---------------------------------------------------------------
# hashing & manifest helpers
# ---------------------------------------------------------------
sha256_dir() {
    # sha256_dir <root>  → emits sha256sum lines for every regular file
    # under <root>, with paths relative to <root>. Output suitable for
    # `sha256sum --check` from inside <root>.
    local root="$1"
    ( cd "$root" && find . -type f \! -name SHA256SUMS \! -name SHA256SUMS.sig \
        -print0 | LC_ALL=C sort -z \
        | xargs -0 sha256sum )
}

json_str() {
    # json_str <text> — print <text> as a JSON string literal (quoted).
    local t="$1"
    t="${t//\\/\\\\}"
    t="${t//\"/\\\"}"
    t="${t//$'\n'/\\n}"
    t="${t//$'\t'/\\t}"
    t="${t//$'\r'/\\r}"
    printf '"%s"' "$t"
}

human_bytes() {
    # human_bytes <bytes>
    local b="${1:-0}"
    if have_cmd numfmt; then
        numfmt --to=iec-i --suffix=B --format='%.1f' "$b"
    elif   (( b >= 1073741824 )); then awk -v b="$b" 'BEGIN{printf "%.1fG", b/1073741824}'
    elif   (( b >= 1048576 ));    then awk -v b="$b" 'BEGIN{printf "%.1fM", b/1048576}'
    elif   (( b >= 1024 ));       then awk -v b="$b" 'BEGIN{printf "%.1fK", b/1024}'
    else printf '%dB' "$b"
    fi
}

# ---------------------------------------------------------------
# self-test (run only when executed directly, never when sourced)
# ---------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "${0:-}" ]]; then
    cat >&2 <<'EOF'
backup-lib.sh is a shared library; source it from backup-system.sh or
restore-system.sh rather than running it directly.
EOF
    exit 64
fi
