#!/usr/bin/env bash
# Tests bootstrap/lib/shared_mount_root.sh in ISOLATION: every real mount runs
# inside a throwaway user+mount namespace (`unshare -Urm`), so nothing here can
# touch the host's mount table, grant a device, or recreate a container. The
# namespace is gone when the child exits, which is also why a repeat-boot is
# simulated by calling the same functions again in the same namespace.
#
# Run: tests/bootstrap/shared_mount_root_test.sh
#
# The namespace tests need unprivileged user namespaces. When the machine
# forbids them the suite says SKIP loudly and counts them, instead of passing
# silently — a green run that skipped the propagation proof is not evidence.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$REPO_DIR/bootstrap/lib/shared_mount_root.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# shellcheck source=../../bootstrap/lib/shared_mount_root.sh
source "$LIB"

fail=0
skipped=0
expect() {
  local what="$1" want="$2" got="$3"
  if [ "$got" = "$want" ]; then
    echo "ok   - $what"
  else
    echo "FAIL - $what: got [$got], want [$want]" >&2
    fail=1
  fi
}

# ---- pure parsing / policy ---------------------------------------------------
expect "wants: fuse"          "0" "$(shared_root_wants "kvm,fuse" && echo 0 || echo 1)"
expect "wants: privileged"    "0" "$(shared_root_wants "privileged" && echo 0 || echo 1)"
expect "wants: none"          "1" "$(shared_root_wants "" && echo 0 || echo 1)"
expect "wants: kvm,tun only"  "1" "$(shared_root_wants "kvm,tun" && echo 0 || echo 1)"
expect "path under .aw-workspace/mounts" "/h/aw-workspace/.aw-workspace/mounts" \
  "$(shared_root_path /h/aw-workspace/)"

mkdir -p "$TMP/r/shared" "$TMP/r/private" "$TMP/r/plain" "$TMP/r/with space"
cat > "$TMP/mountinfo" <<EOF
10 1 0:5 / / rw - overlay overlay rw
20 10 0:6 / $TMP/r/shared rw shared:42 - ext4 /dev/x rw
21 10 0:7 / $TMP/r/private rw - ext4 /dev/x rw
22 10 0:8 / $TMP/r/with\\040space rw master:3 shared:9 - ext4 /dev/x rw
23 10 0:9 / $TMP/r/slaveonly rw master:3 - ext4 /dev/x rw
EOF
mkdir -p "$TMP/r/slaveonly"
export SHARED_ROOT_MOUNTINFO="$TMP/mountinfo"
expect "state: missing"            "missing" "$(shared_root_state "$TMP/r/nope")"
expect "state: plain directory"    "plain"   "$(shared_root_state "$TMP/r/plain")"
expect "state: shared mount"       "shared"  "$(shared_root_state "$TMP/r/shared")"
expect "state: private mount"      "private" "$(shared_root_state "$TMP/r/private")"
expect "state: escaped path, shared+master" "shared" "$(shared_root_state "$TMP/r/with space")"
expect "state: slave-only is NOT shared" "private" "$(shared_root_state "$TMP/r/slaveonly")"
unset SHARED_ROOT_MOUNTINFO

# ---- not-wanted: no marker, nothing mounted ----------------------------------
export AW_DEGRADATIONS_DIR="$TMP/degr"
mkdir -p "$AW_DEGRADATIONS_DIR"
echo stale > "$AW_DEGRADATIONS_DIR/$SHARED_ROOT_MARKER_NAME"
out="$(shared_root_sync_marker "$TMP/ws0" "kvm,tun")"
expect "not wanted: prints no root" "" "$out"
expect "not wanted: stale marker cleared" "0" "$([ -e "$AW_DEGRADATIONS_DIR/$SHARED_ROOT_MARKER_NAME" ] && echo 1 || echo 0)"
expect "not wanted: nothing created" "0" "$([ -e "$TMP/ws0" ] && echo 1 || echo 0)"

# ---- non-root: clear, named reason, marker SET, never fatal -------------------
if [ "$(id -u)" != "0" ]; then
  rc=0; out="$(shared_root_sync_marker "$TMP/ws1" "fuse")" || rc=$?
  expect "non-root: sync never fails the caller" "0" "$rc"
  expect "non-root: prints no root" "" "$out"
  expect "non-root: marker names the reason" "1" \
    "$(grep -c 'not-root' "$AW_DEGRADATIONS_DIR/$SHARED_ROOT_MARKER_NAME" 2>/dev/null)"
  expect "non-root: marker says what the user sees" "1" \
    "$(grep -c 'Unsupported' "$AW_DEGRADATIONS_DIR/$SHARED_ROOT_MARKER_NAME" 2>/dev/null)"
  rm -f "$AW_DEGRADATIONS_DIR/$SHARED_ROOT_MARKER_NAME"
