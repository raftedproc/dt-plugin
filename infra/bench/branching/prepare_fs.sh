#!/usr/bin/env bash
# prepare_fs.sh - one preallocated loop image with a Btrfs or XFS filesystem.
#
# The image is the substrate for a branching run: branchctl keeps its own Btrfs
# image (and every CoW subvolume) inside it, so the outer filesystem decides how
# a large preallocated file behaves under CoW writes. The script refuses to work
# with an image it did not create, refuses to touch a root without its marker
# file, and prints a plan instead of acting when --dry-run is given.
#
# What it creates under --root (default /var/tmp/mdb-branch-bench):
#   images/<fs>-<size>g.img   preallocated, mysize = --size + --extra-gib
#   mnt/<fs>-<size>g/         mountpoint (nosuid,nodev,noatime)
#   mnt/<fs>-<size>g/datadir  empty MariaDB datadir slot for the raw (non-
#                             branchctl) control; created, never touched again
#   mnt/<fs>-<size>g/dumps    staging area for --fill dump runs
#   state/fs.env              image, loop device, mountpoint, UUID
#
# The lab root (mnt/<fs>-<size>g/lab) is deliberately NOT created here:
# branchctl init refuses an existing root.

set -euo pipefail

PROG=${0##*/}
MDB_SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/common.sh
. "$MDB_SCRIPT_DIR/lib/common.sh"

FS=
SIZE_GIB=
EXTRA_GIB=4
MIN_FREE_GIB=1
ACTION=prepare
FORCE_REMOVE=0
DROP_LAB=0
INIT_DATADIR=0
CHECK_ONLY=0

usage() {
  cat <<USAGE
Usage: $PROG --fs btrfs|xfs --size GiB [options]

Creates (once) a preallocated loop image, formats it, mounts it under the bench
root and records what it did in state/fs.env. Repeated calls are no-ops when the
image already matches; --force-remove recreates it.

Required:
  --fs FS            btrfs or xfs (the outer filesystem of the lab image)
  --size GiB         size of the branchable lab image inside that filesystem

Options:
  --extra-gib N      outer image = --size + N GiB for filesystem metadata and
                     the CoW overhead of the image file itself (default 4)
  --root DIR         bench root (default $MDB_DEFAULT_ROOT)
  --min-free-gib N   free space that must remain on the host after the image
                     is allocated (default 1)
  --force-remove     delete the image, mountpoint and state, then prepare again;
                     refuses to drop an existing lab unless --drop-lab
  --drop-lab         with --force-remove/--clean: also delete mnt/<fs>-<size>g/lab
  --clean            unmount, detach and delete the image, then exit
  --check            verify the prepared filesystem, change nothing
  --init-datadir     run mariadb-install-db in mnt/<fs>-<size>g/datadir
                     (for the raw datadir control, not used by branchctl)
  --dry-run          print the commands instead of running them
  --verbose          log every command
  -h, --help         this help

Examples:
  sudo bash $PROG --fs btrfs --size 20
  sudo bash $PROG --fs xfs --size 40 --extra-gib 2
  sudo bash $PROG --fs btrfs --size 20 --check
  sudo bash $PROG --fs btrfs --size 20 --clean --drop-lab
  sudo bash $PROG --fs btrfs --size 20 --force-remove --drop-lab

Exit codes: 0 ok, 1 failure, 2 usage error.
USAGE
}

# ---------------------------------------------------------------- arguments

while [ $# -gt 0 ]; do
  case $1 in
    --fs)
      shift
      FS=${1:-}
      if [ -z "$FS" ]; then mb_usage_error "--fs needs btrfs or xfs"; fi
      ;;
    --fs=*) FS=${1#*=} ;;
    --size)
      shift
      SIZE_GIB=${1:-}
      if [ -z "$SIZE_GIB" ]; then mb_usage_error "--size needs a value in GiB"; fi
      ;;
    --size=*) SIZE_GIB=${1#*=} ;;
    --extra-gib)
      shift
      EXTRA_GIB=${1:-}
      if [ -z "$EXTRA_GIB" ]; then mb_usage_error "--extra-gib needs a value"; fi
      ;;
    --extra-gib=*) EXTRA_GIB=${1#*=} ;;
    --min-free-gib)
      shift
      MIN_FREE_GIB=${1:-}
      if [ -z "$MIN_FREE_GIB" ]; then mb_usage_error "--min-free-gib needs a value"; fi
      ;;
    --min-free-gib=*) MIN_FREE_GIB=${1#*=} ;;
    --root)
      shift
      MDB_ROOT=${1:-}
      if [ -z "$MDB_ROOT" ]; then mb_usage_error "--root needs a path"; fi
      ;;
    --root=*) MDB_ROOT=${1#*=} ;;
    --force-remove) FORCE_REMOVE=1 ;;
    --drop-lab) DROP_LAB=1 ;;
    --clean) ACTION=clean ;;
    --check) CHECK_ONLY=1 ;;
    --init-datadir) INIT_DATADIR=1 ;;
    --dry-run) MDB_DRY_RUN=1 ;;
    --verbose) MDB_VERBOSE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) mb_usage_error "unknown argument: $1" ;;
  esac
  shift
