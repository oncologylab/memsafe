# memsafe

A memory-safe job queue for a shared Linux server. No root needed.

`memsafe run 40 my_job -- python train.py` waits until 40 GB fits the host's budget, then runs the command in its
own cgroup capped at 40 GB. A job that grows past its cap is killed by the kernel on its own; the server and the
other jobs keep running.

It is for single servers without a cluster scheduler (Slurm, HTCondor), where several people or pipelines share the
memory, and an out-of-memory event otherwise freezes the whole machine.

## What it does

1. **Admission queue (first in, first out).** A job starts only when
   - every job queued before it has started,
   - reserved GB + its GB <= the budget,
   - available memory, minus memory that running jobs have reserved but not yet used, minus a host reserve, >= its GB,
   - memory pressure is low (PSI `full avg60` below a threshold).
2. **Hard cap per job.** Each job runs in a systemd user scope with `MemoryMax=GB` and no swap. An overrun kills
   that job only.
3. **Hard cap for all jobs together.** All scopes sit in `memsafe.slice` with `MemoryMax=budget`, so jobs that
   underestimate their need still cannot take the host down.
4. **Verified out-of-memory result and retry.** The result comes from systemd (`Result=oom-kill`), not from guessing
   exit code 137. With `--retry-gb G2`, a job killed at its cap is queued again once at G2 GB.
5. **Records.** `memsafe log` lists every finished job with its result, exit code, peak memory and waiting time.

## Requirements

- Linux with cgroup v2 and systemd >= 244 (Ubuntu >= 21.10, Debian >= 11, RHEL / Rocky >= 9, Fedora >= 31).
- A systemd user session with the memory controller delegated (default on these systems).
- Kernel pressure stall information (PSI, kernel >= 4.20; on by default in most distributions).
- `loginctl enable-linger <user>` (needs an admin once) so queued jobs survive logout.

`memsafe doctor` checks all of these and says what to fix.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/oncologylab/memsafe/main/install.sh | bash
```

This puts the `memsafe` script in `~/.local/bin` and runs `memsafe doctor`.
Options: `bash -s -- --version v1.1.1` (a given release), `--prefix /path/bin` (another folder).

Other ways:

```bash
# conda / mamba (once the conda-forge package is published)
mamba install -c conda-forge memsafe

# from a checkout
git clone https://github.com/oncologylab/memsafe && cd memsafe && ./install.sh --local
```

memsafe is one bash script; copying `bin/memsafe` anywhere on your `PATH` also works.

## Use

```bash
memsafe run 40 align_sample1 -- bowtie2 -p 8 -x hg38 -U s1.fq.gz -S s1.sam
memsafe run --retry-gb 80 40 model_fit -- Rscript fit.R      # rerun once at 80 GB if killed at 40 GB
memsafe status                                               # budget, running and queued jobs, host memory
memsafe log 20                                               # last 20 finished jobs
```

Choose GB from a measured peak plus 10-15% (`memsafe log` shows the peak of earlier runs).
`memsafe run` blocks until the job ends and returns its exit code, so it drops into shell loops, Makefiles,
Snakemake / Nextflow rules or `nohup ... &`.

### Run folders

Every job runs in its own folder `~/memsafe/runs/<date-time>_<label>_<pid>/` on the host where it runs, so scratch files
never scatter over the home folder:

| File | Content |
|---|---|
| `cmd.txt` | the command, shell-quoted, with the folder it started in |
| `run.log` | a copy of the job's stdout and stderr (first 100 MB of each; the caller still gets the full streams) |
| `meta.tsv` | label, host, launch folder, queue / start / end time, cap, result, exit code, peak GB, attempts |
| `tmp/` | `TMPDIR` for the job |

The command starts inside its run folder and sees `MEMSAFE_RUN_DIR`; give files outside it as absolute paths.
`--cwd DIR` starts the command in `DIR` instead (log, record and `tmp/` stay in the run folder).

```bash
memsafe run 8 sort_bed -- sort -k1,1 -k2,2n /data/peaks.bed -o /data/peaks.sorted.bed
memsafe run --cwd /data/project 8 make_report -- make report   # a job that needs its project folder
memsafe runs 20                                              # last 20 run folders: result, peak, size
memsafe clean 14                                             # list finished run folders older than 14 days
memsafe clean 14 --yes                                       # delete them (only folders memsafe made)
```

Stop a job with `kill <pid of its memsafe run>` (a queued job leaves the queue at once) or
`systemctl --user stop <scope>` (the scope name is shown by `memsafe status`).

## Configuration

Settings come from environment variables or `KEY=value` lines in `$MEMSAFE_DIR/config`
(default `~/.memsafe/<short hostname>/config`):

| Key | Default | Meaning |
|---|---|---|
| `BUDGET_GB` | larger of 85% of RAM - 16 GB and 70% of RAM | total GB for all memsafe jobs (also the slice's hard cap) |
| `HOST_RESERVE_GB` | RAM / 6, within 2-24 GB | GB always left free for the host and interactive work |
| `PSI_FULL_MAX` | 5 | start no job while memory PSI `full avg60` >= this % |
| `POLL_S` | 30 | seconds between admission checks |
| `MEMSAFE_SLICE` | `memsafe.slice` | slice name |
| `EXTRA_LEDGER` | none | `pid:label:gb` file of another wrapper whose live jobs also count as reserved |
| `RUNS` | `~/memsafe/runs` | parent folder of the per-job run folders |
| `LOG_MAX_MB` | 100 | MB of each of stdout / stderr copied into `run.log` |

Environment variables `MEMSAFE_BUDGET_GB`, `MEMSAFE_HOST_RESERVE_GB`, `MEMSAFE_PSI_FULL_MAX`, `MEMSAFE_POLL`,
`MEMSAFE_RUNS` and `MEMSAFE_LOG_MAX_MB` override the config file. Run `memsafe setup` after changing the budget.

The queue is per user and per host: it controls the jobs started through memsafe by one account. On a server
shared by several accounts, each account's budget should leave room for the others, and
`contrib/host_memory_hardening.sh` (below) protects the host from everything else.

## Host protection (optional, needs root)

`contrib/host_memory_hardening.sh` covers processes that were not started through memsafe:

- earlyoom kills the largest process before the kernel thrashes (prefers python / R, never sshd or systemd);
- all login users together are capped at RAM - 24 GB, so ssh and system services stay usable;
- adds SysRq `f` (manual out-of-memory kill from the console).

```bash
sudo bash contrib/host_memory_hardening.sh plan     # show the changes (read only)
sudo bash contrib/host_memory_hardening.sh apply
sudo bash contrib/host_memory_hardening.sh revert
```

## Limits

- Memory only. CPU and GPU are not scheduled; set thread counts in the jobs.
- One host. For several machines use a cluster scheduler.
- Strict first in, first out: a small job waits behind a large queued one.

## Tests

```bash
bash tests/run_tests.sh    # needs a host where 'memsafe doctor' passes; uses ~2 GB for a few seconds
```

The tests use their own slice and state folder and never touch a running memsafe queue.

## Licence

MIT, see [LICENSE](LICENSE).
