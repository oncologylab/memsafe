# Changelog

## 1.1.1 (2026-12-11)

- Labels no longer end in a stray `_` in run folder and scope names (`echo` added a newline that was sanitised to `_`).

## 1.1.0 (2026-12-11)

- Run folders: every `memsafe run` job runs in its own folder `RUNS/<date-time>_<label>_<pid>/` (default
  `~/memsafe/runs`) with `cmd.txt`, `run.log` (copy of stdout + stderr, first `LOG_MAX_MB` = 100 MB of each),
  `meta.tsv` (times, cap, result, exit code, peak GB, attempts) and `tmp/` as `TMPDIR`; the job sees `MEMSAFE_RUN_DIR`.
- The command starts inside its run folder, so scratch files no longer scatter over the host. `--cwd DIR` starts it in
  `DIR` instead. **Behaviour change:** commands that used relative paths from the launch folder need absolute paths or
  `--cwd "$PWD"`.
- New `memsafe runs [N]` (recent run folders with result, peak and size) and `memsafe clean [DAYS] [--yes]` (deletes
  finished run folders older than DAYS, default 14; only folders memsafe made; lists them without `--yes`).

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
