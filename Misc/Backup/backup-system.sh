#!/usr/bin/env bash
# backup-system.sh — distro-agnostic, encrypted, compressed system backup.
#
# Captures package inventories, desktop/session metadata, system snapshot,
# and rsync-staged tarballs of /etc, the target user's home, and custom paths.
# Each archive is streamed through zstd and encrypted with GPG.
#
# Default mode is --dry-run; pass --execute to actually write to disk.
# Run `./backup-system.sh --help` for full usage.

set -Eeuo pipefail

VERSION="0.1.0"
SCRIPT="$(basename "$0")"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

# shellcheck source=backup-lib.sh
source "$SCRIPT_DIR/backup-lib.sh"

# Surface every errexit failure with line + command + status so the script
# can never just disappear silently (the original TUI symptom).
on_err() {
    local rc=$?
    log_error "errexit at ${BASH_SOURCE[1]:-?}:${BASH_LINENO[0]:-?} — \"${BASH_COMMAND}\" (rc=$rc)"
    exit "$rc"
}
trap on_err ERR

# ---------------------------------------------------------------
# defaults  (every flag below is overridable on the command line)
# ---------------------------------------------------------------
DRY_RUN=1
DEST=""
USE_TUI="auto"
GPG_RECIPIENT=""
GPG_SYMMETRIC=0
NO_ENCRYPT=0
ENCRYPT_ALL=0
IMMUTABLE=0
KEEP_STAGING=0
LINK_DEST=""
ZSTD_LEVEL=19
SMB_CREDENTIALS=""
VERBOSE=0
DEBUG=0
COMPUTE_ETA=1
ETA_BUDGET=90               # total seconds the ETA probe may consume
HEARTBEAT_INTERVAL=15       # seconds between "still working" messages
TARGET_USER_ARG=""          # --user; default: the user who ran sudo
SPACE_CHECK=1               # refuse to start when the destination is too small
ALLOW_UNENCRYPTED_DEST=0    # --no-encrypt onto a non-LUKS destination
DEST_IS_REMOTE=0
MODE="archive"              # archive | mirror
CROSS_FS=0                  # mirror: follow mounts below the sources
VERIFY_MODE="auto"          # mirror: auto | none | quick | checksum
declare -a USER_EXCLUDES=() # --exclude-from FILE (home section)

# Sections in default order. Each one may be skipped via --skip.
declare -a ALL_SECTIONS=(packages desktop system etc home custom)
declare -a SECTIONS=("${ALL_SECTIONS[@]}")
declare -a DEFAULT_CUSTOM_PATHS=(/usr/local/etc /opt /var/spool/cron /root)
declare -a CUSTOM_PATHS=("${DEFAULT_CUSTOM_PATHS[@]}")
declare -a ORIGINAL_ARGV=()

usage() {
    cat <<EOF
$SCRIPT v$VERSION — distro-agnostic system backup (mirror or archive)

QUICK START
    ./$SCRIPT
        First time: a wizard. After that: a dry run with your saved
        settings (measures, checks the destination, writes nothing).
    ./$SCRIPT --execute
        The real run, with your saved settings.
    ./$SCRIPT --tui
        Run the wizard again to change the settings.
    ./$SCRIPT --mode mirror --dest /media/\$USER/Disk \\
        --exclude-from ~/.config/scrolls/excludes-home.local --save-config
        Save settings without the wizard.
    Mirror mode re-runs itself through sudo when it needs root.

SETTINGS FILE  (~/.config/scrolls/backup.conf of the user being backed up)
    key=value lines; flags on the command line override them. Keys:
    mode dest include skip exclude_from custom_path verify cross_fs
    allow_unencrypted_dest no_encrypt gpg_recipient. "~/" = that home.
    --execute is never saved: a bare run is always a dry run.
    --config FILE       Use FILE instead.
    --no-config         Ignore the settings file.
    --save-config       Write the current settings (flags + file) and exit.

USAGE
    $SCRIPT --dest <PATH|smb://...|nfs://...|file://...> [options]

REQUIRED
    --dest PATH         Where to write the backup. Accepts:
                          /local/path
                          file:///local/path
                          smb://[user@]host/share[/subpath]
                          cifs://[user@]host/share[/subpath]
                          nfs://host/exported/path
                        Remote schemes mount to a temp dir for the run.

MODE
    --mode archive      (default) Compressed tar.zst archives per section,
                        optionally gpg-encrypted. Needs ~2x the data size
                        on the destination while it runs.
    --mode mirror       A plain, resumable rsync tree on a LOCAL disk that
                        is on LUKS/dm-crypt (or --allow-unencrypted-dest):
                          <dest>/<host>/mirror/{home/<user>,etc,custom/...}
                        Needs ~1x the data size. Rerunning resumes and only
                        copies what changed. A COMPLETE file is written
                        only when every section copied (and verified, when
                        a verify pass runs; see --verify).
                        Requires root. No gpg layer (the disk is encrypted).
    --verify MODE       mirror: auto (default) | quick | checksum | none.
                        quick = an rsync itemize pass over everything
                        (size+mtime, owners, perms, ACLs, xattrs); checksum
                        also re-reads all data (hours on a large home).
                        auto = quick on the first run into an empty mirror,
                        skipped on later runs: every pass walks the whole
                        mirror (~30+ min on a USB hard disk with millions
                        of files), and rsync already checksums each file
                        it transfers.
    --cross-fs          mirror: also descend into other filesystems mounted
                        below a source (default: stay on one filesystem, so
                        NFS/sshfs/FUSE mounts inside home are not copied).

SAFETY (default: dry-run is ON)
    --dry-run           Preview only. No files written. (DEFAULT)
    --execute           Disable dry-run; actually perform the backup.

ENCRYPTION
    --gpg-recipient ID  GPG key ID, fingerprint, or email for asymmetric
                        encryption. Use this for unattended runs.
    --gpg-symmetric     Use passphrase-based symmetric encryption (AES256).
                        Script prompts for a passphrase once and feeds it
                        to gpg via --pinentry-mode loopback.
    --no-encrypt        Skip encryption entirely. Archives are written as
                        plain .tar.zst files. ONLY use when the destination
                        is already encrypted (LUKS, encrypted NAS, BitLocker)
                        or for low-security data (router configs etc.).
                        Anyone with read access can read the contents.
                        Refused unless the destination sits on a LUKS/
                        dm-crypt device; see --allow-unencrypted-dest.
    --allow-unencrypted-dest
                        Accept --no-encrypt onto a destination that is not
                        on dm-crypt (plain USB disk, NAS share).
    --encrypt-all       Encrypt the package/system inventories too.
                        (Default: leave them as plain text so you can read
                        them on a fresh install before decrypting anything.)
                        Has no effect when combined with --no-encrypt.

CONTENT
    --include LIST      Comma-separated sections to include.
                        Available: ${ALL_SECTIONS[*]}
                        Default: all
    --skip LIST         Comma-separated sections to skip.
    --custom-path PATH  Add an extra absolute path to the 'custom' archive.
                        Repeatable.
    --exclude-from FILE Extra rsync exclude patterns for the home section,
                        e.g. a personal list kept outside this repo.
                        Repeatable. In mirror mode "/X/" means $HOME/X.
    --user NAME         Whose home and per-user state (dconf, flatpak --user,
                        systemctl --user, pipx, cargo, ...) to capture.
                        Default: the user who ran sudo/doas/pkexec, else the
                        current user. As root without sudo (su -, root
                        login), 'home' requires --user.

REMOTE / TRANSPORT
    --smb-credentials FILE
                        Path to a CIFS credentials file (username=,
                        password=, domain=). Otherwise rely on user@ in URL
                        or kerberos.

ARCHIVE TUNING
    --zstd-level N      Compression level 1-22. Default: $ZSTD_LEVEL.
    --link-dest DIR     Path to a previous backup session's directory.
                        rsync will hardlink unchanged files (cheap snapshot
                        chain — manual incremental until borg lands).
    --keep-staging      Don't delete the rsync staging tree after archive
                        creation. Useful for browsing without decryption.
    --immutable         After writing, set output to chattr +i (ext4/xfs/
                        btrfs only; requires root). Off by default.

INTERFACE
    --tui               Force interactive whiptail walkthrough.
    --no-tui            Force non-interactive (flags only).
    -v, --verbose       Echo every shell command before running it.
    --debug             set -x style trace + diagnostic output. Use this
                        when the TUI seems to exit without explanation.

PREFLIGHT (runs in dry-run too)
    Before any data is copied the script refuses a destination that is
    inside a source, on vfat/exfat/ntfs, unencrypted with --no-encrypt, or
    too small for the measured workload. With --execute it also takes a
    systemd sleep/lid-switch inhibitor for the length of the run and warns
    when on battery.
    --no-space-check    Skip the free-space check. The size measurement is
                        then capped by --eta-budget.

ETA / PROGRESS
    --no-eta            Don't print a time projection.
    --eta-budget SEC    Max seconds the size probe may take when
                        --no-space-check is set. Default: 90. (With the
                        space check on, the probe always runs to the end.)
    --heartbeat SEC     How often to log "still working" during the tar/zstd
                        pipeline (rsync has its own progress line). 0 = off.
                        Default: 15.

OTHER
    -h, --help          This message.
    --version           Print version and exit.

EXAMPLES

  Preview a backup to a local SSD (no writes happen):
      $SCRIPT --dest /mnt/backup --gpg-recipient alex.m@controld.com

  Run for real to a CIFS share, key-based encryption:
      $SCRIPT --dest smb://nas.local/backups/witchhammer \\
              --smb-credentials ~/.smbcreds \\
              --gpg-recipient 0xDEADBEEFCAFEBABE \\
              --execute

  Symmetric (passphrase) backup, all sections, into NFS:
      $SCRIPT --dest nfs://nas.local/volume1/backups \\
              --gpg-symmetric --execute

  Hardlink-based snapshot relative to last good run:
      $SCRIPT --dest /mnt/backup \\
              --link-dest /mnt/backup/witchhammer-2026-05-01T120000Z \\
              --gpg-recipient alex.m@controld.com --execute
EOF
}

version() { printf '%s %s\n' "$SCRIPT" "$VERSION"; }

# ---------------------------------------------------------------
# argv parsing
# ---------------------------------------------------------------
parse_args() {
    while (( $# )); do
        case "$1" in
            --dest)            DEST="$2"; shift 2 ;;
            --dest=*)          DEST="${1#*=}"; shift ;;
            --dry-run)         DRY_RUN=1; shift ;;
            --execute)         DRY_RUN=0; shift ;;
            --gpg-recipient)   GPG_RECIPIENT="$2"; shift 2 ;;
            --gpg-recipient=*) GPG_RECIPIENT="${1#*=}"; shift ;;
            --gpg-symmetric)   GPG_SYMMETRIC=1; shift ;;
            --no-encrypt)      NO_ENCRYPT=1; shift ;;
            --allow-unencrypted-dest) ALLOW_UNENCRYPTED_DEST=1; shift ;;
            --no-space-check)  SPACE_CHECK=0; shift ;;
            --mode)            MODE="$2"; shift 2 ;;
            --mode=*)          MODE="${1#*=}"; shift ;;
            --verify)          VERIFY_MODE="$2"; shift 2 ;;
            --verify=*)        VERIFY_MODE="${1#*=}"; shift ;;
            --cross-fs)        CROSS_FS=1; shift ;;
            --exclude-from)    USER_EXCLUDES+=("$2"); shift 2 ;;
            --exclude-from=*)  USER_EXCLUDES+=("${1#*=}"); shift ;;
            --config)          shift 2 ;;            # handled by prescan_args
            --config=*|--no-config) shift ;;
            --save-config)     SAVE_CONFIG=1; shift ;;
            --encrypt-all)     ENCRYPT_ALL=1; shift ;;
            --include)         IFS=',' read -ra SECTIONS <<<"$2"; shift 2 ;;
            --include=*)       IFS=',' read -ra SECTIONS <<<"${1#*=}"; shift ;;
            --skip)            _apply_skip "$2"; shift 2 ;;
            --skip=*)          _apply_skip "${1#*=}"; shift ;;
            --custom-path)     CUSTOM_PATHS+=("$2"); shift 2 ;;
            --custom-path=*)   CUSTOM_PATHS+=("${1#*=}"); shift ;;
            --user)            TARGET_USER_ARG="$2"; shift 2 ;;
            --user=*)          TARGET_USER_ARG="${1#*=}"; shift ;;
            --smb-credentials) SMB_CREDENTIALS="$2"; shift 2 ;;
            --smb-credentials=*) SMB_CREDENTIALS="${1#*=}"; shift ;;
            --zstd-level)      ZSTD_LEVEL="$2"; shift 2 ;;
            --zstd-level=*)    ZSTD_LEVEL="${1#*=}"; shift ;;
            --link-dest)       LINK_DEST="$2"; shift 2 ;;
            --link-dest=*)     LINK_DEST="${1#*=}"; shift ;;
            --keep-staging)    KEEP_STAGING=1; shift ;;
            --immutable)       IMMUTABLE=1; shift ;;
            --tui)             USE_TUI=yes; shift ;;
            --no-tui)          USE_TUI=no; shift ;;
            -v|--verbose)      VERBOSE=1; shift ;;
            --debug)           DEBUG=1; VERBOSE=1; shift ;;
            --no-eta)          COMPUTE_ETA=0; shift ;;
            --eta-budget)      ETA_BUDGET="$2"; shift 2 ;;
            --eta-budget=*)    ETA_BUDGET="${1#*=}"; shift ;;
            --heartbeat)       HEARTBEAT_INTERVAL="$2"; shift 2 ;;
            --heartbeat=*)     HEARTBEAT_INTERVAL="${1#*=}"; shift ;;
            -h|--help)         usage; exit 0 ;;
            --version)         version; exit 0 ;;
            *)                 die "unknown argument: $1  (try --help)" ;;
        esac
    done
}

