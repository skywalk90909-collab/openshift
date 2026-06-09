#!/bin/bash
###############################################################################
#
#   THIS FILE IS MANAGED BY PUPPET
#
###############################################################################
#
# make_linux_recovery
#
# Weekly ReaR recovery-image creation with INLINE auto-remediation.
#   - the backup runs exactly as before; its messages go to the existing
#     default log (stdout, captured by cron) unchanged
#   - if the backup fails, safe idempotent remediation runs, then the backup is
#     retried ONCE
#   - if it STILL fails, a ServiceNow incident is created (group WG1632)
#
# Existing paths/behaviour are unchanged. Only NEW artifacts are added:
#   - remediation detail log : /var/log/make_linux_recovery/remediation-<ts>.log
#   - run status (live)      : /var/lib/make_linux_recovery/run.status
#   - run state (breaker)    : /var/lib/make_linux_recovery/state
# Remediation logs are auto-pruned to the newest 2.
#
# Error model: the old exit-on-ERR trap is removed (it makes any failure exit
# immediately, which is incompatible with catch-and-remediate). Failures are
# checked explicitly; a quiet EXIT trap restores /dumps as a backstop. No
# mktemp+mv is used to publish files (that pattern caused the /etc/fstab tmp_t
# relabel incident); all new files are written in place.
###############################################################################

set -o pipefail

PATH=/bin:/usr/bin:/sbin:/usr/sbin:/usr/local/bin
export PATH

# DSM_CONFIG is set in the REAR local.conf file

# import RUN_BACKUP variable (existing path - unchanged)
[ -r /etc/sysconfig/make_linux_recovery ] && . /etc/sysconfig/make_linux_recovery
# optional overrides for the remediation tunables below (new, optional)
[ -r /etc/rear-autoremediate.conf ]       && . /etc/rear-autoremediate.conf
RUN_BACKUP="${RUN_BACKUP:-no}"

#==== Existing paths (DO NOT CHANGE) ==========================================
REAR_ISO_CONF="/etc/rear_iso"
DUMPS_DIR="/dumps"
DUMPS_DEV="/dev/mapper/vg00-lv_dumps"
TSM_REAR_DIR="/opt/tivoli/tsm/rear"
SNOW_BIN="/usr/local/bin/create_snow_ticket"
SNOW_GROUP="WG1632"

#==== New artifact locations (remediation only) ===============================
REM_DIR="/var/log/make_linux_recovery"     # remediation detail logs
STATE_DIR="/var/lib/make_linux_recovery"   # run status + breaker state + lock
KEEP_REM_LOGS=2                            # keep newest N remediation logs
KEEP_ISOS=2                                # keep newest N ISOs when reclaiming space
MAX_CONSECUTIVE_FAILURES=3                 # tag INC as recurring at/after this
STALE_RESET_SECONDS=$((10*24*3600))        # age-out the failure counter (~10d)
RAISE_INC_ON_RECOVERY="no"                 # "yes" => low-noise INC on auto-recovery

set -u   # after sourcing optional config; all variables below are defaulted

PROG="$(basename "$0")"
HOSTNAME_S="$(hostname -s 2>/dev/null || hostname)"
LOCK_FILE="$STATE_DIR/.lock"
STATE_FILE="$STATE_DIR/state"
STATUS_FILE="$STATE_DIR/run.status"
REM_LOG=""                                 # set when remediation starts

# Run-tracked globals
BACKUP_FAIL_REASON=""
NODEV_REMOVED=0
STARTED_BACKUP=0
consecutive_failures=0 ; last_result="none" ; last_run_epoch=0 ; last_success_epoch=0

#==== Helpers =================================================================
fts() { date '+%Y-%m-%d %H:%M:%S'; }
# stdout milestone (goes to the existing default log) - only used on the
# failure path so the normal/success log stays identical to today.
note() { echo "$(date +%H:%M:%S) ### $* ###"; }
# remediation detail file only
rdetail() { [ -n "${REM_LOG:-}" ] && printf '%s %s\n' "$(fts)" "$*" >> "$REM_LOG" 2>/dev/null; return 0; }
# remediation milestone -> default log AND remediation file
rnote() { note "$@"; rdetail "$*"; }

