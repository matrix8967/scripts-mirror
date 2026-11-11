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

# Sections in default order. Each one may be skipped via --skip.
declare -a ALL_SECTIONS=(packages desktop system etc home custom)
declare -a SECTIONS=("${ALL_SECTIONS[@]}")
declare -a CUSTOM_PATHS=(/usr/local/etc /opt /var/spool/cron /root)

usage() {
    cat <<EOF
$SCRIPT v$VERSION — encrypted, compressed system backup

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
    require_cmd tar   tar
    require_cmd zstd  zstd
    require_cmd gpg   "gnupg or gnupg2"
    require_cmd sha256sum coreutils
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
        # Subshell — capture relative start time
        local start_ts=$EPOCHSECONDS elapsed h m s
        # Bash 5+: EPOCHSECONDS. Fall back to $(date +%s) on older shells.
        [[ -n "${start_ts:-}" ]] || start_ts="$(date +%s)"
        while sleep "$HEARTBEAT_INTERVAL"; do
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
    local deadline=0
    if (( SPACE_CHECK )); then
        log_info "measuring what will be copied (rsync dry-run over the sources; no time limit while the space check is on)"
    else
        deadline=$(( $(date +%s) + ETA_BUDGET ))
        log_info "estimating workload (cap: ${ETA_BUDGET}s; pass --no-eta to skip)"
    fi

    local s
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
            home)        probe_args+=(--exclude-from="$SCRIPT_DIR/excludes-home.txt") ;;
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
    if (( NO_ENCRYPT )); then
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
        log_info "[eta] estimated time: $label  (assumes ~${throughput_mb} MB/s; coarse estimate)"
    fi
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

    (( NO_ENCRYPT )) || return 0
    if block_chain_has_crypt "$DEST_SOURCE"; then
        log_ok "destination is on dm-crypt/LUKS: plain archives are encrypted at rest"
    elif (( ALLOW_UNENCRYPTED_DEST )); then
        log_warn "destination $DEST_SOURCE is NOT encrypted and --no-encrypt is set: archives are readable by anyone holding the disk (--allow-unencrypted-dest)"
    else
        die "--no-encrypt, but $DEST_SOURCE ($DEST_FSTYPE) is not on a LUKS/dm-crypt device: anyone holding the disk could read the backup. Use an encrypted destination, drop --no-encrypt, or pass --allow-unencrypted-dest."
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
    if (( KEEP_STAGING )); then
        need=$(( 2 * WORKLOAD_BYTES ))
    else
        need=$(( WORKLOAD_BYTES + WORKLOAD_MAX_SECTION ))
    fi
    need=$(( need + need / 20 + 67108864 ))

    local p avail itotal ifree need_inodes
    p="$(_existing_parent "$DEST")"
    avail="$(df -P -B1 -- "$p" 2>/dev/null | awk 'NR==2 {print $4}')"
    if ! [[ "$avail" =~ ^[0-9]+$ ]]; then
        log_warn "could not read free space for $p: skipping free-space check"
        return 0
    fi
    if (( avail < need )); then
        die "not enough space on the destination: $(human_bytes "$avail") free at $p, this run needs about $(human_bytes "$need") ($(human_bytes "$WORKLOAD_BYTES") of data; archive mode stages an uncompressed copy next to each archive). Free space, use a bigger disk, back up fewer sections, or --no-space-check if you know better."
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
# TUI walkthrough — only runs when explicitly requested or when
# the user invoked the script with no flags at all
# ---------------------------------------------------------------
needs_walkthrough() {
    [[ "$USE_TUI" == "yes" ]] && return 0
    [[ "$USE_TUI" == "no"  ]] && return 1
    # auto: walk through if no DEST and we have a TTY
    [[ -z "$DEST" ]] && have_tui
}