_apply_skip() {
    local skip_csv="$1"
    local -A skipset=()
    local s
    local -a skips
    IFS=',' read -ra skips <<<"$skip_csv"
    for s in "${skips[@]}"; do skipset[$s]=1; done
    local -a kept=()
    for s in "${SECTIONS[@]}"; do
        [[ -n "${skipset[$s]:-}" ]] || kept+=("$s")
    done
    SECTIONS=("${kept[@]}")
}

# ---------------------------------------------------------------
# tooling probe
# ---------------------------------------------------------------
detect_tools() {
    require_cmd rsync rsync
    require_cmd sha256sum coreutils
    if [[ "$MODE" == mirror ]]; then
        require_cmd flock util-linux
    else
        require_cmd tar   tar
        require_cmd zstd  zstd
        require_cmd gpg   "gnupg or gnupg2"
    fi
    have_cmd jq      || log_warn "jq not found — manifest will be written without pretty-printing"
}

# ---------------------------------------------------------------
# GPG environment + passphrase setup
# ---------------------------------------------------------------
PASSPHRASE_FILE=""

shred_passphrase_file() {
    if [[ -n "$PASSPHRASE_FILE" && -f "$PASSPHRASE_FILE" ]]; then
        if have_cmd shred; then
            shred -u "$PASSPHRASE_FILE" 2>/dev/null || rm -f "$PASSPHRASE_FILE"
        else
            rm -f "$PASSPHRASE_FILE"
        fi
    fi
}
add_cleanup_hook shred_passphrase_file