fi

# ---- real mounts, isolated -----------------------------------------------------
if ! unshare -Urm true 2>/dev/null; then
  echo "SKIP - unprivileged user namespaces are unavailable here: the shared-mount," \
       "repeat-boot and propagation tests did NOT run" >&2
  skipped=1
else
  NS_OUT="$TMP/ns.out"
  # Everything below runs as "root" inside one private user+mount namespace.
  unshare -Urm bash -s > "$NS_OUT" 2>&1 <<NSEOF
set -uo pipefail
source "$LIB"
T="$TMP/ns"
mkdir -p "\$T"
export AW_DEGRADATIONS_DIR="\$T/degr" HOME="\$T/home"
mkdir -p "\$HOME"
count() { grep -c " \$1 " /proc/self/mountinfo || true; }
say() { printf '%s=%s\n' "\$1" "\$2"; }

# The namespace root must start non-shared for the experiment to mean anything.
mount --make-rprivate / 2>/dev/null || true

R="\$T/ws/.aw-workspace/mounts"

# 1. prepare once: shared, and the probe (a real mount+umount beneath it) passes.
shared_root_prepare "\$R" 2>"\$T/e1"; say prepare1_rc \$?
say state1 "\$(shared_root_state "\$R")"
shared_root_probe "\$R" 2>"\$T/e2"; say probe_rc \$?
say probe_leftovers "\$(ls -A "\$R" | wc -l | tr -d ' ')"

# 2. REPEAT BOOTS: the same namespace, prepared again and again. No stacked binds.
n1="\$(count "\$R")"
for _ in 1 2 3; do shared_root_prepare "\$R" 2>/dev/null || say repeat_failed 1; done
say mount_entries_after_1 "\$n1"
say mount_entries_after_4 "\$(count "\$R")"
say state_after_repeat "\$(shared_root_state "\$R")"

# 3. PROPAGATION TO A RUNNING CONSUMER. A consumer namespace is started FIRST
# (a slave of this one, the way a consumer's ro,rslave bind behaves), THEN a
# filesystem is mounted beneath the root and a file written. The consumer must
# see it without having been restarted. Same flow against an UNPREPARED root is
# the negative control, so a pass here cannot be vacuous.
consumer() {  # consumer <root> <flagdir> -> prints what the running consumer saw
  local root="\$1" flag="\$2"
  unshare -m --propagation slave bash -c '
    for _ in \$(seq 1 100); do [ -e "'"\$flag"'/go" ] && break; sleep 0.1; done
    cat "'"\$root"'/m/hello" 2>/dev/null || echo NOT-VISIBLE
  ' > "\$flag/saw" &
  CPID=\$!    # global on purpose: \$(consumer ...) would hide the child from wait
}
publish() {  # publish <root> <flagdir>: what a mounter container does
  local root="\$1" flag="\$2"
  mkdir -p "\$root/m"
  mount -t tmpfs -o size=64k mounted "\$root/m"
  echo remote-bytes > "\$root/m/hello"
  touch "\$flag/go"
}

F1="\$T/f1"; mkdir -p "\$F1"
consumer "\$R" "\$F1"; sleep 0.3
publish "\$R" "\$F1"; wait "\$CPID"
say consumer_sees_prepared "\$(cat "\$F1/saw")"
umount "\$R/m"

U="\$T/ws2/.aw-workspace/mounts"; mkdir -p "\$U"     # never prepared: private/plain
F2="\$T/f2"; mkdir -p "\$F2"
consumer "\$U" "\$F2"; sleep 0.3
publish "\$U" "\$F2"; wait "\$CPID"
say consumer_sees_unprepared "\$(cat "\$F2/saw")"
umount "\$U/m"

# 4. A root that is a mount but PRIVATE is re-shared, not re-bound.
P="\$T/ws3/.aw-workspace/mounts"; mkdir -p "\$P"; mount --bind "\$P" "\$P"; mount --make-private "\$P"
say private_before "\$(shared_root_state "\$P")"
n="\$(count "\$P")"
shared_root_prepare "\$P" 2>/dev/null; say private_prepare_rc \$?
say private_after "\$(shared_root_state "\$P")"
say private_entries_unchanged "\$([ "\$n" = "\$(count "\$P")" ] && echo yes || echo no)"