run_walkthrough() {
    have_tui || die "no whiptail available; supply --dest and other flags directly (see --help)"
    tui_check_term_size || die "TUI cannot start — see message above (or use --no-tui)"

    log_info "launching TUI walkthrough (Ctrl-C or Esc to abort)"

    local rc out

    # ---- destination ----------------------------------------------------
    out="$(tui_input "Backup destination (1/4)" \
        "Where should the backup go?

Examples:
  /mnt/backup
  file:///mnt/backup
  smb://user@nas.local/backups/witchhammer
  nfs://10.0.0.5/volume1/backups" \
        "${DEST:-}")" || rc=$?
    rc=${rc:-0}
    if (( rc != 0 )); then tui_explain_rc "$rc"; exit 1; fi
    DEST="$out"
    [[ -n "$DEST" ]] || die "no destination provided"

    # ---- sections -------------------------------------------------------
    local -a opts=()
    local s
    for s in "${ALL_SECTIONS[@]}"; do
        opts+=("$s" "" "on")    # whiptail expects lowercase on/off
    done
    rc=0
    out="$(tui_checklist "Sections (2/4)" \
        "Choose what to back up (space toggles, enter confirms):" \
        "${opts[@]}")" || rc=$?
    if (( rc != 0 )); then tui_explain_rc "$rc"; exit 1; fi
    if [[ -z "$out" ]]; then
        die "no sections selected — pick at least one"
    fi
    mapfile -t SECTIONS <<<"$out"

    # ---- encryption mode ------------------------------------------------
    rc=0
    out="$(tui_menu "Encryption (3/4)" \
        "How would you like archives protected?" \
        "asymmetric" "GPG public key (recipient) — recommended" \
        "symmetric"  "Passphrase / AES256" \
        "none"       "NO ENCRYPTION — plain .tar.zst (caution)")" || rc=$?
    if (( rc != 0 )); then tui_explain_rc "$rc"; exit 1; fi
    case "$out" in
        asymmetric)
            rc=0
            out="$(tui_input "GPG recipient" \
                "Enter the recipient (key ID, fingerprint, or email):" \
                "${GPG_RECIPIENT:-}")" || rc=$?
            if (( rc != 0 )); then tui_explain_rc "$rc"; exit 1; fi
            [[ -n "$out" ]] || die "no GPG recipient provided"
            GPG_RECIPIENT="$out"
            ;;
        symmetric)
            GPG_SYMMETRIC=1
            ;;
        none)
            if ! tui_yesno "Disable encryption?" \
"Archives will be written as PLAIN compressed .tar.zst files. Anyone with read access to the backup will be able to read everything.

This is only appropriate when:

  • the destination is already encrypted (LUKS, encrypted NAS, BitLocker)
  • or the source data is low-sensitivity (router configs, etc.)

Proceed without encryption?"; then
                die "encryption disabled but not confirmed — aborting"
            fi
            NO_ENCRYPT=1
            ;;
        *)  die "unknown encryption mode: $out" ;;
    esac

    # ---- final go/no-go -------------------------------------------------
    rc=0
    out="$(tui_menu "Run mode (4/4)" \
        "Final step. Dry-run is the safe default — pick EXECUTE only when you've reviewed the plan." \
        "dry-run"  "Preview only (no files written) [default]" \
        "execute"  "Write the backup")" || rc=$?
    if (( rc != 0 )); then tui_explain_rc "$rc"; exit 1; fi
    [[ "$out" == "execute" ]] && DRY_RUN=0

    log_info "TUI walkthrough complete: dest=$DEST sections=(${SECTIONS[*]}) mode=$(dry_label)"
}

# ---------------------------------------------------------------
# validation
# ---------------------------------------------------------------
validate_args() {
    [[ -n "$DEST" ]]     || die "missing required --dest  (try --help)"

    if (( NO_ENCRYPT )); then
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

    parse_args "$@"
    resolve_target_user "$TARGET_USER_ARG"

    if (( DEBUG )); then
        log_info "debug mode: enabling shell trace"
        export PS4='+ ${BASH_SOURCE##*/}:${LINENO}: '
        set -x
    fi

    configure_gpg_env

    if needs_walkthrough; then
        run_walkthrough
    fi

    # Start the run log after the walkthrough (whiptail owns the terminal
    # until then) and before anything that can fail.
    log_start backup "${original_argv[@]}"

    validate_args
    log_target_user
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