# Always have GPG_TTY exported so any pinentry call (e.g. for asymmetric
# signing) can find a real terminal even when invoked via sudo / pipes.
configure_gpg_env() {
    if [[ -z "${GPG_TTY:-}" && -t 0 ]]; then
        local t
        t="$(tty 2>/dev/null || true)"
        [[ "$t" == /dev/* ]] && export GPG_TTY="$t"
    fi
    # When run as root for another user, point gpg at that user's keyring;
    # otherwise asymmetric mode would look in /root/.gnupg and fail to find
    # the key. (gpg itself still runs as root; reworked in Phase B.)
    # Nothing is gpg-encrypted in these modes, so leave GNUPGHOME alone: a
    # root gpg pointed at a user's keyring leaves root-owned files there.
    if (( NO_ENCRYPT )) || [[ "$MODE" == mirror ]]; then return 0; fi
    if ! target_is_self && [[ -z "${GNUPGHOME:-}" ]]; then
        local user_gnupg="$TARGET_HOME/.gnupg"
        if [[ -d "$user_gnupg" ]]; then
            export GNUPGHOME="$user_gnupg"
            log_info "running as root: GNUPGHOME=$GNUPGHOME (using $TARGET_USER's keyring)"
        fi
    fi
}

# Read the symmetric passphrase ONCE and stash it in a 0600 temp file. gpg
# then reads it via --pinentry-mode loopback --passphrase-file, so no TTY
# pinentry call is needed and the same passphrase works for every archive.
setup_passphrase() {
    (( NO_ENCRYPT )) && return 0
    (( GPG_SYMMETRIC )) || return 0
    dry && { log_dry "would prompt for symmetric passphrase"; return 0; }

    PASSPHRASE_FILE="$(mktemp -t scrolls-pp.XXXXXX)"
    chmod 0600 "$PASSPHRASE_FILE"

    local p1 p2 rc=0
    if have_tui; then
        p1="$(tui_password "Encryption passphrase" \
            "Enter passphrase for symmetric encryption (used for every archive in this run):")" || rc=$?
        if (( rc != 0 )); then tui_explain_rc "$rc"; exit 1; fi
        p2="$(tui_password "Encryption passphrase" "Confirm passphrase:")" || rc=$?
        if (( rc != 0 )); then tui_explain_rc "$rc"; exit 1; fi
    else
        log_info "symmetric encryption: enter passphrase (used for every archive in this run)"
        # Prompt on the terminal directly: fd 2 is the line-buffered log
        # pipe, which would hold back a prompt that has no trailing newline.
        { : </dev/tty; } 2>/dev/null || die "symmetric mode needs a terminal for the passphrase prompt"
        printf 'Passphrase: ' >/dev/tty; IFS= read -rs p1 </dev/tty; printf '\n' >/dev/tty
        printf 'Confirm:    ' >/dev/tty; IFS= read -rs p2 </dev/tty; printf '\n' >/dev/tty
    fi

    [[ "$p1" == "$p2" ]] || die "passphrases do not match"
    (( ${#p1} >= 8 ))    || die "passphrase too short (need at least 8 characters)"

    printf '%s' "$p1" >"$PASSPHRASE_FILE"
    log_info "passphrase captured (held in 0600 temp file, shredded on exit)"
}

# Compose gpg args into the named array. Routes around pinentry/TTY issues
# entirely in the symmetric case. Caller must check NO_ENCRYPT first — this
# helper is only meaningful when encryption is active.
build_gpg_args() {
    local -n _out="$1"
    _out=(--batch --yes --quiet)
    if (( GPG_SYMMETRIC )); then
        _out+=(
            --symmetric
            --cipher-algo AES256
            --pinentry-mode loopback
            --passphrase-file "$PASSPHRASE_FILE"
        )
    else
        _out+=(--encrypt --recipient "$GPG_RECIPIENT" --trust-model always)
    fi
}

# Helper for callers: archive extension reflects encryption mode so the
# filename itself tells you whether a .gpg layer is in the pipeline.
archive_extension() {
    if (( NO_ENCRYPT )); then printf 'tar.zst'
    else                     printf 'tar.zst.gpg'
    fi
}

# ---------------------------------------------------------------
# Heartbeat — background ticker that prints "still working" during ops
# that have no native progress output (tar | zstd | gpg pipeline). rsync
# itself uses --info=progress2 so this is only needed for the compress leg.
# ---------------------------------------------------------------
HEARTBEAT_PID=""
start_heartbeat() {
    (( HEARTBEAT_INTERVAL > 0 )) || return 0
    local msg="$1"
    (
        # Don't hold the mirror lock: an outliving heartbeat would keep
        # the destination busy (no unmount) and the lock taken (no rerun).
        [[ -n "${MIRROR_LOCK_FD:-}" ]] && exec {MIRROR_LOCK_FD}>&-
        # Sleep in the background and wait for it, so stop_heartbeat's
        # TERM ends the sleep too instead of orphaning it.
        local sp=""
        trap '[[ -n "$sp" ]] && kill "$sp" 2>/dev/null; exit 0' TERM
        # Subshell — capture relative start time
        local start_ts=$EPOCHSECONDS elapsed h m s
        # Bash 5+: EPOCHSECONDS. Fall back to $(date +%s) on older shells.
        [[ -n "${start_ts:-}" ]] || start_ts="$(date +%s)"
        while sleep "$HEARTBEAT_INTERVAL" & sp=$!; wait "$sp"; do
            local now=${EPOCHSECONDS:-$(date +%s)}
            elapsed=$((now - start_ts))
            h=$((elapsed / 3600)); m=$(( (elapsed % 3600) / 60 )); s=$((elapsed % 60))
            printf '%(%F %T)T %s[work]%s %s … still running (%dh%02dm%02ds elapsed)\n' \
                -1 "$C_DIM" "$C_RST" "$msg" "$h" "$m" "$s" >&2
        done
    ) &
    HEARTBEAT_PID=$!
}

stop_heartbeat() {
    if [[ -n "$HEARTBEAT_PID" ]]; then
        kill "$HEARTBEAT_PID" 2>/dev/null || true
        wait "$HEARTBEAT_PID" 2>/dev/null || true
        HEARTBEAT_PID=""
    fi
}
add_cleanup_hook stop_heartbeat

# ---------------------------------------------------------------
# Workload measurement: one `rsync --dry-run --stats` per archive
# section, because that is the only probe that honours the exclude
# files (du would badly over-count .cache, node_modules, Steam libraries).
# The free-space check and the ETA both read the result.
#
# With the space check on, the probe has no time limit: a capped probe
# could under-count and let a too-small disk through. With only the ETA
# wanted, it is capped at ETA_BUDGET seconds as before.
# ---------------------------------------------------------------
declare -A SECTION_BYTES=() SECTION_FILES=()
WORKLOAD_BYTES=0 WORKLOAD_FILES=0 WORKLOAD_MAX_SECTION=0
WORKLOAD_INCOMPLETE=0 WORKLOAD_MEASURED=0

measure_workload() {
    (( SPACE_CHECK || COMPUTE_ETA )) || return 0
    if [[ "$MODE" == mirror ]]; then
        log_info "measuring what still has to be copied (rsync dry-run against the existing mirror)"
        measure_mirror
        return 0
    fi
    local deadline=0
    if (( SPACE_CHECK )); then
        log_info "measuring what will be copied (rsync dry-run over the sources; no time limit while the space check is on)"
    else
        deadline=$(( $(date +%s) + ETA_BUDGET ))
        log_info "estimating workload (cap: ${ETA_BUDGET}s; pass --no-eta to skip)"
    fi

    local s f
    for s in "${SECTIONS[@]}"; do
        local -a probe_sources=()
        case "$s" in
            etc)    probe_sources=(/etc) ;;
            home)   probe_sources=("$TARGET_HOME") ;;
            custom) probe_sources=("${CUSTOM_PATHS[@]}") ;;
            *)      SECTION_BYTES[$s]=524288; SECTION_FILES[$s]=50   # inventory: ~0.5 MB guess
                    WORKLOAD_BYTES=$((WORKLOAD_BYTES + 524288))
                    WORKLOAD_FILES=$((WORKLOAD_FILES + 50))
                    continue ;;
        esac

        local -a present=()
        local p
        for p in "${probe_sources[@]}"; do
            [[ -e "$p" ]] && present+=("$p")
        done
        (( ${#present[@]} )) || continue

        local -a limit=()
        if (( deadline )); then
            local remaining=$((deadline - $(date +%s)))
            if (( remaining < 3 )); then
                WORKLOAD_INCOMPLETE=1
                log_warn "[measure] section '$s' skipped: ETA budget exhausted"
                continue
            fi
            limit=(timeout "$remaining")
        fi

        local -a probe_args=(
            --archive --acls --xattrs --hard-links --numeric-ids
            --dry-run --stats
        )
        [[ -f "$SCRIPT_DIR/excludes-common.txt" ]] && probe_args+=(--exclude-from="$SCRIPT_DIR/excludes-common.txt")
        case "$s" in
            home)        probe_args+=(--exclude-from="$SCRIPT_DIR/excludes-home.txt")
                         for f in "${USER_EXCLUDES[@]}"; do probe_args+=(--exclude-from="$f"); done ;;
            etc|custom)  probe_args+=(--exclude-from="$SCRIPT_DIR/excludes-system.txt") ;;
        esac

        local probe_out="" probe_rc=0 started=$SECONDS
        # A big home takes minutes to walk and prints nothing until done;
        # say what is happening and keep a heartbeat so it can't pass for
        # a hang.
        log_info "[measure] $s: scanning ${present[*]}"
        start_heartbeat "[measure] $s: scanning file tree"
        # --dry-run never writes, so the sentinel target needn't exist.
        # rc 23/24 (unreadable/vanished files) still print valid stats.
        probe_out="$("${limit[@]}" rsync "${probe_args[@]}" \
            "${present[@]}" /tmp/scrolls-measure-target/ 2>/dev/null)" || probe_rc=$?
        stop_heartbeat

        if (( probe_rc == 124 )); then
            log_warn "[measure] section '$s' probe timed out: ETA will be a lower bound"
            WORKLOAD_INCOMPLETE=1
            continue
        fi

        local section_bytes section_files
        section_bytes="$(awk '/^Total file size:/ {gsub(/,/, "", $4); print $4; exit}' <<<"$probe_out")"
        section_files="$(awk '/^Number of files:/ {gsub(/,/, "", $4); print $4; exit}' <<<"$probe_out")"
        if ! [[ "$section_bytes" =~ ^[0-9]+$ && "$section_files" =~ ^[0-9]+$ ]]; then
            log_warn "[measure] section '$s': could not read rsync stats (rc=$probe_rc)"
            WORKLOAD_INCOMPLETE=1
            continue
        fi
        SECTION_BYTES[$s]=$section_bytes
        SECTION_FILES[$s]=$section_files
        log_info "[measure] $s: $section_files files, $(human_bytes "$section_bytes") ($((SECONDS - started))s)"
        WORKLOAD_BYTES=$((WORKLOAD_BYTES + section_bytes))
        WORKLOAD_FILES=$((WORKLOAD_FILES + section_files))
        (( section_bytes > WORKLOAD_MAX_SECTION )) && WORKLOAD_MAX_SECTION=$section_bytes
    done
    WORKLOAD_MEASURED=1
}

print_eta() {
    (( COMPUTE_ETA && WORKLOAD_MEASURED )) || return 0
    if (( WORKLOAD_BYTES == 0 )); then
        log_info "[eta] no measurable data: skipping estimate"
        return 0
    fi

    # Throughput numbers below come from ad-hoc benchmarking on a typical
    # multi-core laptop. They will be off by 2x in either direction on
    # very fast or very slow hardware. The point is to give the user a
    # signal, not a precise SLO.
    local throughput_mb
    if [[ "$MODE" == mirror ]]; then
        # Plain copy. The first real run (1.5 TiB, 14M files, USB disk on
        # LUKS, ACLs + xattrs) averaged ~40 MB/s; small files dominate.
        # Resumed runs only copy the changes, so they are far shorter.
        throughput_mb=40
    elif (( NO_ENCRYPT )); then
        if   (( ZSTD_LEVEL <= 3 ));  then throughput_mb=300
        elif (( ZSTD_LEVEL <= 9 ));  then throughput_mb=180
        elif (( ZSTD_LEVEL <= 15 )); then throughput_mb=130
        else                              throughput_mb=90
        fi
    else
        if   (( ZSTD_LEVEL <= 3 ));  then throughput_mb=250
        elif (( ZSTD_LEVEL <= 9 ));  then throughput_mb=160
        elif (( ZSTD_LEVEL <= 15 )); then throughput_mb=110
        else                              throughput_mb=70
        fi
    fi

    local eta_seconds=$(( WORKLOAD_BYTES / (throughput_mb * 1024 * 1024) ))
    (( eta_seconds < 1 )) && eta_seconds=1
    local h=$((eta_seconds / 3600))
    local m=$(( (eta_seconds % 3600) / 60 ))
    local _s=$((eta_seconds % 60))

    log_info "[eta] total workload: $WORKLOAD_FILES files, $(human_bytes "$WORKLOAD_BYTES")"
    local label="${h}h ${m}m ${_s}s"
    if (( WORKLOAD_INCOMPLETE )); then
        log_warn "[eta] estimated minimum time: $label  (incomplete: actual will be larger)"
    else
        local extra=""
        if [[ "$MODE" == mirror ]] && (( MIRROR_RERUN )); then
            extra=", plus walking source and mirror once (~30+ min for millions of files on a USB hard disk)"
        elif [[ "$MODE" == mirror ]]; then
            extra=", plus a verify pass"
        fi
        log_info "[eta] estimated time: $label  (assumes ~${throughput_mb} MB/s; coarse estimate$extra)"
    fi
}

# ---------------------------------------------------------------
# Mirror mode: a plain rsync tree on an encrypted local disk.
#
#   <dest>/<host>/mirror/home/<user>/   <- $TARGET_HOME/
#                 mirror/etc/           <- /etc/
#                 mirror/custom/<path>/ <- each --custom-path
#                 inventories/          <- packages, desktop, system
#                 logs/<run-ts>/        <- run.log, run-context.txt, rsync log, verify lists
#                 manifest.json, failed-paths.txt, COMPLETE
#
# The host folder is fixed (no timestamp), so rerunning after any failure
# resumes: rsync skips what is already there, --partial-dir keeps
# half-copied large files, and --delete-after makes the result an exact
# mirror of the source at the time of the last run. COMPLETE is removed
# when a run starts and written only after every section copied, the
# verify pass ran, and the data was flushed to disk.
# ---------------------------------------------------------------
HOST_DIR="" MIRROR_DIR="" RUN_TS="" RUN_LOG_DIR="" RSYNC_LOG=""
declare -a MIRROR_ARGS=()
declare -a JOB_SECTION=() JOB_SRC=() JOB_DST=()
declare -A JOB_RC=() JOB_VERIFY=() JOB_V_NEW=() JOB_V_CHANGED=() JOB_V_DELETED=() JOB_V_META=()
MIRROR_LOCK_FD=""
MIRROR_RERUN=0          # an earlier run left a manifest in this host folder
MIRROR_PREV_BYTES=0 MIRROR_PREV_FILES=0 MIRROR_PREV_SRC=""
SOURCE_BYTES=0 SOURCE_FILES=0
EFFECTIVE_VERIFY=""     # what --verify auto resolved to for this run
declare -A JOB_BYTES=()

mirror_layout() {
    local host
    host="$(hostname 2>/dev/null || uname -n)"
    HOST_DIR="$DEST/${host:-host}"
    MIRROR_DIR="$HOST_DIR/mirror"
    RUN_TS="$(date -u +%Y%m%dT%H%M%SZ)"
    RUN_LOG_DIR="$HOST_DIR/logs/$RUN_TS"
}

mirror_jobs() {
    # One rsync job per source directory. Trailing slashes everywhere, so
    # exclude patterns anchored with "/" are relative to the source root
    # (e.g. "/ISO/" in an --exclude-from file means ~/ISO).
    JOB_SECTION=() JOB_SRC=() JOB_DST=()
    local s p
    for s in "${SECTIONS[@]}"; do
        case "$s" in
            etc)
                JOB_SECTION+=(etc) JOB_SRC+=(/etc) JOB_DST+=("$MIRROR_DIR/etc") ;;
            home)
                JOB_SECTION+=(home) JOB_SRC+=("$TARGET_HOME") JOB_DST+=("$MIRROR_DIR/home/$TARGET_USER") ;;
            custom)
                for p in "${CUSTOM_PATHS[@]}"; do
                    if [[ -d "$p" ]]; then
                        JOB_SECTION+=(custom) JOB_SRC+=("${p%/}") JOB_DST+=("$MIRROR_DIR/custom${p%/}")
                    elif [[ -e "$p" ]]; then
                        log_warn "[custom] $p is not a directory; mirror mode copies directories only (skipped)"
                    else
                        log_warn "[custom] skipping non-existent source: $p"
                    fi
                done ;;
        esac
    done
}

mirror_rsync_args() {
    # mirror_rsync_args <section> — sets MIRROR_ARGS. The measurement, the
    # copy and the verify pass all use this, so they agree on what's in.
    local section="$1"
    MIRROR_ARGS=(
        --archive --hard-links --acls --xattrs --numeric-ids --sparse
        --delete-after --partial-dir=.rsync-partial
    )
    (( CROSS_FS )) || MIRROR_ARGS+=(--one-file-system)
    [[ -f "$SCRIPT_DIR/excludes-common.txt" ]] && MIRROR_ARGS+=(--exclude-from="$SCRIPT_DIR/excludes-common.txt")
    case "$section" in
        home)
            MIRROR_ARGS+=(--exclude-from="$SCRIPT_DIR/excludes-home.txt")
            local f
            for f in "${USER_EXCLUDES[@]}"; do MIRROR_ARGS+=(--exclude-from="$f"); done ;;
        etc|custom)
            MIRROR_ARGS+=(--exclude-from="$SCRIPT_DIR/excludes-system.txt") ;;
    esac
}

mirror_load_previous() {
    # Later runs must not walk the whole mirror just to measure (on a USB
    # hard disk that is ~30+ min for 14M files). The last run records how
    # much the mirror holds; that, plus a scan of the source alone, is
    # enough to bound the space this run can need.
    MIRROR_RERUN=0 MIRROR_PREV_BYTES=0 MIRROR_PREV_FILES=0 MIRROR_PREV_SRC=""
    local m="$HOST_DIR/manifest.json" v
    [[ -f "$m" ]] || return 0
    MIRROR_RERUN=1
    v="$(sed -n 's/^ *"mirror_bytes": *\([0-9][0-9]*\).*/\1/p' "$m" | head -n1)"
    if [[ -n "$v" ]]; then
        MIRROR_PREV_BYTES=$v MIRROR_PREV_SRC="manifest"
    else
        # Manifest from before mirror_bytes was recorded: use the disk's
        # used space. Exact when the disk holds only this mirror; if it
        # holds other data too, the estimate errs low, and a disk that
        # fills mid-run just stops rsync (no COMPLETE; rerun resumes).
        MIRROR_PREV_BYTES="$(df -P -B1 -- "$HOST_DIR" 2>/dev/null | awk 'NR==2 {print $3}')"
        [[ "$MIRROR_PREV_BYTES" =~ ^[0-9]+$ ]] || MIRROR_PREV_BYTES=0
        MIRROR_PREV_SRC="disk used space (manifest predates mirror_bytes)"
    fi
    v="$(sed -n 's/^ *"mirror_files": *\([0-9][0-9]*\).*/\1/p' "$m" | head -n1)"
    [[ -n "$v" ]] && MIRROR_PREV_FILES=$v
    return 0
}

measure_mirror() {
    # What a mirror run still has to copy: the same rsync, dry-run, aimed
    # at the existing mirror. First run = everything; a resumed run = only
    # what is missing or changed.
    local i probe_dst probe_out probe_rc started bytes files
    (( MIRROR_RERUN )) && log_info "[measure] later run: scanning the sources only (the mirror itself is not walked)"
    for i in "${!JOB_SRC[@]}"; do
        mirror_rsync_args "${JOB_SECTION[$i]}"
        probe_dst="${JOB_DST[$i]}"
        if (( MIRROR_RERUN )) || [[ ! -d "$probe_dst" ]]; then
            probe_dst="/tmp/scrolls-measure-target-$$"
        fi
        log_info "[measure] ${JOB_SECTION[$i]}: scanning ${JOB_SRC[$i]}"
        start_heartbeat "[measure] ${JOB_SECTION[$i]}: scanning file tree"
        started=$SECONDS probe_rc=0
        probe_out="$(rsync "${MIRROR_ARGS[@]}" --dry-run --stats \
            "${JOB_SRC[$i]}/" "$probe_dst/" 2>/dev/null)" || probe_rc=$?
        stop_heartbeat
        if (( MIRROR_RERUN )); then
            bytes="$(awk '/^Total file size:/ {gsub(/,/, "", $4); print $4; exit}' <<<"$probe_out")"
            files="$(awk '/^Number of files:/ {gsub(/,/, "", $4); print $4; exit}' <<<"$probe_out")"
        else
            bytes="$(awk '/^Total transferred file size:/ {gsub(/,/, "", $5); print $5; exit}' <<<"$probe_out")"
            files="$(awk '/^Number of created files:/ {gsub(/,/, "", $5); print $5; exit}' <<<"$probe_out")"
            [[ "$files" =~ ^[0-9]+$ ]] || files="$(awk '/^Number of files:/ {gsub(/,/, "", $4); print $4; exit}' <<<"$probe_out")"
        fi
        if ! [[ "$bytes" =~ ^[0-9]+$ && "$files" =~ ^[0-9]+$ ]]; then
            log_warn "[measure] ${JOB_SRC[$i]}: could not read rsync stats (rc=$probe_rc)"
            WORKLOAD_INCOMPLETE=1
            continue
        fi
        if (( MIRROR_RERUN )); then
            log_info "[measure] ${JOB_SECTION[$i]} ${JOB_SRC[$i]}: $(human_bytes "$bytes") / $files files in the source ($((SECONDS - started))s)"
        else
            log_info "[measure] ${JOB_SECTION[$i]} ${JOB_SRC[$i]}: $(human_bytes "$bytes") / $files new files to copy ($((SECONDS - started))s)"
        fi
        WORKLOAD_BYTES=$((WORKLOAD_BYTES + bytes))
        WORKLOAD_FILES=$((WORKLOAD_FILES + files))
        (( bytes > WORKLOAD_MAX_SECTION )) && WORKLOAD_MAX_SECTION=$bytes
    done
    SOURCE_BYTES=$WORKLOAD_BYTES SOURCE_FILES=$WORKLOAD_FILES
    if (( MIRROR_RERUN )); then
        # Growth since the last run is what this run can add at most.
        WORKLOAD_BYTES=$(( SOURCE_BYTES > MIRROR_PREV_BYTES ? SOURCE_BYTES - MIRROR_PREV_BYTES : 0 ))
        WORKLOAD_FILES=$(( SOURCE_FILES > MIRROR_PREV_FILES ? SOURCE_FILES - MIRROR_PREV_FILES : 0 ))
        log_info "[measure] sources now $(human_bytes "$SOURCE_BYTES"); the mirror held $(human_bytes "$MIRROR_PREV_BYTES") after the last run (from $MIRROR_PREV_SRC); growth $(human_bytes "$WORKLOAD_BYTES")"
    fi
    WORKLOAD_MEASURED=1
}

mirror_lock() {
    # One run per destination: two rsyncs into the same tree with
    # --delete-after would undo each other.
    dry && return 0
    exec {MIRROR_LOCK_FD}>"$HOST_DIR/.lock"
    flock -n "$MIRROR_LOCK_FD" \
        || die "another backup is already writing to $HOST_DIR (lock: $HOST_DIR/.lock)"
}

mirror_run_job() {
    local i="$1" section="${JOB_SECTION[$1]}" src="${JOB_SRC[$1]}" dst="${JOB_DST[$1]}"
    mirror_rsync_args "$section"
    local -a run_args=("${MIRROR_ARGS[@]}" --log-file="$RSYNC_LOG" --log-file-format=)
    # Live progress only on a terminal; in a log it's carriage-return noise.
    [[ -t 1 ]] && run_args+=(--info=progress2)
    (( VERBOSE )) && run_args+=(--verbose)

    if dry; then
        log_dry "rsync ${MIRROR_ARGS[*]} $src/ $dst/"
        return 0
    fi
    mkdir -p "$dst"
    log_info "[$section] rsync $src/ -> $dst/"
    start_heartbeat "[$section] rsync $src"
    local rc=0
    rsync "${run_args[@]}" "$src/" "$dst/" || rc=$?
    stop_heartbeat
    JOB_RC[$i]=$rc
    local summary
    summary="$(grep -E 'sent [0-9,]+ bytes|total size' "$RSYNC_LOG" | tail -n 2 | sed 's/^[^]]*] //' | tr '\n' ' ')"
    # rsync's log-file says "total size N", its stdout "total size is N".
    local tsize
    tsize="$(grep -Eo 'total size (is )?[0-9,]+' "$RSYNC_LOG" | tail -n1 | grep -Eo '[0-9,]+$' | tr -d ,)"
    [[ "$tsize" =~ ^[0-9]+$ ]] && JOB_BYTES[$i]=$tsize
    [[ -n "$summary" ]] && log_info "[$section] rsync: $summary"
    case "$rc" in
        0)  log_ok "[$section] $src copied" ;;
        23) log_warn "[$section] rsync rc=23: some files could not be read/copied; listed in failed-paths.txt" ;;
        24) log_warn "[$section] rsync rc=24: some files vanished while copying (normal on a live system)" ;;
        *)  die "[$section] rsync failed with exit code $rc on $src: no COMPLETE marker written. Rerun to resume." ;;
    esac
}