#==== State / status (single small files; never accumulate) ===================
load_state() {
  # shellcheck disable=SC1090
  [ -r "$STATE_FILE" ] && . "$STATE_FILE" 2>/dev/null
  case "$consecutive_failures" in (*[!0-9]*|"") consecutive_failures=0 ;; esac
  case "$last_run_epoch"       in (*[!0-9]*|"") last_run_epoch=0       ;; esac
  case "$last_success_epoch"   in (*[!0-9]*|"") last_success_epoch=0   ;; esac
  local now; now="$(date +%s)"
  if [ "$last_run_epoch" -gt 0 ] && [ $((now - last_run_epoch)) -gt "$STALE_RESET_SECONDS" ]; then
    consecutive_failures=0
  fi
}
write_state() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  { echo "consecutive_failures=$consecutive_failures"
    echo "last_result=$1"
    echo "last_run_epoch=$(date +%s)"
    echo "last_success_epoch=$last_success_epoch"
  } > "$STATE_FILE" 2>/dev/null || true
}
write_status() {   # result phase attempt
  mkdir -p "$STATE_DIR" 2>/dev/null
  { echo "pid=$$"
    echo "host=$HOSTNAME_S"
    echo "result=$1"
    echo "phase=$2"
    echo "attempt=$3"
    echo "reason=${BACKUP_FAIL_REASON:-}"
    echo "updated=$(fts)"
    echo "remediation_log=${REM_LOG:-none}"
  } > "$STATUS_FILE" 2>/dev/null || true
}

#==== Remediation log handling (auto-pruned to newest KEEP_REM_LOGS) ==========
start_remediation_log() {
  mkdir -p "$REM_DIR" 2>/dev/null
  REM_LOG="$REM_DIR/remediation-$(date +%Y%m%d-%H%M%S).log"
  : > "$REM_LOG" 2>/dev/null
  # keep only the newest KEEP_REM_LOGS (including this one); delete the rest
  local old
  ls -1t "$REM_DIR"/remediation-*.log 2>/dev/null | tail -n +"$((KEEP_REM_LOGS + 1))" | \
    while read -r old; do rm -f "$old" 2>/dev/null; done
}

#==== Diagnostics (written to the remediation log only) =======================
gather_diag() {
  local phase="$1" rlog
  { echo "================ diagnostics ($phase) @ $(fts) ================"
    echo "host: $HOSTNAME_S   reason: ${BACKUP_FAIL_REASON:-n/a}"
    echo "--- rear -V ---";            rear -V 2>&1 | head -n 2
    echo "--- df -hT ---";             df -hT 2>&1 | grep -E 'Filesystem|/dumps|/var|/tmp|/opt'
    echo "--- mounts (dumps/rear) ---"; mount 2>&1 | grep -Ei 'dumps|rear'
    echo "--- loop devices ---";       losetup -a 2>&1
    echo "--- stale rear dirs ---";    ls -ld /dumps/rear.* 2>/dev/null; ls -ld /var/tmp/rear.* 2>/dev/null
    echo "--- rear log tail ---"
    rlog="$(ls -1t /var/log/rear/*.log 2>/dev/null | head -n1)"
    if [ -n "$rlog" ]; then echo "($rlog)"; tail -n 60 "$rlog" 2>&1; else echo "no /var/log/rear/*.log found"; fi
    echo "--- dmesg tail ---";         dmesg 2>&1 | tail -n 30
    if command -v getenforce >/dev/null 2>&1; then
      echo "--- selinux ($(getenforce 2>/dev/null)) / recent AVCs ---"
      ausearch -m avc -ts recent 2>/dev/null | tail -n 20 || echo "(no avc / audit unavailable)"
    fi
    echo "================ end diagnostics ($phase) ================"
  } >> "$REM_LOG" 2>&1
  return 0
}

