#!/usr/bin/env bash
# Shared helper for the REMOTE-MOUNTS ROOT: a host directory that is a *shared*
# mount in the engine's mount namespace, so a FUSE mount made by one container
# (aw-app-filesystem) is seen by containers that are ALREADY RUNNING (agents,
# code-server) without recreating them. Sourced by bootstrap/workspace/
# {install,verify}.sh. Not meant to be executed directly.
#
# WHY IT HAS TO BE PREPARED, MEASURED 2026-12-21 (design-aw-app-filesystem-v1):
# the workspace tree is a *slave* mount in the engine namespace, so a mount made
# beneath it in one container never propagates upward or sideways. Making the
# root a shared mount (`mount --bind R R; mount --make-shared R`) is what makes
# a mount in container A readable, byte for byte, from a running sibling bound
# `rslave`. The mount is NOT persistent: it vanishes with the engine's mount
# namespace, so it has to be re-applied on every boot, and verified on every
# boot (anything install.sh guarantees must be asserted by verify.sh as well,
# or it only ever applies to a host with no container yet).
#
# SCOPE: this only PREPARES and PROBES the root. It never grants /dev/fuse or
# SYS_ADMIN (that is the operator's `--host-power=fuse`), never mounts anything
# remote, and does nothing at all unless `fuse` is in the effective grant set.
#
# FAILURE IS A SIGNAL, NOT A CRASH. An unavailable root must not take the
# workspace down (a verify.sh failure aborts the whole module chain), so every
# failure is reported as a degradation marker with a one-line reason and the
# workspace is simply not told about a root (AW_REMOTE_MOUNTS_ROOT stays unset
# and aw-app-filesystem shows "Unsupported"). SET and CLEAR live in
# shared_root_sync_marker, the one writer of that marker.

# Relative to the workspace host dir. AW_REMOTE_MOUNTS_ROOT carries the HOST
# path (like AW_WORKSPACE_HOST_DIR); inside the workspace container the same
# directory is /opt/aw-workspace/.aw-workspace/mounts.
SHARED_ROOT_REL="${SHARED_ROOT_REL:-.aw-workspace/mounts}"
SHARED_ROOT_MARKER_NAME="shared-mount-root"

# shared_root_wants <host_power_csv> — 0 when `fuse` was granted (or the blunt
# `privileged`, which implies every device).
shared_root_wants() {
  case ",${1:-}," in
    *,fuse,*|*,privileged,*) return 0 ;;
  esac
  return 1
}

# shared_root_path <host_dir>
shared_root_path() {
  printf '%s/%s\n' "${1%/}" "$SHARED_ROOT_REL"
}

# shared_root_state <dir> — prints exactly one of:
#   missing   the directory does not exist
#   plain     it exists but is not itself a mount point
#   private   a mount point whose propagation is private (or slave-only)
#   shared    a mount point with a `shared:N` peer group
# Reads /proc/self/mountinfo (override with SHARED_ROOT_MOUNTINFO for tests).
# Field 5 is the mount point; optional fields sit between field 6 and the
# `-` separator, and `shared:N` is one of them. Octal escapes (\040) in the
# path are decoded before comparing.
shared_root_state() {
  local dir="$1" mi="${SHARED_ROOT_MOUNTINFO:-/proc/self/mountinfo}" real
  if [ ! -d "$dir" ]; then
    echo missing
    return 0
  fi
  real="$(cd "$dir" 2>/dev/null && pwd -P)" || real="$dir"
  awk -v want="$real" '
    function unesc(s,   out, i, c, o) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\" && substr(s, i + 1, 3) ~ /^[0-7][0-7][0-7]$/) {
          o = substr(s, i + 1, 3)
          out = out sprintf("%c", (substr(o,1,1) * 64) + (substr(o,2,1) * 8) + substr(o,3,1))
          i += 3
        } else out = out c
      }
      return out
    }
    {
      if (unesc($5) != want) next
      found = 1; shared = 0
      for (i = 7; i <= NF && $i != "-"; i++) if ($i ~ /^shared:[0-9]+$/) shared = 1
    }
    END {
      if (!found) print "plain"
      else if (shared) print "shared"
      else print "private"
    }
  ' "$mi"
}