mirror_verify_job() {
    # Same rsync as a dry-run itemize pass: anything it lists differs
    # between source and mirror right now. On a static tree this must be
    # empty. On a live home, files that changed during the copy show up
    # here too; a rerun picks them up.
    local i="$1" section="${JOB_SECTION[$1]}" src="${JOB_SRC[$1]}" dst="${JOB_DST[$1]}"
    [[ "$EFFECTIVE_VERIFY" == quick || "$EFFECTIVE_VERIFY" == checksum ]] || return 0
    dry && return 0
    mirror_rsync_args "$section"
    local -a vargs=("${MIRROR_ARGS[@]}" --dry-run --itemize-changes)
    [[ "$EFFECTIVE_VERIFY" == checksum ]] && vargs+=(--checksum)
    local out="$RUN_LOG_DIR/verify-$i-$section.txt" rc=0 n
    log_info "[$section] verifying $dst ($EFFECTIVE_VERIFY)"
    start_heartbeat "[$section] verify pass"
    # LC_ALL=C: rsync then escapes newlines and non-ASCII bytes in names
    # as \#ooo, so every entry is exactly one line of the list.
    LC_ALL=C rsync "${vargs[@]}" "$src/" "$dst/" >"$out" 2>>"$RSYNC_LOG" || rc=$?
    stop_heartbeat
    if (( rc != 0 && rc != 23 && rc != 24 )); then
        die "[$section] verify pass failed with exit code $rc: no COMPLETE marker written"
    fi
    # Itemize codes are YXcstpoguax. Split the differences by what they
    # mean: new/changed/deleted is activity during the run (a rerun picks
    # it up); metadata-only (perms, owner, group, ACL, xattr with the
    # content and time unchanged) is not explained by activity.
    local nn nc nd nm
    read -r nn nc nd nm < <(awk '
        / \.rsync-partial\// { next }
        /^\*deleting /        { d++; next }
        # No {9} interval: mawk (Debian/Ubuntu default awk) lacks it.
        /^[<>ch.][fdLDS][^ ][^ ][^ ][^ ][^ ][^ ][^ ][^ ][^ ] / {
            c = substr($0, 3, 9)
            if (c ~ /^\++$/)                 n++
            else if (substr(c, 1, 3) ~ /[cst]/) ch++
            else if (c ~ /[pogaux]/)         m++
            else                             ch++
        }
        END { printf "%d %d %d %d\n", n, ch, d, m }' "$out")
    n=$((nn + nc + nd + nm))
    JOB_VERIFY[$i]=$n JOB_V_NEW[$i]=$nn JOB_V_CHANGED[$i]=$nc JOB_V_DELETED[$i]=$nd JOB_V_META[$i]=$nm
    if (( n == 0 )); then
        log_ok "[$section] verify: mirror matches $src"
    else
        log_warn "[$section] verify: $n difference(s) from $src: $nn new, $nc changed, $nd deleted since copied (activity during the run; the next run picks them up); list: $out"
    fi
    if (( nm > 0 )); then
        log_warn "[$section] verify: $nm path(s) differ ONLY in permissions/owner/ACL/xattrs. Not explained by activity: check '$out' for lines whose code has p/o/g/a/x but no c/s/t."
    fi
}

write_failed_paths() {
    dry && return 0
    local out="$HOST_DIR/failed-paths.txt"
    # rsync's own error lines: unreadable files, vanished files, I/O errors.
    grep -E 'rsync: |file has vanished|rsync error:' "$RSYNC_LOG" 2>/dev/null \
        | sed 's/^[^]]*] //' >"$out" || true
    local n
    n="$(wc -l <"$out")"
    if (( n > 0 )); then
        log_warn "failed-paths.txt: $n rsync error line(s) for this run"
    fi
}

write_mirror_manifest() {
    dry && { log_dry "write $HOST_DIR/manifest.json"; return 0; }
    local file="$HOST_DIR/manifest.json" tmp i os_id="" os_ver=""
    if [[ -r /etc/os-release ]]; then
        os_id="$(. /etc/os-release && printf '%s' "${ID:-}")"
        os_ver="$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")"
    fi
    tmp="$file.tmp"
    {
        printf '{\n'
        printf '  "format": "scrolls-mirror-1",\n'
        printf '  "tool": %s,\n'          "$(json_str "$SCRIPT $VERSION")"
        printf '  "hostname": %s,\n'      "$(json_str "${HOST_DIR##*/}")"
        printf '  "os_id": %s,\n'         "$(json_str "$os_id")"
        printf '  "os_version_id": %s,\n' "$(json_str "$os_ver")"
        printf '  "kernel": %s,\n'        "$(json_str "$(uname -r)")"
        printf '  "user": %s,\n'          "$(json_str "$TARGET_USER")"
        printf '  "user_uid": %s,\n'      "$TARGET_UID"
        printf '  "user_gid": %s,\n'      "$TARGET_GID"
        printf '  "user_home": %s,\n'     "$(json_str "$TARGET_HOME")"
        printf '  "started_at": %s,\n'    "$(json_str "$SESSION_STARTED_AT")"
        printf '  "completed_at": %s,\n'  "$(json_str "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
        printf '  "run_logs": %s,\n'      "$(json_str "logs/$RUN_TS")"
        printf '  "one_file_system": %s,\n' "$( (( CROSS_FS )) && echo false || echo true)"
        printf '  "verify": %s,\n'        "$(json_str "$EFFECTIVE_VERIFY")"
        local mb=0 j
        for j in "${!JOB_SRC[@]}"; do mb=$(( mb + ${JOB_BYTES[$j]:-0} )); done
        printf '  "mirror_bytes": %s,\n'  "$mb"
        printf '  "mirror_files": %s,\n'  "$(( MIRROR_RERUN ? SOURCE_FILES : WORKLOAD_FILES ))"
        printf '  "sections": ['
        local first=1 s
        for s in "${SECTIONS[@]}"; do
            (( first )) || printf ', '; first=0
            json_str "$s"
        done
        printf '],\n  "jobs": [\n'
        for i in "${!JOB_SRC[@]}"; do
            (( i == 0 )) || printf ',\n'
            printf '    {"section": %s, "source": %s, "mirror": %s, "rsync_rc": %s, "verify_diffs": %s, "verify": {"new": %s, "changed": %s, "deleted": %s, "metadata_only": %s}}' \
                "$(json_str "${JOB_SECTION[$i]}")" "$(json_str "${JOB_SRC[$i]}")" \
                "$(json_str "${JOB_DST[$i]#"$HOST_DIR"/}")" "${JOB_RC[$i]:-null}" "${JOB_VERIFY[$i]:-null}" \
                "${JOB_V_NEW[$i]:-null}" "${JOB_V_CHANGED[$i]:-null}" "${JOB_V_DELETED[$i]:-null}" "${JOB_V_META[$i]:-null}"
        done
        printf '\n  ],\n  "exclude_files": {'
        local f first=1
        for f in "$SCRIPT_DIR"/excludes-*.txt "${USER_EXCLUDES[@]}"; do
            [[ -f "$f" ]] || continue
            (( first )) || printf ', '; first=0
            printf '%s: %s' "$(json_str "$f")" "$(json_str "sha256:$(sha256sum <"$f" | cut -d' ' -f1)")"
        done
        printf '}\n}\n'
    } >"$tmp"
    if have_cmd jq && jq . "$tmp" >"$tmp.pretty" 2>/dev/null; then mv -f "$tmp.pretty" "$tmp"; fi
    rm -f "$tmp.pretty"
    mv -f "$tmp" "$file"
    chmod 0444 "$file"
}

write_complete() {
    dry && { log_dry "write $HOST_DIR/COMPLETE"; return 0; }
    # Flush everything to the disk first: a COMPLETE marker must never
    # survive a power cut or unplug that the data did not.
    log_info "flushing to disk before writing COMPLETE"
    sync -f "$HOST_DIR" 2>/dev/null || sync
    local tmp="$HOST_DIR/COMPLETE.tmp" i diffs=0 vn=0 vc=0 vd=0 vm=0
    for i in "${!JOB_SRC[@]}"; do
        diffs=$((diffs + ${JOB_VERIFY[$i]:-0}))
        vn=$((vn + ${JOB_V_NEW[$i]:-0})) vc=$((vc + ${JOB_V_CHANGED[$i]:-0}))
        vd=$((vd + ${JOB_V_DELETED[$i]:-0})) vm=$((vm + ${JOB_V_META[$i]:-0}))
    done
    {
        printf 'completed_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'started_at=%s\n' "$SESSION_STARTED_AT"
        printf 'user=%s\n' "$TARGET_USER"
        printf 'sections=%s\n' "${SECTIONS[*]}"
        if [[ "$EFFECTIVE_VERIFY" == skipped ]]; then
            printf 'verify=skipped\n'
            printf 'verify_note=later run with --verify auto: rsync checksums every file it transfers; run --verify quick for a full comparison\n'
        else
            printf 'verify=%s\n' "$EFFECTIVE_VERIFY"
            printf 'verify_diffs=%s\n' "$diffs"
            printf 'verify_new=%s\n' "$vn"
            printf 'verify_changed=%s\n' "$vc"
            printf 'verify_deleted=%s\n' "$vd"
            printf 'verify_metadata_only=%s\n' "$vm"
        fi
        printf 'failed_path_lines=%s\n' "$(wc -l <"$HOST_DIR/failed-paths.txt" 2>/dev/null || echo 0)"
        printf 'run_logs=logs/%s\n' "$RUN_TS"
    } >"$tmp"
    mv -f "$tmp" "$HOST_DIR/COMPLETE"
    chmod 0444 "$HOST_DIR/COMPLETE"
    sync -f "$HOST_DIR" 2>/dev/null || sync
}

print_mirror_summary() {
    local i
    printf '\n%s═══ mirror summary ═══%s\n' "$C_BLU" "$C_RST"
    printf '  mode         : %s (mirror)\n' "$(dry_label)"
    printf '  destination  : %s\n' "$HOST_DIR"
    printf '  user         : %s (%s)\n' "$TARGET_USER" "$TARGET_HOME"
    printf '  sections     : %s\n' "${SECTIONS[*]}"
    for i in "${!JOB_SRC[@]}"; do
        printf '  %-12s : %s  rc=%s  verify_diffs=%s\n' "${JOB_SECTION[$i]}" "${JOB_SRC[$i]}" \
            "${JOB_RC[$i]:--}" "${JOB_VERIFY[$i]:--}"
    done
    if dry; then
        printf '  %sno files were written. Re-run with --execute to perform the backup.%s\n' "$C_YEL" "$C_RST"
    else
        printf '  marker       : %s\n' "$HOST_DIR/COMPLETE"
        printf '\nRerun the same command any time: it copies only what changed and\n'
        printf 'refreshes COMPLETE. Check from anywhere with:\n'
        printf "  cat '%s/COMPLETE'\n" "$HOST_DIR"
    fi
    printf '\n'
}

run_mirror() {
    SESSION_STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    case "$VERIFY_MODE" in
        auto) if (( MIRROR_RERUN )); then EFFECTIVE_VERIFY=skipped; else EFFECTIVE_VERIFY=quick; fi ;;
        none) EFFECTIVE_VERIFY=skipped ;;
        *)    EFFECTIVE_VERIFY="$VERIFY_MODE" ;;
    esac
    log_info "verify: $EFFECTIVE_VERIFY$( [[ "$VERIFY_MODE" == auto ]] && echo " (auto: $( (( MIRROR_RERUN )) && echo "later run" || echo "first run"))")"
    if ! dry; then
        mkdir -p "$HOST_DIR" "$MIRROR_DIR" "$RUN_LOG_DIR"
        # The mirror holds /etc/shadow, ssh keys and other users' files.
        chown root:root "$HOST_DIR"
        chmod 0700 "$HOST_DIR"
        # ...but let the user being backed up pass through (--x, no
        # listing), so they can read their own copy without sudo. Below
        # this every file keeps its original owner and mode, so this
        # grants nothing they don't have on the live system. Re-applied
        # every run because the chmod above resets the ACL mask.
        if [[ "$TARGET_UID" != 0 ]]; then
            if have_cmd setfacl && setfacl -m "u:$TARGET_UID:--x" "$HOST_DIR" 2>/dev/null; then
                log_info "$TARGET_USER can reach their own copy without sudo: $MIRROR_DIR/home/$TARGET_USER"
            else
                log_warn "could not set an ACL on $HOST_DIR (setfacl missing or ACLs off): browse the mirror with sudo"
            fi
        fi
        mirror_lock
        # From here until the very end the mirror is "in progress".
        rm -f "$HOST_DIR/COMPLETE"
        log_attach_session "$RUN_LOG_DIR"
        RSYNC_LOG="${LOG_FILE:-$RUN_LOG_DIR/run.log}"
        RSYNC_LOG="${RSYNC_LOG%.log}.rsync.log"
        : >"$RSYNC_LOG"
        log_grant_target_read "$RSYNC_LOG"
        LOG_EXTRA_FILES+=("$RSYNC_LOG")
    fi
    log_info "mirror: $HOST_DIR"
    log_info "mode:   $(dry_label)"
    dry && log_warn "DRY RUN — no files will be written. Pass --execute to commit."
    print_eta

    # Inventories first: cheap, and useful even if the big copy fails.
    local inv="$HOST_DIR/inventories" s
    dry || { rm -rf "$inv"; mkdir -p "$inv"; }
    for s in "${SECTIONS[@]}"; do
        case "$s" in
            packages) section_packages "$inv" ;;
            desktop)  section_desktop  "$inv" ;;
            system)   section_system   "$inv" ;;
        esac
    done

    local i
    for i in "${!JOB_SRC[@]}"; do mirror_run_job "$i"; done
    for i in "${!JOB_SRC[@]}"; do mirror_verify_job "$i"; done

    write_failed_paths
    write_mirror_manifest
    write_complete
    print_mirror_summary
    if dry; then log_ok "dry run complete (nothing written)"; else log_ok "mirror complete"; fi
}