done

if [ "$ACTION" = clean ] && [ "$CHECK_ONLY" -eq 1 ]; then
  mb_usage_error "--clean and --check cannot be combined"
fi
if [ -n "$FS" ]; then mb_require_choice "$FS" "--fs" btrfs xfs; fi
if [ -n "$SIZE_GIB" ]; then mb_require_range "$SIZE_GIB" "--size" 1 1024; fi
mb_require_positive "$EXTRA_GIB" "--extra-gib"
mb_require_uint "$MIN_FREE_GIB" "--min-free-gib"
if [ "$MDB_VERBOSE" -eq 1 ]; then mb_log "verbose logging enabled"; fi

if [ -z "$FS" ]; then mb_usage_error "--fs is required (btrfs or xfs)"; fi
if [ -z "$SIZE_GIB" ]; then mb_usage_error "--size is required (GiB)"; fi

# ---------------------------------------------------------------- paths

case $MDB_ROOT in
  /*) ;;
  *) mb_usage_error "--root must be an absolute path" ;;
esac
case $MDB_ROOT in
  /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/var/lib|/var/log|/var/tmp)
    mb_usage_error "refusing to use $MDB_ROOT as the bench root" ;;
esac

OUTER_GIB=$((SIZE_GIB + EXTRA_GIB))
if [ "$OUTER_GIB" -gt 1024 ]; then
  mb_usage_error "the outer image would be ${OUTER_GIB} GiB; branchctl accepts at most 1024 GiB"
fi

IMAGE_DIR=$MDB_ROOT/images
IMAGE=$IMAGE_DIR/$FS-${SIZE_GIB}g.img
MOUNTPOINT=$MDB_ROOT/mnt/$FS-${SIZE_GIB}g
LAB_ROOT=$MOUNTPOINT/lab
DATADIR=$MOUNTPOINT/datadir
DUMPS=$MOUNTPOINT/dumps
STATE=$(mb_state_path)
OUTER_BYTES=$((OUTER_GIB * 1024 * 1024 * 1024))

# branchctl builds Unix socket paths under the lab root and refuses roots longer
# than 48 bytes, so fail here rather than in the middle of a fill.
LAB_BYTES=${#LAB_ROOT}
if [ "$LAB_BYTES" -gt "$MDB_MAX_LAB_PATH_BYTES" ]; then
  mb_die "lab root is $LAB_BYTES bytes, branchctl allows $MDB_MAX_LAB_PATH_BYTES: $LAB_ROOT"
fi

# ------------------------------------------------------------- helpers

# Probes are read-only and must never abort the script: a missing image, an
# empty output or a failing blkid is information, not an error.
probe_image_type() { # image
  { blkid -p -o export -- "$1" 2>/dev/null || true; } | awk -F= '$1 == "TYPE" { print $2; exit }'
}

probe_image_label() { # image
  { blkid -p -o export -- "$1" 2>/dev/null || true; } | awk -F= '$1 == "LABEL" { print $2; exit }'
}

image_size() { # image
  { stat -c %s -- "$1" 2>/dev/null || true; }
}

free_bytes() { # dir
  { df -P -B1 -- "$1" 2>/dev/null || true; } | awk 'NR == 2 { print $4 }'
}

mount_source() { # mountpoint -> loop device or empty
  { findmnt -M "$1" -n -o SOURCE 2>/dev/null || true; } | head -n 1
}

mount_fstype() { # mountpoint -> fstype or empty
  { findmnt -M "$1" -n -o FSTYPE 2>/dev/null || true; } | head -n 1
}

image_loops() { # image -> loop devices attached to it, one per line
  { losetup -j -- "$1" 2>/dev/null || true; } | cut -d: -f1
}

# --------------------------------------------------------------- cleanup

clean_fs() {
  local source loops loop
  if [ "$MDB_DRY_RUN" -eq 0 ] && [ -d "$LAB_ROOT" ] && [ "$DROP_LAB" -eq 0 ]; then
    mb_die "refusing to remove $MOUNTPOINT: it still holds a lab ($LAB_ROOT); pass --drop-lab to delete it"
  fi
  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: umount %s (if mounted)\n" "$MOUNTPOINT"
    printf "DRY: losetup -d <loop of %s> (if attached)\n" "$IMAGE"
    printf "DRY: rm -rf --one-file-system %s %s\n" "$MOUNTPOINT" "$IMAGE"
    printf "DRY: rm -f %s\n" "$STATE"
    return 0
  fi
  source=$(mount_source "$MOUNTPOINT")
  if [ -n "$source" ]; then
    mb_log "unmount $MOUNTPOINT ($source)"
    if ! mb_run umount -- "$MOUNTPOINT"; then
      mb_die "cannot unmount $MOUNTPOINT; something still uses it: $(findmnt -M "$MOUNTPOINT" -n -o TARGET,SOURCE 2>/dev/null)"
    fi
  fi
  loops=$(image_loops "$IMAGE")
  for loop in $loops; do
    mb_log "detach $loop"
    mb_run losetup -d -- "$loop"
  done
  if [ -e "$MOUNTPOINT" ]; then mb_safe_rm_rf "$MOUNTPOINT"; fi
  if [ -e "$IMAGE" ]; then mb_safe_rm_rf "$IMAGE"; fi
  if [ -e "$STATE" ]; then mb_run rm -f -- "$STATE"; fi
  mb_log "removed $FS ${SIZE_GIB}GiB under $MDB_ROOT"
}

# -------------------------------------------------------------- state I/O

write_state() {
  local uuid tmp
  uuid=$(blkid -p -o export -- "$IMAGE" 2>/dev/null | awk -F= '$1 == "UUID" { print $2; exit }')
  tmp=$MDB_ROOT/tmp/state.$FS.$SIZE_GIB.$$
  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: write %s\n" "$STATE"
    return 0
  fi
  {
    printf "# written by bench/branching/prepare_fs.sh\n"
    printf "STATE_VERSION=1\n"
    printf "FS=%s\n" "$FS"
    printf "SIZE_GIB=%s\n" "$SIZE_GIB"
    printf "EXTRA_GIB=%s\n" "$EXTRA_GIB"
    printf "OUTER_GIB=%s\n" "$OUTER_GIB"
    printf "OUTER_BYTES=%s\n" "$OUTER_BYTES"
    printf "IMAGE=%s\n" "$IMAGE"
    printf "MOUNTPOINT=%s\n" "$MOUNTPOINT"
    printf "LOOP=%s\n" "$LOOP"
    printf "LAB_ROOT=%s\n" "$LAB_ROOT"
    printf "DATADIR=%s\n" "$DATADIR"
    printf "DUMPS=%s\n" "$DUMPS"
    printf "FS_LABEL=%s\n" "$MDB_FS_LABEL"
    printf "FS_UUID=%s\n" "$uuid"
    printf "MOUNT_OPTS=%s\n" "$MOUNT_OPTS"
    printf "CREATED_AT=%s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } >"$tmp"
  mv -f -- "$tmp" "$STATE"
}

# ------------------------------------------------------------ verification

verify_prepared() {
  local failures=0 source fstype size type label loops
  if [ ! -f "$MDB_ROOT/$MDB_ROOT_MARKER" ]; then
    printf "FAIL  %s: no marker, the root does not belong to this harness\n" "$MDB_ROOT"
    return 1
  fi
  if [ ! -f "$STATE" ]; then
    printf "FAIL  %s: no state file, nothing is prepared\n" "$STATE"
    return 1
  fi
  size=$(image_size "$IMAGE")
  if [ ! -f "$IMAGE" ]; then
    printf "FAIL  %s: image is missing\n" "$IMAGE"
    failures=$((failures + 1))
  elif [ "$size" != "$OUTER_BYTES" ]; then
    printf "FAIL  %s: %s bytes, expected %s\n" "$IMAGE" "$size" "$OUTER_BYTES"
    failures=$((failures + 1))
  else
    printf "PASS  %s: %s GiB apparent size\n" "$IMAGE" "$OUTER_GIB"
  fi
  type=$(probe_image_type "$IMAGE")
  if [ "$type" != "$FS" ]; then
    printf "FAIL  %s: blkid reports %s, expected %s\n" "$IMAGE" "${type:-nothing}" "$FS"
    failures=$((failures + 1))
  else
    printf "PASS  %s: formatted %s\n" "$IMAGE" "$type"
  fi
  label=$(probe_image_label "$IMAGE")
  if [ "$label" != "$MDB_FS_LABEL" ]; then
    printf "WARN  %s: label %s, expected %s\n" "$IMAGE" "${label:-none}" "$MDB_FS_LABEL"
  else
    printf "PASS  %s: label %s\n" "$IMAGE" "$label"
  fi
  source=$(mount_source "$MOUNTPOINT")
  fstype=$(mount_fstype "$MOUNTPOINT")
  if [ -z "$source" ]; then
    printf "FAIL  %s: not mounted\n" "$MOUNTPOINT"
    failures=$((failures + 1))
  elif [ "$fstype" != "$FS" ]; then
    printf "FAIL  %s: mounted as %s, expected %s\n" "$MOUNTPOINT" "$fstype" "$FS"
    failures=$((failures + 1))
  else
    printf "PASS  %s: mounted from %s (%s)\n" "$MOUNTPOINT" "$source" "$fstype"
  fi
  loops=$(image_loops "$IMAGE")
  if [ -z "$loops" ]; then
    printf "WARN  %s: no loop device attached\n" "$IMAGE"
  else
    printf "PASS  %s: loop %s\n" "$IMAGE" "$(printf "%s" "$loops" | tr "\n" " ")"
  fi
  if [ "$failures" -eq 0 ]; then return 0; fi
  return 1
}

# ---------------------------------------------------------------- actions

init_root_dirs() {
  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: mkdir -p %s %s\n" "$DATADIR" "$DUMPS"
    return 0
  fi
  mb_run mkdir -p -- "$DATADIR" "$DUMPS"
}

maybe_init_datadir() {
  local basedir
  if [ "$INIT_DATADIR" -ne 1 ]; then return 0; fi
  if [ "$MDB_DRY_RUN" -eq 0 ] && [ -d "$DATADIR/mysql" ]; then
    mb_log "datadir already initialized: $DATADIR"
    return 0
  fi
  basedir=$(dirname -- "$(dirname -- "$MDB_SERVER")")
  mb_log "mariadb-install-db in $DATADIR (basedir $basedir)"
  mb_run_as_user "$MDB_USER" "$MDB_INSTALL_DB" --no-defaults \
    "--datadir=$DATADIR" "--basedir=$basedir" \
    --auth-root-authentication-method=socket \
    "--auth-root-socket-user=$MDB_USER" --skip-test-db
}

prepare() {
  local avail needed loops type want_fs want_size want_image

  if [ "$MDB_DRY_RUN" -eq 1 ]; then
    printf "DRY: mkdir -p %s\n" "$MDB_ROOT/{state,images,mnt,locks,tmp}"
    printf "DRY: fallocate -l %s %s\n" "$OUTER_BYTES" "$IMAGE"
    if [ "$FS" = btrfs ]; then
      printf "DRY: mkfs.btrfs -f -L %s %s\n" "$MDB_FS_LABEL" "$IMAGE"
    else
      printf "DRY: mkfs.xfs -f -L %s %s\n" "$MDB_FS_LABEL" "$IMAGE"
    fi
    printf "DRY: losetup --find --show %s\n" "$IMAGE"
    printf "DRY: mount -t %s -o %s /dev/loopN %s\n" "$FS" "$MOUNT_OPTS" "$MOUNTPOINT"
    printf "DRY: mkdir -p %s %s\n" "$DATADIR" "$DUMPS"
    printf "DRY: write %s\n" "$STATE"
    return 0
  fi

  if [ "$CHECK_ONLY" -eq 1 ]; then
    verify_prepared
    return $?
  fi

  mb_init_root

  if [ -f "$STATE" ]; then
    want_fs=$FS
    want_size=$SIZE_GIB
    want_image=$IMAGE
    mb_state_load
    if [ "$want_fs" != "$FS" ] || [ "$want_size" != "$SIZE_GIB" ] || [ "$want_image" != "$IMAGE" ]; then
      mb_die "state file describes $FS ${SIZE_GIB}GiB ($IMAGE), asked for $want_fs ${want_size}GiB ($want_image); run --force-remove to replace it"
    fi
    if [ -z "$(mount_source "$MOUNTPOINT")" ]; then
      mb_log "image exists but is not mounted; mounting $MOUNTPOINT"
      loops=$(image_loops "$IMAGE")
      if [ -n "$loops" ]; then LOOP=$(printf "%s" "$loops" | head -n 1);
      else LOOP=$(mb_run losetup --find --show -- "$IMAGE"); fi
      mb_run mkdir -p -- "$MOUNTPOINT"
      mb_run mount -t "$FS" -o "$MOUNT_OPTS" -- "$LOOP" "$MOUNTPOINT"
      write_state
    fi
    init_root_dirs
    maybe_init_datadir
    verify_prepared
    mb_log "already prepared: $FS ${SIZE_GIB}GiB at $MOUNTPOINT"
    return 0
  fi

  # An image without a state file is either ours (label + size match: adopt) or
  # foreign. Adopting keeps --force-remove unnecessary after a crash.
  if [ -e "$IMAGE" ]; then
    type=$(probe_image_type "$IMAGE")
    if [ "$type" = "$FS" ] && [ "$(image_size "$IMAGE")" = "$OUTER_BYTES" ] \
      && [ "$(probe_image_label "$IMAGE")" = "$MDB_FS_LABEL" ]; then
      mb_log "adopting existing $IMAGE (no state file)"
      loops=$(image_loops "$IMAGE")
      if [ -n "$loops" ]; then LOOP=$(printf "%s" "$loops" | head -n 1);
      else LOOP=$(mb_run losetup --find --show -- "$IMAGE"); fi
      mb_run mkdir -p -- "$MOUNTPOINT"
      mb_run mount -t "$FS" -o "$MOUNT_OPTS" -- "$LOOP" "$MOUNTPOINT"
      write_state
      init_root_dirs
      verify_prepared
      return $?
    fi
    mb_die "$IMAGE exists but is not a $FS image of $OUTER_GIB GiB labelled $MDB_FS_LABEL; run --force-remove"
  fi

  avail=$(free_bytes "$IMAGE_DIR")
  needed=$((OUTER_BYTES + MIN_FREE_GIB * 1024 * 1024 * 1024))
  used=$((OUTER_BYTES / 1024 / 1024 / 1024))
  if [ "$avail" -lt "$needed" ]; then
    mb_die "not enough free space on $(dirname "$IMAGE_DIR"): need $((needed / 1024 / 1024 / 1024)) GiB for a ${used} GiB image plus ${MIN_FREE_GIB} GiB reserve, have $((avail / 1024 / 1024 / 1024)) GiB"
  fi
  mb_log "free space check: $((avail / 1024 / 1024 / 1024)) GiB available, need $((needed / 1024 / 1024 / 1024)) GiB"

  mb_log "allocate $OUTER_GIB GiB image $IMAGE"
  mb_run mkdir -p -- "$IMAGE_DIR"
  mb_run fallocate -l "$OUTER_BYTES" -- "$IMAGE"

  type=$(probe_image_type "$IMAGE")
  if [ -n "$type" ]; then
    mb_die "refusing to format $IMAGE: blkid already sees a $type signature"
  fi
  if [ "$FS" = btrfs ]; then
    mb_run mkfs.btrfs -f -L "$MDB_FS_LABEL" -- "$IMAGE"
  else
    mb_run mkfs.xfs -f -L "$MDB_FS_LABEL" -- "$IMAGE"
  fi

  loops=$(image_loops "$IMAGE")
  if [ -n "$loops" ]; then
    LOOP=$(printf "%s" "$loops" | head -n 1)
  else
    LOOP=$(mb_run losetup --find --show -- "$IMAGE")
  fi
  mb_log "loop device $LOOP"
  mb_run mkdir -p -- "$MOUNTPOINT"
      mb_run mount -t "$FS" -o "$MOUNT_OPTS" -- "$LOOP" "$MOUNTPOINT"
  write_state
  init_root_dirs
  maybe_init_datadir
  verify_prepared
  mb_log "prepared $FS ${SIZE_GIB}GiB (outer ${OUTER_GIB}GiB) at $MOUNTPOINT"
}

# ------------------------------------------------------------------- main

if [ "$ACTION" = clean ]; then
  if [ "$MDB_DRY_RUN" -eq 0 ] && [ ! -e "$MDB_ROOT" ]; then
    printf "%s: nothing to clean, %s does not exist\n" "$PROG" "$MDB_ROOT" >&2
    exit 0
  fi
  if [ "$MDB_DRY_RUN" -eq 0 ]; then
    mb_require_linux
    mb_require_root
    mb_require_cmd losetup "util-linux"
    mb_require_cmd findmnt "util-linux"
  fi
  clean_fs
  exit 0
fi

if [ "$MDB_DRY_RUN" -eq 0 ] && [ "$CHECK_ONLY" -eq 0 ]; then
  mb_require_linux
  mb_require_root
  mb_require_cmd fallocate "util-linux"
  mb_require_cmd losetup "util-linux"
  mb_require_cmd mount "util-linux"
  mb_require_cmd findmnt "util-linux"
  mb_require_cmd blkid "util-linux"
  mb_require_cmd df "coreutils"
  if [ "$FS" = btrfs ]; then
    mb_require_cmd mkfs.btrfs "btrfs-progs"
    mb_require_cmd btrfs "btrfs-progs"
  else
    mb_require_cmd mkfs.xfs "xfsprogs"
  fi
fi

MOUNT_OPTS=nosuid,nodev,noatime
LOOP=

if [ "$FORCE_REMOVE" -eq 1 ] && [ "$MDB_DRY_RUN" -eq 0 ]; then
  mb_log "--force-remove: dropping $FS ${SIZE_GIB}GiB first"
  clean_fs
fi

prepare

if [ "$CHECK_ONLY" -eq 1 ]; then exit 0; fi
if [ "$MDB_DRY_RUN" -eq 1 ]; then exit 0; fi

printf "\n" >&2
printf "filesystem ready\n" >&2
printf "  fs         %s\n" "$FS" >&2
printf "  size       %s GiB lab image, %s GiB outer image\n" "$SIZE_GIB" "$OUTER_GIB" >&2
printf "  image      %s\n" "$IMAGE" >&2
printf "  mountpoint %s\n" "$MOUNTPOINT" >&2
printf "  lab root   %s (created by run_branch_bench.sh)\n" "$LAB_ROOT" >&2
printf "  state      %s\n" "$STATE" >&2