# 5. sync_marker end to end: usable root => prints it, marker cleared.
mkdir -p "\$AW_DEGRADATIONS_DIR"; echo stale > "\$AW_DEGRADATIONS_DIR/shared-mount-root"
got="\$(shared_root_sync_marker "\$T/ws4" "kvm,fuse")"
say sync_ok_root "\${got#\$T/}"
say sync_ok_marker_cleared "\$([ -e "\$AW_DEGRADATIONS_DIR/shared-mount-root" ] && echo no || echo yes)"

# 6. UNAVAILABLE: mount refused (stub). Clear named failure, workspace-safe rc,
# no root advertised; then recovery CLEARS the same marker.
mkdir -p "\$T/stub"
printf '#!/bin/sh\nexit 1\n' > "\$T/stub/mount"; chmod +x "\$T/stub/mount"
got="\$(PATH="\$T/stub:\$PATH" shared_root_sync_marker "\$T/ws5" "fuse")"; say refused_rc \$?
say refused_root "\${got:-empty}"
say refused_marker "\$(cat "\$AW_DEGRADATIONS_DIR/shared-mount-root" 2>/dev/null)"
got="\$(shared_root_sync_marker "\$T/ws5" "fuse")"
say recovered_root "\${got#\$T/}"
say recovered_marker_cleared "\$([ -e "\$AW_DEGRADATIONS_DIR/shared-mount-root" ] && echo no || echo yes)"

# 7. A root that is shared but beneath which mounting is refused fails the probe
# (the flag alone is not proof).
Q="\$T/ws6/.aw-workspace/mounts"; shared_root_prepare "\$Q" 2>/dev/null
PATH="\$T/stub:\$PATH" shared_root_probe "\$Q" 2>"\$T/e7"; say probe_refused_rc \$?
say probe_refused_reason "\$(cut -d: -f1 "\$T/e7")"
say probe_refused_leftovers "\$(ls -A "\$Q" | wc -l | tr -d ' ')"
NSEOF
  ns_rc=$?
  get() { sed -n "s/^$1=//p" "$NS_OUT" | head -n1; }
  expect "namespace script ran to the end" "0" "$ns_rc"
  expect "prepare returns 0"                         "0" "$(get prepare1_rc)"
  expect "prepared root is a shared mount"           "shared" "$(get state1)"
  expect "probe (mount+umount beneath root) passes"  "0" "$(get probe_rc)"
  expect "probe leaves nothing behind"               "0" "$(get probe_leftovers)"
  expect "repeat boot: no stacked bind (1 entry)"    "1" "$(get mount_entries_after_1)"
  expect "repeat boot: still 1 entry after 3 more"   "1" "$(get mount_entries_after_4)"
  expect "repeat boot: still shared"                 "shared" "$(get state_after_repeat)"
  expect "running consumer sees a later mount (propagation)" "remote-bytes" "$(get consumer_sees_prepared)"
  expect "negative control: unprepared root does NOT propagate" "NOT-VISIBLE" "$(get consumer_sees_unprepared)"
  expect "private mount before"                      "private" "$(get private_before)"
  expect "private mount re-shared"                   "0" "$(get private_prepare_rc)"
  expect "private mount is shared after"             "shared" "$(get private_after)"
  expect "private mount: no extra bind"              "yes" "$(get private_entries_unchanged)"
  expect "sync: usable root advertised"              "ws4/.aw-workspace/mounts" "$(get sync_ok_root)"
  expect "sync: marker cleared when usable"          "yes" "$(get sync_ok_marker_cleared)"
  expect "refused mount: caller is not failed"       "0" "$(get refused_rc)"
  expect "refused mount: no root advertised"         "empty" "$(get refused_root)"
  case "$(get refused_marker)" in
    *"shared mount root unavailable: bind-failed"*"Unsupported"*) r=named ;; *) r="$(get refused_marker)" ;;
  esac
  expect "refused mount: marker names the failure"   "named" "$r"
  expect "recovery: root advertised again"           "ws5/.aw-workspace/mounts" "$(get recovered_root)"
  expect "recovery: same marker cleared"             "yes" "$(get recovered_marker_cleared)"
  expect "probe refuses when mount is refused"       "1" "$(get probe_refused_rc)"
  expect "probe refusal is named"                    "probe-mount-refused" "$(get probe_refused_reason)"
  expect "probe refusal leaves nothing behind"       "0" "$(get probe_refused_leftovers)"
  if [ "$fail" != "0" ]; then echo "--- namespace output ---" >&2; cat "$NS_OUT" >&2; fi
fi

[ "$skipped" = "1" ] && echo "NOTE: namespace tests skipped (see SKIP above)" >&2
exit "$fail"