# ---------------------------------------------------------------
# Preflight: everything that can be known to fail is checked before
# hours of work start. Runs in dry-run too, so a preview shows the
# refusal instead of hiding it.
# ---------------------------------------------------------------
preflight_dest_not_in_sources() {
    # A destination inside a source makes the backup copy itself (and the
    # staging tree, recursively) until the disk is full.
    local d s src
    d="$(realpath -m -- "$DEST")"
    for s in "${SECTIONS[@]}"; do
        local -a srcs=()
        case "$s" in
            etc)    srcs=(/etc) ;;
            home)   srcs=("$TARGET_HOME") ;;
            custom) srcs=("${CUSTOM_PATHS[@]}") ;;
            *)      continue ;;
        esac
        for src in "${srcs[@]}"; do
            [[ -e "$src" ]] || continue
            if path_is_within "$d" "$(realpath -e -- "$src")"; then
                die "destination $DEST is inside the '$s' source $src: the backup would copy itself. Use a destination outside $src (e.g. the external disk's mount point)."
            fi
        done
    done
}

preflight_dest_fs() {
    if (( DEST_IS_REMOTE )) && dry; then
        log_dry "remote share is not mounted in dry-run: filesystem, encryption and free-space checks run with --execute"
        return 0
    fi
    if ! dest_mount_info "$DEST"; then
        log_warn "findmnt unavailable: skipping destination filesystem and encryption checks"
        return 0
    fi
    log_info "destination filesystem: $DEST_FSTYPE on $DEST_SOURCE (mounted at $DEST_TARGET)"

    case "$DEST_FSTYPE" in
        vfat|msdos|fat|exfat|ntfs|ntfs3|fuseblk|fuse.*)
            die "destination filesystem is $DEST_FSTYPE. The staging copy needs Unix owners, permissions, symlinks, hardlinks and xattrs, and vfat caps files at 4 GiB, so the backup would be silently incomplete. Use ext4 (inside LUKS), xfs or btrfs." ;;
        tmpfs|ramfs)
            log_warn "destination is $DEST_FSTYPE: it is held in RAM and gone at reboot" ;;
    esac

    if [[ "$MODE" == mirror ]]; then
        case "$DEST_FSTYPE" in
            cifs|smb3|nfs|nfs4|9p|virtiofs)
                die "mirror mode needs a local disk; $DEST is on $DEST_FSTYPE" ;;
        esac
    fi

    (( NO_ENCRYPT )) || [[ "$MODE" == mirror ]] || return 0
    if block_chain_has_crypt "$DEST_SOURCE"; then
        log_ok "destination is on dm-crypt/LUKS: the backup is encrypted at rest"
    elif (( ALLOW_UNENCRYPTED_DEST )); then
        log_warn "destination $DEST_SOURCE is NOT encrypted and nothing is gpg-encrypted: the backup is readable by anyone holding the disk (--allow-unencrypted-dest)"
    else
        die "$DEST_SOURCE ($DEST_FSTYPE) is not on a LUKS/dm-crypt device and $( [[ "$MODE" == mirror ]] && echo "mirror mode stores plain files" || echo "--no-encrypt is set"): anyone holding the disk could read the backup. Use an encrypted destination$( [[ "$MODE" == mirror ]] || echo ", drop --no-encrypt"), or pass --allow-unencrypted-dest."
    fi
}

preflight_space() {
    if (( ! SPACE_CHECK )); then
        log_warn "free-space check disabled (--no-space-check)"
        return 0
    fi
    if (( DEST_IS_REMOTE )) && dry; then return 0; fi
    (( WORKLOAD_MEASURED )) || return 0
    (( WORKLOAD_INCOMPLETE )) && log_warn "free-space check covers only the sections that could be measured (see above)"

    # Archive mode peak: earlier archives + this section's uncompressed
    # staging copy + its archive (never larger than the staging copy, give
    # or take a few bytes). So total + largest section bounds it; with
    # --keep-staging every staging tree stays, so 2 x total. Plus 5%
    # and 64 MiB for metadata, logs and manifests.
    local need
    if [[ "$MODE" == mirror ]] && (( MIRROR_RERUN )); then
        # Later run: growth since last time, plus 5% of the sources for
        # files rewritten via temporary copies and for deletions that only
        # happen at the end (--delete-after). Margin already included.
        need=$(( WORKLOAD_BYTES + SOURCE_BYTES / 20 + 67108864 ))
    elif [[ "$MODE" == mirror ]]; then
        # Mirror: only what is still missing. Deletions happen after the
        # copy (--delete-after), so nothing is freed early.
        need=$WORKLOAD_BYTES
    elif (( KEEP_STAGING )); then
        need=$(( 2 * WORKLOAD_BYTES ))
    else
        need=$(( WORKLOAD_BYTES + WORKLOAD_MAX_SECTION ))
    fi
    # 5% + 64 MiB for metadata, logs and manifests (later mirror runs
    # already carry their own margin, sized on the sources).
    if ! { [[ "$MODE" == mirror ]] && (( MIRROR_RERUN )); }; then
        need=$(( need + need / 20 + 67108864 ))
    fi

    local p avail itotal ifree need_inodes
    p="$(_existing_parent "$DEST")"
    avail="$(df -P -B1 -- "$p" 2>/dev/null | awk 'NR==2 {print $4}')"
    if ! [[ "$avail" =~ ^[0-9]+$ ]]; then
        log_warn "could not read free space for $p: skipping free-space check"
        return 0
    fi
    if (( avail < need )); then
        die "not enough space on the destination: $(human_bytes "$avail") free at $p, this run needs about $(human_bytes "$need") ($(human_bytes "$WORKLOAD_BYTES") to copy$( [[ "$MODE" == mirror ]] || echo "; archive mode stages an uncompressed copy next to each archive")). Free space, use a bigger disk, exclude more, or --no-space-check if you know better."
    fi
    log_ok "free space: $(human_bytes "$avail") available, about $(human_bytes "$need") needed"

    # Staging needs one inode per file. btrfs and some network
    # filesystems report 0 total inodes (dynamic); skip those.
    read -r itotal ifree < <(df -P -i -- "$p" 2>/dev/null | awk 'NR==2 {print $2, $4}')
    if [[ "${itotal:-0}" =~ ^[0-9]+$ && "${ifree:-}" =~ ^[0-9]+$ ]] && (( itotal > 0 )); then
        need_inodes=$(( WORKLOAD_FILES + WORKLOAD_FILES / 20 + 1000 ))
        if (( ifree < need_inodes )); then
            die "not enough inodes on the destination: $ifree free, about $need_inodes needed for $WORKLOAD_FILES files"
        fi
    fi
}

preflight_power() {
    read_power_state
    case "$POWER_STATE" in
        ac)      log_info "power: on AC" ;;
        battery) log_warn "power: ON BATTERY (${BATTERY_PERCENT:-?}%). A multi-hour backup should run plugged in; a dying battery ends the run regardless of inhibitors." ;;
        *)       log_info "power: no battery found" ;;
    esac

    dry && return 0
    if take_sleep_inhibitor "backup to $DEST in progress"; then
        log_ok "suspend, idle actions and lid-close are inhibited until this run ends (check: systemd-inhibit --list)"
    else
        log_warn "could not take a systemd sleep inhibitor: the machine may suspend mid-run. Disable automatic suspend and keep the lid open until this finishes."
    fi
}

preflight() {
    if [[ "$MODE" == mirror ]]; then
        mirror_layout
        mirror_jobs
        mirror_load_previous
    fi
    preflight_dest_not_in_sources
    preflight_dest_fs
    preflight_power
    measure_workload
    preflight_space
}

# Non-root advisory — when /etc or /root paths are in the section list and
# the user isn't root, rsync will spam "permission denied". Warn once at
# the start so the user knows it's expected (and how to get a complete
# capture).
preflight_root_advisory() {
    [[ $EUID -eq 0 ]] && return 0
    local s want_sudo=0
    for s in "${SECTIONS[@]}"; do
        case "$s" in etc|custom) want_sudo=1 ;; esac
    done
    (( want_sudo )) || return 0

    log_warn "running as non-root: secrets in /etc (shadow, sudoers, NetworkManager system-connections, etc.) are unreadable and will be skipped"
    log_warn "for a complete capture, rerun with sudo:"
    log_warn "  sudo --preserve-env=GNUPGHOME,GPG_TTY $0 $*"
}

# ---------------------------------------------------------------
# Settings file: ~/.config/scrolls/backup.conf (of the target user)
#
# Plain key=value lines, parsed here with a fixed set of keys. The file is
# never sourced or eval'd: it is read by root, but written by the user.
# Command-line flags override it. --execute is deliberately not a key, so
# a bare run is always a dry run.
# ---------------------------------------------------------------
CONFIG_FILE=""          # --config FILE
NO_CONFIG=0             # --no-config
SAVE_CONFIG=0           # --save-config
CONFIG_LOADED=""
WIZARD_RAN=0
declare -a STATE_ARGV=()

shell_join() {
    # Print args as a copy-pasteable command line; quote only when needed.
    local a out=""
    for a in "$@"; do
        if [[ "$a" =~ ^[A-Za-z0-9_./,:=+@%^-]+$ ]]; then out+="$a "
        else out+="$(printf '%q' "$a") "
        fi
    done
    printf '%s' "${out% }"
}

default_config_path() { printf '%s/.config/scrolls/backup.conf' "$TARGET_HOME"; }

prescan_args() {
    # Options that must be known before the settings file is read.
    while (( $# )); do
        case "$1" in
            -h|--help)    usage; exit 0 ;;
            --version)    version; exit 0 ;;
            --config)     CONFIG_FILE="${2:-}"; shift ;;
            --config=*)   CONFIG_FILE="${1#*=}" ;;
            --no-config)  NO_CONFIG=1 ;;
            --user)       TARGET_USER_ARG="${2:-}"; shift ;;
            --user=*)     TARGET_USER_ARG="${1#*=}" ;;
        esac
        shift
    done
}

CFG_BOOL=0
_cfg_bool() {
    # Sets CFG_BOOL (not printed: a die inside $(...) would only end the subshell).
    case "${2,,}" in
        1|yes|true|on)  CFG_BOOL=1 ;;
        0|no|false|off) CFG_BOOL=0 ;;
        *) die "$1: expected yes/no, got '$2'" ;;
    esac
}

load_config() {
    local f="$1" explicit="$2"
    if [[ ! -e "$f" ]]; then
        (( explicit )) && die "--config file not found: $f"
        return 0
    fi
    [[ -f "$f" && -r "$f" ]] || die "cannot read settings file: $f"
    # Same rule ssh uses for its config: only the owner (you, or root) may
    # be able to change what root is about to act on.
    local owner mode
    read -r owner mode < <(stat -c '%u %a' -- "$f")
    if [[ "$owner" != 0 && "$owner" != "$TARGET_UID" ]]; then
        die "settings file $f is owned by uid $owner, not by $TARGET_USER or root: refusing to use it"
    fi
    if (( (8#$mode & 8#022) != 0 )); then
        die "settings file $f is writable by group/others (mode $mode): chmod go-w '$f'"
    fi

    local line key val n=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line#"${line%%[![:space:]]*}"}"          # trim left
        line="${line%"${line##*[![:space:]]}"}"          # trim right
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" == *=* ]] || die "$f:$n: expected key=value, got: $line"
        key="${line%%=*}"; key="${key%"${key##*[![:space:]]}"}"
        val="${line#*=}";  val="${val#"${val%%[![:space:]]*}"}"
        # Optional surrounding quotes.
        if [[ "$val" == \"*\" || "$val" == \'*\' ]]; then val="${val:1:${#val}-2}"; fi
        # ~/ means the target user's home (we may be running as root).
        [[ "$val" == "~/"* ]] && val="$TARGET_HOME/${val#\~/}"
        case "$key" in
            mode)                   MODE="$val" ;;
            dest)                   DEST="$val" ;;
            include)                IFS=',' read -ra SECTIONS <<<"$val" ;;
            skip)                   _apply_skip "$val" ;;
            exclude_from)           USER_EXCLUDES+=("$val") ;;
            custom_path)            CUSTOM_PATHS+=("$val") ;;
            verify)                 VERIFY_MODE="$val" ;;
            cross_fs)               _cfg_bool "$f:$n" "$val"; CROSS_FS=$CFG_BOOL ;;
            allow_unencrypted_dest) _cfg_bool "$f:$n" "$val"; ALLOW_UNENCRYPTED_DEST=$CFG_BOOL ;;
            no_encrypt)             _cfg_bool "$f:$n" "$val"; NO_ENCRYPT=$CFG_BOOL ;;
            gpg_recipient)          GPG_RECIPIENT="$val" ;;
            *) die "$f:$n: unknown setting '$key' (known: mode dest include skip exclude_from custom_path verify cross_fs allow_unencrypted_dest no_encrypt gpg_recipient)" ;;
        esac
    done <"$f"
    CONFIG_LOADED="$f"
}

