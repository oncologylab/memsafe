#!/usr/bin/env bash
# Host-level memory protection for a shared Ubuntu / Debian compute server (tested on Ubuntu 24.04). Needs root.
# Optional companion of memsafe (https://github.com/oncologylab/memsafe): protects the host from processes not started via memsafe.
#
#   sudo bash host_memory_hardening.sh diagnose     read-only: what happened at the last crash, current settings
#   sudo bash host_memory_hardening.sh plan         read-only: print the changes 'apply' would make
#   sudo bash host_memory_hardening.sh apply        make the changes (idempotent)
#   MEMSAFE_USER=<login> selects the user who gets kernel-log access (default: the user running sudo)
#   sudo bash host_memory_hardening.sh revert       undo them
#
# What 'apply' does (covers every process, including ones not started through memsafe):
#   1. earlyoom: when MemAvailable drops below 4% of RAM (SIGTERM) / 2% (SIGKILL), kill the largest process, preferring
#      python/R and never sshd/systemd/journald. The kernel OOM killer only acts after reclaim has fully failed; on a large
#      box with swap that can mean many minutes of thrashing in which ssh and the desktop are unusable - the "crash".
#   2. user.slice cap: all login users' processes together get MemoryMax = RAM - 24 GB (MemoryHigh = RAM - 32 GB, which
#      throttles and reclaims before the hard cap). The 24 GB stays for the kernel, sshd, journald and system services,
#      so the server stays reachable even if user jobs misbehave. Persistent drop-in, applied live.
#   3. Lets MEMSAFE_USER read the kernel log (systemd-journal group) so OOM events can be diagnosed without root.
#   4. SysRq 'f' (manual OOM kill from the console: Alt+SysRq+F) enabled in addition to the current mask, so a stuck box
#      can be recovered without a hard reset.
# Not changed: vm.overcommit_memory (strict accounting breaks numpy / multiprocessing / R forks that reserve address space),
# swap size, kernel.panic.
set -euo pipefail
MODE=${1:-plan}
USER_NAME=${MEMSAFE_USER:-${SUDO_USER:-}}
TOTAL_GB=$(awk '/MemTotal/ {print int($2/1048576)}' /proc/meminfo)
SYS_RESERVE_GB=${SYS_RESERVE_GB:-24}
MAX_GB=$(( TOTAL_GB - SYS_RESERVE_GB )); HIGH_GB=$(( TOTAL_GB - SYS_RESERVE_GB - 8 ))
# no quotes: systemd splits $EARLYOOM_ARGS on whitespace and does not strip quotes (regexes contain no spaces)
EARLYOOM_ARGS="-r 3600 -m 4,2 -s 100,100 --prefer ^(python[0-9.]*|R|Rscript|java)\$ --avoid ^(sshd|systemd|systemd-.*|journald|dbus-daemon|Xorg|gdm.*|gnome-shell|earlyoom)\$"
SYSRQ_NOW=$(cat /proc/sys/kernel/sysrq); SYSRQ_NEW=$(( SYSRQ_NOW | 64 ))
DROPIN=/etc/systemd/system/user.slice.d/50-memory-guard.conf
SYSCTL=/etc/sysctl.d/60-memory-guard-sysrq.conf

need_root() { [ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }; }

case "$MODE" in
diagnose)
  need_root
  echo "== boots"; journalctl --list-boots --no-pager | tail -4
  echo "== previous boot: kernel OOM / hung-task / panic lines"
  journalctl -k -b -1 --no-pager | grep -Ei 'out of memory|oom-kill|oom_reaper|killed process|invoked oom|blocked for more than|hung_task|panic|watchdog|soft lockup' | tail -40 || echo "(none)"
  echo "== previous boot: last 15 kernel lines (how it ended)"; journalctl -k -b -1 --no-pager | tail -15
  echo "== settings"; sysctl vm.overcommit_memory vm.swappiness vm.min_free_kbytes kernel.panic kernel.sysrq
  systemctl is-active earlyoom systemd-oomd 2>/dev/null || true
  systemctl show user.slice -p MemoryMax -p MemoryHigh
  free -g; cat /proc/pressure/memory
  ;;
plan|apply)
  echo "RAM ${TOTAL_GB} GB -> user.slice MemoryHigh=${HIGH_GB}G MemoryMax=${MAX_GB}G (system keeps ${SYS_RESERVE_GB} GB)"
  echo "earlyoom: EARLYOOM_ARGS=\"${EARLYOOM_ARGS}\""
  echo "user ${USER_NAME} -> group systemd-journal (read kernel log)"
  echo "kernel.sysrq ${SYSRQ_NOW} -> ${SYSRQ_NEW} (adds 'f' = manual OOM kill)"
  [ "$MODE" = plan ] && { echo "(plan only; run 'sudo bash $0 apply' to make these changes)"; exit 0; }
  need_root
  apt-get install -y earlyoom
  printf 'EARLYOOM_ARGS="%s"\n' "$EARLYOOM_ARGS" > /etc/default/earlyoom
  systemctl enable --now earlyoom; systemctl restart earlyoom
  mkdir -p "$(dirname "$DROPIN")"
  printf '[Slice]\nMemoryAccounting=yes\nMemoryHigh=%sG\nMemoryMax=%sG\n' "$HIGH_GB" "$MAX_GB" > "$DROPIN"
  systemctl daemon-reload
  systemctl set-property --runtime user.slice MemoryHigh="${HIGH_GB}G" MemoryMax="${MAX_GB}G"
  [ -n "$USER_NAME" ] && usermod -aG systemd-journal "$USER_NAME"
  echo "kernel.sysrq = ${SYSRQ_NEW}" > "$SYSCTL"; sysctl -q -p "$SYSCTL"
  echo "== applied"; systemctl is-active earlyoom; systemctl show user.slice -p MemoryHigh -p MemoryMax; sysctl kernel.sysrq
  echo "(${USER_NAME} must log in again for the journal group to take effect)"
  ;;
revert)
  need_root
  systemctl disable --now earlyoom || true
  rm -f "$DROPIN" "$SYSCTL"; systemctl daemon-reload
  systemctl set-property --runtime user.slice MemoryHigh=infinity MemoryMax=infinity
  [ -n "$USER_NAME" ] && { gpasswd -d "$USER_NAME" systemd-journal || true; }
  echo "reverted (sysrq returns to the distribution default at next boot)"
  ;;
*) sed -n '2,8p' "$0"; exit 2 ;;
esac
