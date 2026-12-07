# Changelog

## 1.0.0 (2026-12-07)

First public release of the tool used on the lab's servers since 2026-11-06.

- `memsafe version`, `memsafe help` and `memsafe doctor` (checks cgroup v2, systemd user session, memory
  delegation, PSI, linger).
- A queued job stopped with TERM / INT leaves the queue at once (before: only after the current poll interval).
- The reservations of an older wrapper are counted only when `EXTRA_LEDGER` names its file (before: always read
  `~/.memsafe/ledger`).
- `--retry-gb` and LABEL are validated.
- `contrib/host_memory_hardening.sh`: the user who gets kernel-log access defaults to the user running sudo.