write_config() {
    local f="${1:-$(default_config_path)}" dir tmp
    dir="${f%/*}"
    mkdir -p "$dir"
    tmp="$f.tmp.$$"
    {
        printf '# scrolls backup settings, written %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '# Used by: backup-system.sh            (dry run)\n'
        printf '#          backup-system.sh --execute  (real run)\n'
        printf '# Flags on the command line override these. See --help for keys.\n'
        printf 'mode=%s\n' "$MODE"
        printf 'dest=%s\n' "$DEST"
        printf 'include=%s\n' "$(IFS=,; printf '%s' "${SECTIONS[*]}")"
        local x
        for x in "${USER_EXCLUDES[@]}"; do printf 'exclude_from=%s\n' "$x"; done
        for x in "${CUSTOM_PATHS[@]}"; do
            [[ " ${DEFAULT_CUSTOM_PATHS[*]} " == *" $x "* ]] || printf 'custom_path=%s\n' "$x"
        done
        [[ "$VERIFY_MODE" == auto ]] || printf 'verify=%s\n' "$VERIFY_MODE"
        (( CROSS_FS ))               && printf 'cross_fs=yes\n'
        (( ALLOW_UNENCRYPTED_DEST )) && printf 'allow_unencrypted_dest=yes\n'
        if [[ "$MODE" == archive ]]; then
            (( NO_ENCRYPT )) && printf 'no_encrypt=yes\n'
            [[ -n "$GPG_RECIPIENT" ]] && printf 'gpg_recipient=%s\n' "$GPG_RECIPIENT"
        fi
        true
    } >"$tmp"
    chmod 0600 "$tmp"
    mv -f "$tmp" "$f"
    if (( EUID == 0 )) && ! target_is_self; then
        chown "$TARGET_UID:$TARGET_GID" "$dir" "$f"
    fi
    log_ok "settings saved to $f"
}

state_argv() {
    # The current settings as flags: printed after the wizard, and used to
    # re-run under sudo with exactly what was chosen.
    STATE_ARGV=(--mode "$MODE" --dest "$DEST" --include "$(IFS=,; printf '%s' "${SECTIONS[*]}")")
    local x
    for x in "${USER_EXCLUDES[@]}"; do STATE_ARGV+=(--exclude-from "$x"); done
    [[ "$VERIFY_MODE" == auto ]] || STATE_ARGV+=(--verify "$VERIFY_MODE")
    (( CROSS_FS ))               && STATE_ARGV+=(--cross-fs)
    (( ALLOW_UNENCRYPTED_DEST )) && STATE_ARGV+=(--allow-unencrypted-dest)
    if [[ "$MODE" == archive ]]; then
        (( NO_ENCRYPT ))    && STATE_ARGV+=(--no-encrypt)
        (( GPG_SYMMETRIC )) && STATE_ARGV+=(--gpg-symmetric)
        [[ -n "$GPG_RECIPIENT" ]] && STATE_ARGV+=(--gpg-recipient "$GPG_RECIPIENT")
    fi
    (( DRY_RUN )) || STATE_ARGV+=(--execute)
    true
}

maybe_reexec_sudo() {
    # Mirror mode needs root. Rather than making you retype the command,
    # re-run it through sudo; SUDO_USER then tells it whose home this is.
    [[ "$MODE" == mirror ]] && (( EUID != 0 )) || return 0
    have_cmd sudo || die "mirror mode must run as root and sudo is not available: run this as root with --user $TARGET_USER"
    local -a argv=("${ORIGINAL_ARGV[@]}")
    if (( WIZARD_RAN )); then
        state_argv
        argv+=("${STATE_ARGV[@]}" --no-tui --no-config)
    fi
    log_info "mirror mode needs root: re-running with sudo"
    exec sudo -- "$SCRIPT_DIR/$SCRIPT" "${argv[@]}"
}

# ---------------------------------------------------------------
# TUI walkthrough: runs with --tui, or when no destination is known (no
# --dest and nothing in the settings file) and there is a terminal.
# ---------------------------------------------------------------
needs_walkthrough() {
    [[ "$USE_TUI" == "yes" ]] && return 0
    [[ "$USE_TUI" == "no"  ]] && return 1
    [[ -z "$DEST" ]] && have_tui
}

_wiz_fail() { tui_explain_rc "$1"; exit 1; }

run_walkthrough() {
    have_tui || die "no whiptail available; supply --dest and other flags directly (see --help)"
    tui_check_term_size || die "TUI cannot start — see message above (or use --no-tui)"
    local rc out

    # ---- 1. mode ----------------------------------------------------------
    local -a modes=(
        mirror  "Plain, resumable copy to an ENCRYPTED local disk (recommended)"
        archive "Compressed .tar.zst archives, optional gpg (NAS, plain disks)"
    )
    [[ "$MODE" == archive ]] && modes=("${modes[@]:2:2}" "${modes[@]:0:2}")
    rc=0; out="$(tui_menu "Backup mode (1/5)" "How should the backup be stored?" "${modes[@]}")" || rc=$?
    (( rc == 0 )) || _wiz_fail "$rc"
    MODE="$out"

    # ---- 2. destination ---------------------------------------------------
    if [[ "$MODE" == mirror ]]; then
        local -a items=() t src fs avail
        while IFS=$'\t' read -r t src fs avail; do
            [[ -n "$t" ]] || continue
            items+=("$t" "$fs on ${src##*/}, $(human_bytes "$avail") free")
        done < <(list_encrypted_mounts)
        items+=("other" "Type a path")
        rc=0; out="$(tui_menu "Destination (2/5)" \
"Mounted disks that are on LUKS/dm-crypt (the internal system disk is not listed).
Plug in and unlock the backup disk first if it is missing." "${items[@]}")" || rc=$?
        (( rc == 0 )) || _wiz_fail "$rc"
        if [[ "$out" == other ]]; then
            rc=0; out="$(tui_input "Destination (2/5)" "Mount point of the encrypted backup disk:" "${DEST:-}")" || rc=$?
            (( rc == 0 )) || _wiz_fail "$rc"
        fi
    else
        rc=0; out="$(tui_input "Destination (2/5)" \
"Where should the archives go?

  /mnt/backup
  smb://user@nas.local/backups/host
  nfs://10.0.0.5/volume1/backups" "${DEST:-}")" || rc=$?
        (( rc == 0 )) || _wiz_fail "$rc"
    fi
    DEST="$out"
    [[ -n "$DEST" ]] || die "no destination provided"

    # ---- 3. sections ------------------------------------------------------
    local -a opts=() s
    local -A on=()
    for s in "${SECTIONS[@]}"; do on[$s]=1; done
    for s in "${ALL_SECTIONS[@]}"; do
        opts+=("$s" "" "$([[ -n "${on[$s]:-}" ]] && echo on || echo off)")
    done
    rc=0; out="$(tui_checklist "Sections (3/5)" \
        "Space toggles, Enter confirms. home = $TARGET_HOME" "${opts[@]}")" || rc=$?
    (( rc == 0 )) || _wiz_fail "$rc"
    [[ -n "$out" ]] || die "no sections selected — pick at least one"
    mapfile -t SECTIONS <<<"$out"

    # ---- 4. excludes (mirror) / encryption (archive) ----------------------
    if [[ "$MODE" == mirror ]]; then
        local cur="${USER_EXCLUDES[0]:-}"
        [[ -z "$cur" && -f "$TARGET_HOME/.config/scrolls/excludes-home.local" ]] \
            && cur="$TARGET_HOME/.config/scrolls/excludes-home.local"
        rc=0; out="$(tui_input "Personal excludes (4/5)" \
"Optional file with extra rsync exclude patterns for your home,
one per line (e.g. /ISO/ = $TARGET_HOME/ISO). Leave empty for none." "$cur")" || rc=$?
        (( rc == 0 )) || _wiz_fail "$rc"
        if [[ -n "$out" ]]; then
            [[ -r "$out" ]] || die "cannot read exclude file: $out"
            USER_EXCLUDES=("$out")
        else
            USER_EXCLUDES=()
        fi
    else
        rc=0; out="$(tui_menu "Encryption (4/5)" "How should archives be protected?" \
            "asymmetric" "GPG public key (recipient) — recommended" \
            "symmetric"  "Passphrase / AES256" \
            "none"       "NO ENCRYPTION — only on an encrypted disk")" || rc=$?
        (( rc == 0 )) || _wiz_fail "$rc"
        case "$out" in
            asymmetric)
                rc=0; out="$(tui_input "GPG recipient" "Key ID, fingerprint, or email:" "${GPG_RECIPIENT:-}")" || rc=$?
                (( rc == 0 )) || _wiz_fail "$rc"
                [[ -n "$out" ]] || die "no GPG recipient provided"
                GPG_RECIPIENT="$out" GPG_SYMMETRIC=0 NO_ENCRYPT=0 ;;
            symmetric) GPG_SYMMETRIC=1 GPG_RECIPIENT="" NO_ENCRYPT=0 ;;
            none)      NO_ENCRYPT=1 GPG_SYMMETRIC=0 GPG_RECIPIENT="" ;;
        esac
    fi

    # ---- 5. run mode ------------------------------------------------------
    rc=0; out="$(tui_menu "Run (5/5)" \
        "Dry run measures everything and checks the destination, but writes nothing." \
        "dry-run"  "Preview only [default]" \
        "execute"  "Write the backup")" || rc=$?
    (( rc == 0 )) || _wiz_fail "$rc"
    DRY_RUN=1; [[ "$out" == execute ]] && DRY_RUN=0

    local cfg
    cfg="$(default_config_path)"
    if tui_yesno "Save settings?" \
"Save these choices to
  $cfg
so next time you only need:
  ./$SCRIPT              (dry run)
  ./$SCRIPT --execute    (real run)"; then
        write_config "$cfg"
    fi

    WIZARD_RAN=1
    state_argv
    log_info "TUI walkthrough complete. Same run without the wizard:"
    log_info "  ./$SCRIPT $(shell_join "${STATE_ARGV[@]}")"
}