#==== Auto-remediation (safe, idempotent; logs to remediation file) ===========
prune_old_isos() {
  local outdir="/var/lib/rear/output" c cfg files i=0 f
  for c in /etc/rear_iso/local.conf /etc/rear_iso/site.conf /etc/rear/local.conf /etc/rear/site.conf; do
    [ -r "$c" ] || continue
    cfg="$(grep -E '^\s*OUTPUT_URL=' "$c" 2>/dev/null | tail -n1 | sed -E 's/.*OUTPUT_URL=//; s/[" ]//g')"
    case "$cfg" in file://*) outdir="${cfg#file://}" ;; esac
  done
  [ -d "$outdir" ] || return 0
  mapfile -t files < <(ls -1t "$outdir"/*.iso 2>/dev/null)
  [ "${#files[@]}" -gt "$KEEP_ISOS" ] || return 0
  for f in "${files[@]}"; do
    i=$((i + 1)); [ "$i" -le "$KEEP_ISOS" ] && continue
    rdetail "pruning old ISO: $f"; rm -f "$f" 2>/dev/null || true
  done
  return 0
}

do_remediation() {
  rdetail "----- free space (before) -----"; df -hT "$DUMPS_DIR" /var >> "$REM_LOG" 2>&1
  local m line p

  rdetail "unmounting stale ReaR mounts under $DUMPS_DIR"
  mount 2>/dev/null \
    | awk -v d="$DUMPS_DIR/rear." 'index($3,d)==1 && index($3,"/tmp")>0 {print $3}' \
    | while read -r m; do
        [ -z "$m" ] && continue
        umount "$m" 2>/dev/null || { rdetail "lazy umount $m"; umount -l "$m" 2>/dev/null; }
      done

  rdetail "detaching stale ReaR loop devices"
  losetup -a 2>/dev/null | while IFS= read -r line; do
    case "$line" in
      *"(deleted)"*|*"$DUMPS_DIR/rear."*|*"/var/tmp/rear."*) losetup -d "${line%%:*}" 2>/dev/null || true ;;
    esac
  done

  rdetail "removing stale ReaR working dirs"
  find "$DUMPS_DIR"/rear.* -maxdepth 0 -type d -uid 0 -exec rm -rf {} \; 2>/dev/null || true
  find /var/tmp/rear.*     -maxdepth 0 -type d -uid 0 -exec rm -rf {} \; 2>/dev/null || true
  rm -f "$TSM_REAR_DIR"/* 2>/dev/null

  prune_old_isos

  if ! mountpoint -q "$DUMPS_DIR" 2>/dev/null; then
    rdetail "$DUMPS_DIR not mounted; mounting per fstab"; mount "$DUMPS_DIR" 2>/dev/null || true
  fi

  if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" != "Disabled" ] \
     && command -v restorecon >/dev/null 2>&1; then
    for p in /etc/rear /etc/rear_iso /var/lib/rear "$DUMPS_DIR"; do
      [ -e "$p" ] && restorecon -R "$p" 2>/dev/null
    done
    rdetail "applied restorecon to ReaR paths"
  fi

  rdetail "----- free space (after) -----"; df -hT "$DUMPS_DIR" /var >> "$REM_LOG" 2>&1
  return 0
}

#==== One backup attempt (original steps preserved verbatim on stdout) =========
do_backup() {
  local attempt="$1" rc=0
  BACKUP_FAIL_REASON=""
  rdetail "===== backup attempt #$attempt ====="

  # Make sure old rear backup temp files are removed
  echo "$(date +%H:%M:%S) ### remove old temp files from previous runs"
  rear_mount=$(df -h | grep -E '/dumps/rear\.[^/]+/tmp/efi_virt' | awk '{print $NF}')
  if [ -n "$rear_mount" ]; then umount "$rear_mount"; fi
  find /dumps/rear.* -maxdepth 0 -type d -uid 0 -mmin +60 -print -exec rm -rvf {} \; || true
  echo

  # SF script that creates LVM config to be used by vgrestore
  echo "$(date +%H:%M:%S) ### run vgsave ###"
  if ! vgsave; then
    BACKUP_FAIL_REASON="vgsave failed"
    echo "$(date +%H:%M:%S) ### ERROR: $BACKUP_FAIL_REASON ###"
    rdetail "===== backup attempt #$attempt FAILED ($BACKUP_FAIL_REASON) ====="
    return 1
  fi
  echo

  # temporarily remove nodev on /dumps
  echo "$(date +%H:%M:%S) ### remove nodev from /dumps ###"
  tmpmntopts=$(mount | grep dumps | awk '{print $6}' | tr -d '()' | sed 's/nodev,//g')
  if mount -o "remount,$tmpmntopts" "$DUMPS_DEV" "$DUMPS_DIR" 2>/dev/null; then
    NODEV_REMOVED=1
  else
    echo "$(date +%H:%M:%S) ### WARN: could not remove nodev from $DUMPS_DIR ###"
  fi

  # create recovery image
  echo "$(date +%H:%M:%S) ### make rear iso ###"
  if rear -v mkrescue -c "$REAR_ISO_CONF"; then
    : # success
  else
    BACKUP_FAIL_REASON="rear mkrescue failed"
    echo "$(date +%H:%M:%S) ### ERROR: $BACKUP_FAIL_REASON ###"
    rc=1
  fi
  # remove duplicate iso, another copy resides in /var/lib/rear/output/
  rm -f "$TSM_REAR_DIR"/* 2>/dev/null
  echo

  # restore nodev option on /dumps (always, even if mkrescue failed)
  mount -o remount "$DUMPS_DIR" 2>/dev/null && NODEV_REMOVED=0 || true

  # cleanup after rear runs
  echo "$(date +%H:%M:%S) ### cleanup rear temp files from rear_iso ###"
  rear_mount=$(df -h | grep -E '/dumps/rear\.[^/]+/tmp/efi_virt' | awk '{print $NF}')
  if [ -n "$rear_mount" ]; then umount "$rear_mount"; fi
  find /dumps/rear.* -maxdepth 0 -type d -uid 0 -print -exec rm -rvf {} \; || true
  echo

  if [ "$rc" -eq 0 ]; then
    rm -f /etc/facter/facts.d/sf_rear_backup.txt
    echo "$(date +%H:%M:%S) ### set puppet facts ###"
    printf "%s\n" \
      "############################################" \
      "# $PROG job sets these facts" \
      "############################################" \
      "sf_rear_backup=$(date +%Y-%m-%d\ %H:%M)" \
      "sf_rear_epoch=$(date +%s)" > /etc/puppetlabs/facter/facts.d/sf_rear_backup.txt
    echo
    rdetail "===== backup attempt #$attempt SUCCEEDED ====="
  else
    rdetail "===== backup attempt #$attempt FAILED ($BACKUP_FAIL_REASON) ====="
  fi
  return "$rc"
}

#==== Incident creation =======================================================
create_inc() {
  local short="$1" detail="$2" recurring="" msg
  if [ "$consecutive_failures" -ge "$MAX_CONSECUTIVE_FAILURES" ]; then
    recurring=" [RECURRING x${consecutive_failures} - manual intervention likely needed]"
  fi
  msg="${detail} | host=${HOSTNAME_S} | reason=${BACKUP_FAIL_REASON:-unknown} | auto-remediation attempted and did not recover | remediation_log=${REM_LOG:-none}${recurring}"
  if [ -x "$SNOW_BIN" ]; then
    note "creating ServiceNow incident (group $SNOW_GROUP)"
    "$SNOW_BIN" -w "$SNOW_GROUP" -a "$short" -m "$msg" || echo "$(date +%H:%M:%S) ### ERROR: create_snow_ticket invocation failed ###"
    rdetail "INC created: $short :: $msg"
  else
    echo "$(date +%H:%M:%S) ### ERROR: $SNOW_BIN not available; cannot raise incident ###"
    rdetail "INC tool missing: $msg"
  fi
}

#==== Quiet EXIT backstop (restore /dumps nodev only; no stdout) ==============
cleanup_on_exit() {
  [ "$STARTED_BACKUP" = "1" ] || return 0
  [ "$NODEV_REMOVED" = "1" ] && mount -o remount "$DUMPS_DIR" 2>/dev/null
  return 0
}

#==== Main ====================================================================
main() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  # serialize: never run two backups at once on the same host
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    note "another $PROG run is already in progress; exiting"
    exit 0
  fi
  trap cleanup_on_exit EXIT

  # rear_version Puppet fact (existing behaviour / path, unchanged)
  if ! facter -p | grep -q rear_version ; then
    rear_version=$(rear -V | awk '{print $2}')
    echo
    echo "Creating Rear Version fact..."
    echo
    echo "rear_version=$rear_version" > /etc/puppetlabs/facter/facts.d/rear_version.txt
  fi

  if [ "$RUN_BACKUP" != "yes" ]; then
    echo "skipping rear backup"
    exit 0
  fi

  load_state
  STARTED_BACKUP=1
  write_status running backup 1

  # ---- attempt 1 -----------------------------------------------------------
  if do_backup 1; then
    consecutive_failures=0; last_success_epoch="$(date +%s)"
    write_state success; write_status success done 1
    exit 0
  fi

  # ---- remediation + single retry -----------------------------------------
  note "backup failed (${BACKUP_FAIL_REASON}); starting auto-remediation"
  start_remediation_log
  rnote "AUTO-REMEDIATION START (reason: ${BACKUP_FAIL_REASON:-unknown})"
  gather_diag before
  do_remediation
  gather_diag after-remediation
  rnote "AUTO-REMEDIATION END; retrying backup once"
  write_status remediated retry 2

  if do_backup 2; then
    consecutive_failures=0; last_success_epoch="$(date +%s)"
    rnote "backup RECOVERED after auto-remediation; no incident"
    write_state recovered; write_status recovered done 2
    if [ "$RAISE_INC_ON_RECOVERY" = "yes" ]; then
      create_inc "ReaR backup auto-recovered on $HOSTNAME_S (informational)" \
                 "Initial ReaR backup failed but auto-remediation recovered it on retry."
    fi
    exit 0
  fi

  # ---- still failing -> raise incident ------------------------------------
  consecutive_failures=$((consecutive_failures + 1))
  gather_diag post-failure
  rnote "backup STILL FAILING after auto-remediation; raising incident"
  write_state failed; write_status failed escalate 2
  create_inc "ReaR backup failed and auto-remediation could not recover on $HOSTNAME_S" \
             "ReaR backup failed on both the initial run and the post-remediation retry."
  exit 1
}

main "$@"
