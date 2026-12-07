# Changelog

## 1.0.2 (2026-12-07)

- Out-of-memory kills are also recognised on systemd < 250 (Ubuntu 22.04, Debian 11, RHEL 9), which do not report
  `Result=oom-kill` for scopes: memsafe reads the kernel's `oom_kill` count of the job's cgroup. Before, such kills
  were logged as `exit-code` and `--retry-gb` did not rerun them.

## 1.0.1 (2026-12-07)

- Default budget and host reserve scale with RAM, so memsafe runs on small machines: reserve = RAM / 6 within
  2-24 GB, budget = the larger of 85% of RAM - 16 GB and 70% of RAM. Hosts with >= 144 GB keep the 1.0.0 values;
  on smaller hosts 1.0.0 gave too small or negative budgets (-4 GB on a 15 GB machine).

## 1.0.0 (2026-12-07)

First public release of the tool used on the lab's servers since 2026-11-06.

- `memsafe version`, `memsafe help` and `memsafe doctor` (checks cgroup v2, systemd user session, memory
  delegation, PSI, linger).
- A queued job stopped with TERM / INT leaves the queue at once (before: only after the current poll interval).
- The reservations of an older wrapper are counted only when `EXTRA_LEDGER` names its file (before: always read
  `~/.memsafe/ledger`).
- `--retry-gb` and LABEL are validated.
- `contrib/host_memory_hardening.sh`: the user who gets kernel-log access defaults to the user running sudo.