# ---------------------------------------------------------------
# validation
# ---------------------------------------------------------------
validate_args() {
    [[ -n "$DEST" ]]     || die "missing required --dest  (try --help)"

    case "$MODE" in archive|mirror) ;; *) die "--mode must be archive or mirror (got: $MODE)" ;; esac
    case "$VERIFY_MODE" in auto|none|quick|checksum) ;; *) die "--verify must be auto, quick, checksum or none (got: $VERIFY_MODE)" ;; esac
    local f
    for f in "${USER_EXCLUDES[@]}"; do
        [[ -f "$f" && -r "$f" ]] || die "cannot read --exclude-from file: $f"
    done

    if [[ "$MODE" == mirror ]]; then
        [[ -z "$GPG_RECIPIENT" ]] && (( ! GPG_SYMMETRIC && ! ENCRYPT_ALL )) \
            || die "mirror mode has no gpg layer: drop --gpg-recipient/--gpg-symmetric/--encrypt-all (the destination must be on LUKS instead)"
        [[ -z "$LINK_DEST" ]] && (( ! IMMUTABLE && ! KEEP_STAGING )) \
            || die "--link-dest, --immutable and --keep-staging are archive-mode options"
        [[ "$DEST" =~ ^(smb|cifs|nfs|file):// ]] \
            && die "mirror mode needs a local disk path, not a URL (owners, ACLs and xattrs don't survive SMB/NFS)"
        (( EUID == 0 )) || die "mirror mode must run as root (sudo): it preserves owners, ACLs and xattrs, and reads /etc"
    elif (( NO_ENCRYPT )); then
        if [[ -n "$GPG_RECIPIENT" ]] || (( GPG_SYMMETRIC )); then
            die "--no-encrypt is mutually exclusive with --gpg-recipient and --gpg-symmetric"
        fi
    else
        if (( ! GPG_SYMMETRIC )) && [[ -z "$GPG_RECIPIENT" ]]; then
            die "encryption not configured: pass --gpg-recipient ID, --gpg-symmetric, or --no-encrypt"
        fi
        if [[ -n "$GPG_RECIPIENT" ]] && (( GPG_SYMMETRIC )); then
            die "--gpg-recipient and --gpg-symmetric are mutually exclusive"
        fi
    fi

    if ! [[ "$ZSTD_LEVEL" =~ ^[0-9]+$ ]] || (( ZSTD_LEVEL < 1 || ZSTD_LEVEL > 22 )); then
        die "--zstd-level must be 1..22 (got: $ZSTD_LEVEL)"
    fi
    if ! [[ "$ETA_BUDGET" =~ ^[0-9]+$ ]]; then
        die "--eta-budget must be a non-negative integer (got: $ETA_BUDGET)"
    fi
    if ! [[ "$HEARTBEAT_INTERVAL" =~ ^[0-9]+$ ]]; then
        die "--heartbeat must be a non-negative integer (got: $HEARTBEAT_INTERVAL)"
    fi
    local s
    for s in "${SECTIONS[@]}"; do
        [[ "$s" == home ]] || continue
        # Root with no sudo/doas/pkexec caller (su -, root login) resolves
        # to root itself. Backing up /root as "home" is almost never what
        # a migration wants, so it has to be asked for.
        if [[ "$TARGET_UID" == 0 ]] && (( ! TARGET_USER_EXPLICIT )); then
            die "running as root with no sudo caller: 'home' would back up /root. Pass --user NAME (or --user root if /root really is what you want)."
        fi
        [[ -d "$TARGET_HOME" ]] || die "home directory of $TARGET_USER does not exist: $TARGET_HOME"
    done
    if [[ -n "$LINK_DEST" && ! -d "$LINK_DEST" ]]; then
        die "--link-dest does not exist or is not a directory: $LINK_DEST"
    fi
    if [[ -n "$SMB_CREDENTIALS" && ! -r "$SMB_CREDENTIALS" ]]; then
        die "cannot read --smb-credentials file: $SMB_CREDENTIALS"
    fi
    # Verify GPG recipient resolves to a usable public key (only when we're
    # actually going to encrypt and this is a real run).
    if [[ -n "$GPG_RECIPIENT" ]] && ! dry; then
        gpg --list-keys --with-colons "$GPG_RECIPIENT" &>/dev/null \
            || die "gpg cannot find a public key for: $GPG_RECIPIENT"
    fi
}

# Loud, repeated warning when encryption is off so it can never be silent.
warn_if_unencrypted() {
    [[ "$MODE" == mirror ]] && return 0      # preflight requires dm-crypt instead
    (( NO_ENCRYPT )) || return 0
    log_warn "============================================================"
    log_warn "  ENCRYPTION DISABLED — archives will be plain .tar.zst"
    log_warn "  Anyone with read access to the backup can read everything."
    log_warn "  Use only when the destination is already encrypted"
    log_warn "  (LUKS, encrypted NAS, BitLocker, etc.) or the source is"
    log_warn "  low-sensitivity (router configs, etc.)."
    log_warn "============================================================"
}

# ---------------------------------------------------------------
# section: package inventories
# ---------------------------------------------------------------
section_packages() {
    local out="$1/packages"
    mkdir_p "$out"
    log_info "[packages] taking inventories"

    # APT (Debian/Ubuntu/Pop)
    if have_cmd apt-mark; then
        run_capture "$out/apt-manual.txt"     apt-mark showmanual
        run_capture "$out/apt-selections.txt" dpkg --get-selections
    fi
    if have_cmd add-apt-repository && [[ -d /etc/apt/sources.list.d ]]; then
        # A copy of sources is captured by /etc, but stash a small text dump
        # here too for quick grep without decrypting.
        if dry; then
            log_dry "tar -C / -cf $out/apt-sources.tar etc/apt/sources.list etc/apt/sources.list.d etc/apt/keyrings etc/apt/trusted.gpg.d"
        else
            tar --ignore-failed-read -C / -cf "$out/apt-sources.tar" \
                etc/apt/sources.list \
                etc/apt/sources.list.d \
                etc/apt/keyrings \
                etc/apt/trusted.gpg.d 2>/dev/null || true
        fi
    fi

    # DNF / YUM
    if have_cmd dnf; then
        run_capture "$out/dnf-userinstalled.txt" dnf repoquery --userinstalled --qf '%{name}'
        run_capture "$out/dnf-history.txt"       dnf history list
    elif have_cmd yum; then
        run_capture "$out/yum-installed.txt" yum list installed
    fi

    # Pacman (Arch / Manjaro)
    if have_cmd pacman; then
        run_capture "$out/pacman-explicit.txt" pacman -Qqe
        run_capture "$out/pacman-foreign.txt"  pacman -Qqm
    fi

    # Zypper (openSUSE)
    if have_cmd zypper; then
        run_capture "$out/zypper-installed.txt" zypper search --installed-only --type package
    fi

    # Apk (Alpine)
    if have_cmd apk; then
        run_capture "$out/apk-world.txt" apk info -e
    fi

    # Flatpak: as the target user, so their --user installation is listed
    # next to the system one (as root it would list root's instead).
    if have_cmd flatpak; then
        run_capture "$out/flatpak.txt" \
            as_target flatpak list --columns=application,origin,branch,arch --app
        run_capture "$out/flatpak-runtimes.txt" \
            as_target flatpak list --columns=application,origin,branch,arch --runtime
        run_capture "$out/flatpak-remotes.txt" \
            as_target flatpak remotes --columns=name,url
    fi

    # Snap
    if have_cmd snap; then
        run_capture "$out/snap.txt" snap list
    fi

    # Per-user toolchains from here on: looked up on the target's PATH
    # (~/.local/bin, ~/.cargo/bin, ...) and run as the target user.

    # pipx
    if target_have_cmd pipx; then
        run_capture "$out/pipx.txt" as_target pipx list --short
    fi

    # cargo
    if target_have_cmd cargo; then
        run_capture "$out/cargo.txt" as_target cargo install --list
    fi

    # rustup
    if target_have_cmd rustup; then
        run_capture "$out/rustup-toolchains.txt" as_target rustup toolchain list
    fi

    # go (read modules baked into binaries under $GOPATH/bin)
    if target_have_cmd go; then
        local gopath
        gopath="$(as_target go env GOPATH 2>/dev/null || true)"
        : "${gopath:=$TARGET_HOME/go}"
        if [[ -d "$gopath/bin" ]]; then
            local -a bins=()
            mapfile -t bins < <(find "$gopath/bin" -maxdepth 1 -type f -executable 2>/dev/null)
            if (( ${#bins[@]} )); then
                if dry; then
                    log_dry "go version -m ${bins[*]} > $out/go.txt"
                else
                    as_target go version -m "${bins[@]}" 2>/dev/null \
                        | awk '/^\tpath\t/ {print $2}' \
                        | sort -u >"$out/go.txt" || true
                fi
            fi
        fi
    fi

    # npm globals (best-effort; npm prints to stderr without --silent).
    # The global prefix is often per-user (~/.npm-global, nvm).
    if target_have_cmd npm; then
        run_capture "$out/npm-global.txt" as_target npm ls -g --depth=0 --silent
    fi

    # gem (system gems plus the target's --user-install gems)
    if target_have_cmd gem; then
        run_capture "$out/gem-user.txt" as_target gem list --no-versions
    fi

    # asdf
    if target_have_cmd asdf; then
        run_capture "$out/asdf-current.txt" as_target asdf current
        run_capture "$out/asdf-plugins.txt" as_target asdf plugin list --urls
    fi

    log_ok "[packages] done"
}

# ---------------------------------------------------------------
# section: desktop / session
# ---------------------------------------------------------------
section_desktop() {
    local out="$1/desktop"
    mkdir_p "$out"
    log_info "[desktop] capturing session metadata"

    # sudo strips the XDG_* session variables, so fall back to what logind
    # knows about the target user's graphical session.
    local sid="" s_type="" s_desktop=""
    if have_cmd loginctl; then
        sid="$(loginctl show-user "$TARGET_UID" -p Display --value 2>/dev/null || true)"
        if [[ -n "$sid" ]]; then
            s_type="$(loginctl show-session "$sid" -p Type --value 2>/dev/null || true)"
            s_desktop="$(loginctl show-session "$sid" -p Desktop --value 2>/dev/null || true)"
        fi
    fi
    if dry; then
        log_dry "write $out/session.env"
    else
        cat >"$out/session.env" <<EOF
TARGET_USER=$TARGET_USER
XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-}
XDG_SESSION_DESKTOP=${XDG_SESSION_DESKTOP:-$s_desktop}
XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-$s_type}
DESKTOP_SESSION=${DESKTOP_SESSION:-}
GDMSESSION=${GDMSESSION:-}
WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-}
DISPLAY=${DISPLAY:-}
LOGIND_DISPLAY_SESSION=$sid
EOF
    fi
    if [[ -n "$sid" ]]; then
        run_capture "$out/loginctl-display-session.txt" loginctl show-session "$sid"
    fi

    # All as the target user. dconf reads ~/.config/dconf/user directly;
    # gnome-extensions needs their session bus, which as_target passes
    # through when they are logged in.
    have_cmd dconf            && run_capture "$out/dconf-dump.ini"        as_target dconf dump /
    have_cmd gnome-extensions && run_capture "$out/gnome-extensions.txt"  as_target gnome-extensions list --enabled
    have_cmd gsettings        && run_capture "$out/gsettings-schemas.txt" as_target gsettings list-schemas
    have_cmd kwriteconfig5    && run_capture "$out/kde-version.txt"     kwriteconfig5 --help

    # Common WM/DE detect (non-fatal probes)
    if have_cmd loginctl; then
        run_capture "$out/loginctl-sessions.txt" loginctl list-sessions --no-legend
    fi
    if have_cmd xrdb && [[ -n "${DISPLAY:-}" ]]; then
        run_capture "$out/xrdb-query.txt" as_target xrdb -query
    fi

    log_ok "[desktop] done"
}

# ---------------------------------------------------------------
# section: system snapshot
# ---------------------------------------------------------------
section_system() {
    local out="$1/system"
    mkdir_p "$out"
    log_info "[system] capturing hardware/OS state"

    run_capture "$out/uname.txt"          uname -a
    [[ -r /etc/os-release  ]] && run cp /etc/os-release  "$out/os-release"
    [[ -r /etc/lsb-release ]] && run cp /etc/lsb-release "$out/lsb-release"
    [[ -r /etc/fstab       ]] && run cp /etc/fstab       "$out/fstab"
    [[ -r /etc/hosts       ]] && run cp /etc/hosts       "$out/hosts"
    [[ -r /etc/resolv.conf ]] && run cp /etc/resolv.conf "$out/resolv.conf"
    [[ -r /proc/cmdline    ]] && run_capture "$out/cmdline.txt"   cat /proc/cmdline

    have_cmd lsblk        && run_capture "$out/lsblk.txt"           lsblk -f
    have_cmd lspci        && run_capture "$out/lspci.txt"           lspci -nnv
    have_cmd lsusb        && run_capture "$out/lsusb.txt"           lsusb
    have_cmd lsmod        && run_capture "$out/lsmod.txt"           lsmod
    have_cmd ip           && run_capture "$out/ip-addr.txt"         ip -o addr
    have_cmd ip           && run_capture "$out/ip-route.txt"        ip -o route
    have_cmd efibootmgr   && run_capture "$out/efibootmgr.txt"      efibootmgr -v
    have_cmd timedatectl  && run_capture "$out/timedatectl.txt"     timedatectl show
    have_cmd hostnamectl  && run_capture "$out/hostnamectl.txt"     hostnamectl
    have_cmd systemctl    && run_capture "$out/systemd-units.txt"   systemctl list-unit-files --no-pager
    have_cmd systemctl    && run_capture "$out/systemd-enabled.txt" systemctl list-unit-files --state=enabled --no-pager
    have_cmd systemctl    && run_capture "$out/systemd-user.txt"    as_target systemctl --user list-unit-files --no-pager

    log_ok "[system] done"
}

# ---------------------------------------------------------------
# section: archive — common path used by etc/home/custom
# ---------------------------------------------------------------
archive_section() {
    # archive_section <name> <session_dir> <src_paths...>
    # 1. rsync sources into <session>/staging/<name>/<original-path>
    # 2. tar that staging tree, pipe through zstd + gpg, write archive
    # 3. (unless --keep-staging) remove staging
    local name="$1"; shift
    local session_dir="$1"; shift
    local -a srcs=("$@")
    local staging="$session_dir/staging/$name"
    local archive
    archive="$session_dir/configs/${name}.$(archive_extension)"

    # Filter to existing source paths so missing /opt etc. don't abort
    local -a present=()
    local s
    for s in "${srcs[@]}"; do
        if [[ -e "$s" ]]; then
            present+=("$s")
        else
            log_warn "[$name] skipping non-existent source: $s"
        fi
    done
    if (( ${#present[@]} == 0 )); then
        log_warn "[$name] no sources to archive — skipping section"
        return 0
    fi

    mkdir_p "$staging" "$session_dir/configs"

    log_info "[$name] rsync staging → $staging"

    local -a rsync_args=(
        --archive
        --acls
        --xattrs
        --hard-links
        --sparse
        --numeric-ids
        --relative
    )
    # Live progress in execute mode; just stats in dry-run.
    # The comma in --info=progress2,stats1 is rsync's flag-list separator,
    # not a bash array delimiter — shellcheck SC2054 doesn't know that.
    if dry; then
        rsync_args+=(--info=stats1)
    else
        # shellcheck disable=SC2054
        rsync_args+=(--info=progress2,stats1)
    fi
    [[ "$VERBOSE" == 1 ]] && rsync_args+=(--verbose)
    [[ -f "$SCRIPT_DIR/excludes-common.txt" ]] \
        && rsync_args+=(--exclude-from="$SCRIPT_DIR/excludes-common.txt")
    case "$name" in
        home)
            [[ -f "$SCRIPT_DIR/excludes-home.txt" ]] \
                && rsync_args+=(--exclude-from="$SCRIPT_DIR/excludes-home.txt")
            local xf
            for xf in "${USER_EXCLUDES[@]}"; do rsync_args+=(--exclude-from="$xf"); done
            ;;
        etc)
            [[ -f "$SCRIPT_DIR/excludes-system.txt" ]] \
                && rsync_args+=(--exclude-from="$SCRIPT_DIR/excludes-system.txt")
            ;;
        custom)
            [[ -f "$SCRIPT_DIR/excludes-system.txt" ]] \
                && rsync_args+=(--exclude-from="$SCRIPT_DIR/excludes-system.txt")
            ;;
    esac
    if [[ -n "$LINK_DEST" && -d "$LINK_DEST/staging/$name" ]]; then
        rsync_args+=(--link-dest="$LINK_DEST/staging/$name")
    fi

    if dry; then
        log_dry "rsync ${rsync_args[*]} ${present[*]} $staging/"
    else
        local rsync_rc=0
        rsync "${rsync_args[@]}" "${present[@]}" "$staging/" || rsync_rc=$?
        case "$rsync_rc" in
            0)  ;;
            23) log_warn "[$name] rsync: some files unreadable (permission denied) or vanished — they were skipped. Continuing with what did transfer." ;;
            24) log_warn "[$name] rsync: some source files vanished during transfer — they were skipped. Continuing." ;;
            *)  die "[$name] rsync failed with exit code $rsync_rc" ;;
        esac
    fi

    if (( NO_ENCRYPT )); then
        log_info "[$name] tar | zstd -$ZSTD_LEVEL → $archive  (UNENCRYPTED)"
    else
        log_info "[$name] tar | zstd -$ZSTD_LEVEL | gpg → $archive"
    fi

    if dry; then
        if (( NO_ENCRYPT )); then
            log_dry "tar -C $staging -cf - . | zstd -$ZSTD_LEVEL -T0 > $archive"
        else
            log_dry "tar -C $staging -cf - . | zstd -$ZSTD_LEVEL -T0 | gpg ... > $archive"
        fi
    else
        start_heartbeat "[$name] compress+encrypt"
        if (( NO_ENCRYPT )); then
            tar --xattrs --acls --numeric-owner -C "$staging" -cf - . \
                | zstd "-$ZSTD_LEVEL" -T0 -q \
                > "$archive"
        else
            local -a gpg_args
            build_gpg_args gpg_args
            # pipefail is on at script level; no subshell needed (it just causes
            # the ERR trap to fire twice on failure).
            tar --xattrs --acls --numeric-owner -C "$staging" -cf - . \
                | zstd "-$ZSTD_LEVEL" -T0 -q \
                | gpg "${gpg_args[@]}" --output "$archive"
        fi
        stop_heartbeat
        chmod 0400 "$archive"
    fi

    if (( ! KEEP_STAGING )); then
        log_info "[$name] removing staging"
        run rm -rf "$staging"
    fi

    log_ok "[$name] done"
}