# shared_root_prepare <dir> — make <dir> a shared mount, idempotently.
#
# Idempotent means a REPEAT BOOT must not stack another bind on top of the one
# already there (every stacked bind is one more mount entry to clean up and one
# more thing that can disagree with the next). So: bind only when the directory
# is not a mount point yet, and `--make-shared` only when it is not shared yet.
#
# Prints a one-line reason on stderr and returns non-zero on failure; the
# reasons are stable codes (not-root | mkdir-failed | bind-failed |
# make-shared-failed | not-shared-after) followed by the detail.
shared_root_prepare() {
  local dir="$1" state
  if [ "$(id -u)" != "0" ]; then
    echo "not-root: only root can create a shared mount (uid $(id -u))" >&2
    return 1
  fi
  mkdir -p "$dir" 2>/dev/null || { echo "mkdir-failed: cannot create $dir" >&2; return 1; }
  # Mount points are root-owned 0755: the workspace's uid 1001 must not be able
  # to put anything here that a consumer could mistake for a mount.
  chmod 0755 "$dir" 2>/dev/null || true

  state="$(shared_root_state "$dir")"
  if [ "$state" = "plain" ]; then
    mount --bind "$dir" "$dir" 2>/dev/null \
      || { echo "bind-failed: mount --bind $dir $dir was refused" >&2; return 1; }
    state="$(shared_root_state "$dir")"
  fi
  if [ "$state" != "shared" ]; then
    mount --make-shared "$dir" 2>/dev/null \
      || { echo "make-shared-failed: mount --make-shared $dir was refused" >&2; return 1; }
  fi
  state="$(shared_root_state "$dir")"
  if [ "$state" != "shared" ]; then
    echo "not-shared-after: $dir is '$state' after prepare" >&2
    return 1
  fi
  return 0
}

# shared_root_probe <dir> — the boot-permission proof, not just a flag read.
# Passes only when the root is a shared mount AND this process can really mount
# beneath it and unmount again (a tmpfs round trip). The flag alone has been
# seen true on a host where mounting was then refused.
#
# The probe mount is always removed, including on failure.
shared_root_probe() {
  local dir="$1" state probe
  state="$(shared_root_state "$dir")"
  if [ "$state" != "shared" ]; then
    echo "not-shared: $dir is '$state', not a shared mount" >&2
    return 1
  fi
  probe="$dir/.probe.$$"
  mkdir -p "$probe" 2>/dev/null || { echo "probe-mkdir-failed: cannot create $probe" >&2; return 1; }
  if ! mount -t tmpfs -o size=64k,mode=0700 aw-mount-probe "$probe" 2>/dev/null; then
    rmdir "$probe" 2>/dev/null || true
    echo "probe-mount-refused: this process cannot mount beneath $dir" >&2
    return 1
  fi
  if ! umount "$probe" 2>/dev/null; then
    umount -l "$probe" 2>/dev/null || true
    rmdir "$probe" 2>/dev/null || true
    echo "probe-umount-failed: probe mount under $dir could not be removed" >&2
    return 1
  fi
  rmdir "$probe" 2>/dev/null || true
  return 0
}

# shared_root_marker_path — the per-machine degradation marker (same directory
# internal/bootstrap.ReadDegradations relays into `status` and the ops Health
# payload).
shared_root_marker_path() {
  printf '%s/%s\n' "${AW_DEGRADATIONS_DIR:-$HOME/.aw-remote-host/degradations}" "$SHARED_ROOT_MARKER_NAME"
}

# shared_root_sync_marker <host_dir> <host_power_csv>
#
# The ONE writer of the marker: SET on a failed prepare/probe, CLEAR when the
# root is healthy or no longer wanted. Prints the resolved root path on stdout
# ONLY when the root is usable (the caller exports exactly that); prints
# nothing when it is not wanted or not usable. Never returns non-zero, so a
# caller under `set -e` cannot be taken down by it.
shared_root_sync_marker() {
  local host_dir="$1" power="$2" dir marker reason
  marker="$(shared_root_marker_path)"
  if ! shared_root_wants "$power"; then
    rm -f "$marker" 2>/dev/null || true
    return 0
  fi
  dir="$(shared_root_path "$host_dir")"
  if reason="$( { shared_root_prepare "$dir" && shared_root_probe "$dir"; } 2>&1 >/dev/null )"; then
    rm -f "$marker" 2>/dev/null || true
    printf '%s\n' "$dir"
    return 0
  fi
  mkdir -p "$(dirname "$marker")" 2>/dev/null || true
  printf 'shared mount root unavailable: %s. aw-app-filesystem will show Unsupported until this clears; the workspace itself is unaffected. Re-run bootstrap after fixing.\n' \
    "${reason:-unknown failure}" > "$marker" 2>/dev/null || true
  return 0
}