# ---------------------------------------------------------------
# encrypt-all: wrap inventories into a single encrypted archive
# ---------------------------------------------------------------
encrypt_inventories() {
    local session_dir="$1"
    local archive
    archive="$session_dir/configs/inventories.$(archive_extension)"
    mkdir_p "$session_dir/configs"

    local -a present=()
    local d
    for d in packages desktop system; do
        [[ -d "$session_dir/$d" ]] && present+=("$d")
    done
    if (( ${#present[@]} == 0 )); then
        log_info "[encrypt-all] no inventory dirs present — skipping"
        return 0
    fi

    if (( NO_ENCRYPT )); then
        log_info "[encrypt-all] tar | zstd → $archive (UNENCRYPTED; sources: ${present[*]})"
    else
        log_info "[encrypt-all] tar | zstd | gpg → $archive  (sources: ${present[*]})"
    fi

    if dry; then
        if (( NO_ENCRYPT )); then
            log_dry "tar -C $session_dir -cf - ${present[*]} | zstd -$ZSTD_LEVEL -T0 > $archive"
        else
            log_dry "tar -C $session_dir -cf - ${present[*]} | zstd -$ZSTD_LEVEL -T0 | gpg ... > $archive"
        fi
        return 0
    fi

    start_heartbeat "[encrypt-all] compress+encrypt"
    if (( NO_ENCRYPT )); then
        tar -C "$session_dir" -cf - "${present[@]}" \
            | zstd "-$ZSTD_LEVEL" -T0 -q \
            > "$archive"
    else
        local -a gpg_args
        build_gpg_args gpg_args
        tar -C "$session_dir" -cf - "${present[@]}" \
            | zstd "-$ZSTD_LEVEL" -T0 -q \
            | gpg "${gpg_args[@]}" --output "$archive"
    fi
    stop_heartbeat
    chmod 0400 "$archive"

    log_info "[encrypt-all] removing plain-text inventories"
    local p
    for p in "${present[@]}"; do
        run rm -rf "$session_dir/$p"
    done
}

# ---------------------------------------------------------------
# manifest, checksums, signature, immutability
# ---------------------------------------------------------------
write_manifest() {
    local session_dir="$1"
    local file="$session_dir/manifest.json"
    log_info "writing manifest"

    if dry; then
        log_dry "write $file"
        return 0
    fi

    local hostname kernel total_bytes
    hostname="$(hostname 2>/dev/null || echo unknown)"
    kernel="$(uname -r)"
    total_bytes="$(du -sb "$session_dir" 2>/dev/null | awk '{print $1}')"

    {
        printf '{\n'
        printf '  "version": "%s",\n'      "$VERSION"
        printf '  "tool": "%s",\n'         "$SCRIPT"
        printf '  "hostname": "%s",\n'     "$hostname"
        printf '  "kernel": "%s",\n'       "$kernel"
        printf '  "user": "%s",\n'         "$TARGET_USER"
        printf '  "user_uid": %s,\n'       "$TARGET_UID"
        printf '  "user_gid": %s,\n'       "$TARGET_GID"
        printf '  "user_home": "%s",\n'    "$TARGET_HOME"
        printf '  "run_as": "%s",\n'       "$(id -un)"
        printf '  "started_at": "%s",\n'   "${SESSION_STARTED_AT:-}"
        printf '  "completed_at": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  "destination": "%s",\n'  "$session_dir"
        printf '  "sections": ['
        local first=1 s
        for s in "${SECTIONS[@]}"; do
            (( first )) || printf ', '
            printf '"%s"' "$s"
            first=0
        done
        printf '],\n'
        local _enc
        if (( NO_ENCRYPT )); then    _enc="none"
        elif (( GPG_SYMMETRIC )); then _enc="gpg-symmetric"
        else                          _enc="gpg-asymmetric"
        fi
        printf '  "encryption": "%s",\n'   "$_enc"
        printf '  "gpg_recipient": "%s",\n' "${GPG_RECIPIENT}"
        printf '  "zstd_level": %s,\n'     "$ZSTD_LEVEL"
        printf '  "link_dest": "%s",\n'    "${LINK_DEST}"
        printf '  "total_bytes": %s\n'    "${total_bytes:-0}"
        printf '}\n'
    } >"$file"

    if have_cmd jq; then
        local tmp; tmp="$(mktemp)"
        jq . "$file" >"$tmp" && mv "$tmp" "$file"
    fi
    chmod 0444 "$file"
}

write_checksums() {
    local session_dir="$1"
    local file="$session_dir/SHA256SUMS"
    log_info "computing SHA256SUMS"
    if dry; then
        log_dry "sha256sum (recursive) > $file"
        return 0
    fi
    sha256_dir "$session_dir" >"$file"
    chmod 0444 "$file"
}

sign_checksums() {
    local session_dir="$1"
    local file="$session_dir/SHA256SUMS"
    local sig="$session_dir/SHA256SUMS.sig"

    if (( NO_ENCRYPT )); then
        log_info "skipping signature (--no-encrypt mode)"
        return 0
    fi
    if (( GPG_SYMMETRIC )); then
        log_info "skipping signature (symmetric mode has no signing key context)"
        return 0
    fi
    log_info "signing SHA256SUMS with gpg detached signature"
    if dry; then
        log_dry "gpg --detach-sign --armor --local-user $GPG_RECIPIENT $file"
        return 0
    fi
    gpg --batch --yes --armor --detach-sign \
        --local-user "$GPG_RECIPIENT" \
        --output "$sig" \
        "$file" \
        || log_warn "could not sign SHA256SUMS (no secret key for $GPG_RECIPIENT?)"
    [[ -f "$sig" ]] && chmod 0444 "$sig"
}

apply_immutable() {
    local session_dir="$1"
    log_info "setting chattr +i on archives (requires root, ext*/xfs/btrfs only)"
    if dry; then
        log_dry "sudo chattr +i $session_dir/configs/* $session_dir/SHA256SUMS*"
        return 0
    fi
    # Glob both .gpg and plain .zst; sig may or may not exist.
    local -a targets=("$session_dir"/SHA256SUMS)
    [[ -f "$session_dir/SHA256SUMS.sig" ]] && targets+=("$session_dir/SHA256SUMS.sig")
    local f
    for f in "$session_dir"/configs/*; do
        [[ -f "$f" ]] && targets+=("$f")
    done
    sudo chattr +i "${targets[@]}" 2>/dev/null \
        || log_warn "chattr +i failed (filesystem may not support it; not fatal)"
}

# ---------------------------------------------------------------
# summary printer
# ---------------------------------------------------------------
print_summary() {
    local session_dir="$1"
    local size_text="?"
    if [[ -d "$session_dir" ]]; then
        local b
        b="$(du -sb "$session_dir" 2>/dev/null | awk '{print $1}')"
        [[ -n "$b" ]] && size_text="$(human_bytes "$b")"
    fi

    printf '\n'
    local enc_label
    if (( NO_ENCRYPT )); then
        enc_label="${C_YEL}NONE — plain .tar.zst (no GPG layer)${C_RST}"
    elif (( GPG_SYMMETRIC )); then
        enc_label="gpg symmetric (AES256)"
    else
        enc_label="gpg recipient $GPG_RECIPIENT"
    fi

    printf '%s═══ backup summary ═══%s\n' "$C_BLU" "$C_RST"
    printf '  mode         : %s\n' "$(dry_label)"
    printf '  hostname     : %s\n' "$(hostname 2>/dev/null || echo unknown)"
    printf '  destination  : %s\n' "$session_dir"
    printf '  sections     : %s\n' "${SECTIONS[*]}"
    printf '  encryption   : %s\n' "$enc_label"
    printf '  zstd level   : %s\n' "$ZSTD_LEVEL"
    printf '  total size   : %s\n' "$size_text"
    if dry; then
        printf '  %sno files were written. Re-run with --execute to perform the backup.%s\n' "$C_YEL" "$C_RST"
    fi
    printf '\n'
    printf 'Verification commands (raw CLI, copy/paste-able):\n'
    printf "  cd '%s' && sha256sum --check SHA256SUMS\n" "$session_dir"
    if (( ! GPG_SYMMETRIC && ! NO_ENCRYPT )); then
        printf "  gpg --verify '%s/SHA256SUMS.sig' '%s/SHA256SUMS'\n" "$session_dir" "$session_dir"
    fi
    if (( NO_ENCRYPT )); then
        printf "  zstd -d < '%s/configs/home.tar.zst' | tar -tvf - | head\n" "$session_dir"
    else
        printf "  gpg --decrypt '%s/configs/home.tar.zst.gpg' | zstd -d | tar -tvf - | head\n" "$session_dir"
    fi
    printf '\n'
}

# ---------------------------------------------------------------
# main
# ---------------------------------------------------------------
main() {
    local -a original_argv=("$@")
    ORIGINAL_ARGV=("$@")

    prescan_args "$@"
    resolve_target_user "$TARGET_USER_ARG"
    if (( ! NO_CONFIG )); then
        if [[ -n "$CONFIG_FILE" ]]; then load_config "$CONFIG_FILE" 1
        else load_config "$(default_config_path)" 0
        fi
    fi
    parse_args "$@"
    if (( SAVE_CONFIG )); then
        [[ -n "$DEST" ]] || die "--save-config: no destination set (pass --dest)"
        write_config "${CONFIG_FILE:-$(default_config_path)}"
        exit 0
    fi

    if (( DEBUG )); then
        log_info "debug mode: enabling shell trace"
        export PS4='+ ${BASH_SOURCE##*/}:${LINENO}: '
        set -x
    fi

    if needs_walkthrough; then
        run_walkthrough
    fi
    maybe_reexec_sudo            # mirror needs root; nothing has been logged yet
    configure_gpg_env            # after the walkthrough: it may set the encryption mode

    # Start the run log after the walkthrough (whiptail owns the terminal
    # until then) and before anything that can fail.
    log_start backup "${original_argv[@]}"

    validate_args
    log_target_user
    [[ -n "$CONFIG_LOADED" ]] && log_info "settings: $CONFIG_LOADED (flags override)"
    warn_if_unencrypted          # before any heavy work, so the user sees it
    detect_tools
    preflight_root_advisory "${original_argv[@]}"
    setup_passphrase

    [[ "$DEST" =~ ^(smb|cifs|nfs):// ]] && DEST_IS_REMOTE=1
    resolve_dest "$DEST"
    DEST="${DEST%/}"                       # strip trailing slash so paths don't end up like /path//session
    log_context_snapshot "$DEST" /etc "$TARGET_HOME" "${CUSTOM_PATHS[@]}"
    preflight                              # before anything is created on the destination
    [[ -d "$DEST" ]] || mkdir_p "$DEST"

    if [[ "$MODE" == mirror ]]; then
        run_mirror
        return 0
    fi

    SESSION_STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    local session_name session_dir
    session_name="$(hostname 2>/dev/null || echo host)-$(date -u +%Y-%m-%dT%H%M%SZ)"
    session_dir="$DEST/$session_name"
    mkdir_p "$session_dir"
    dry || log_attach_session "$session_dir"

    log_info "session: $session_dir"
    log_info "mode:    $(dry_label)"
    if dry; then
        log_warn "DRY RUN — no files will be written. Pass --execute to commit."
    fi

    print_eta

    # Run requested sections
    local s
    for s in "${SECTIONS[@]}"; do
        case "$s" in
            packages) section_packages "$session_dir" ;;
            desktop)  section_desktop  "$session_dir" ;;
            system)   section_system   "$session_dir" ;;
            etc)      archive_section  etc    "$session_dir" /etc ;;
            home)     archive_section  home   "$session_dir" "$TARGET_HOME" ;;
            custom)   archive_section  custom "$session_dir" "${CUSTOM_PATHS[@]}" ;;
            *)        log_warn "unknown section: $s (ignored)" ;;
        esac
    done

    # Optional: encrypt the plain-text inventories too
    if (( ENCRYPT_ALL )); then
        encrypt_inventories "$session_dir"
    fi

    write_manifest   "$session_dir"
    write_checksums  "$session_dir"
    sign_checksums   "$session_dir"
    if (( IMMUTABLE )); then
        apply_immutable "$session_dir"
    fi

    if ! dry; then
        chmod 0500 "$session_dir" 2>/dev/null || true
    fi

    print_summary "$session_dir"
    warn_if_unencrypted           # repeat right before exit so it's the last thing the user sees
    log_ok "backup complete"
}

main "$@"
