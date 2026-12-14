# memsafe

A memory-safe job queue for a shared Linux server. No root needed.

`memsafe run 40 my_job -- python train.py` waits until 40 GB fits the host's budget, then runs the command in its
own cgroup capped at 40 GB. A job that grows past its cap is killed by the kernel on its own; the server and the
other jobs keep running.

It is for single servers without a cluster scheduler (Slurm, HTCondor), where several people or pipelines share the
memory, and an out-of-memory event otherwise freezes the whole machine.

## What it does

1. **Admission queue (first in, first out).** A job starts only when
   - every job queued before it in its queue has started,
   - reserved GB + its GB <= the budget,
   - available memory, minus memory that running jobs have reserved but not yet used, minus a host reserve, >= its GB,
   - memory pressure is low (PSI `full avg60` below a threshold),
   - for jobs started with `--threads N`: reserved threads + N <= the CPU budget.
2. **Hard cap per job.** Each job runs in a systemd user scope with `MemoryMax=GB` and no swap. An overrun kills
   that job only.
3. **Hard cap for all jobs together.** All scopes sit in `memsafe.slice` with `MemoryMax=budget`, so jobs that
   underestimate their need still cannot take the host down.
4. **Verified out-of-memory result and retry.** The result comes from systemd (`Result=oom-kill`), not from guessing
   exit code 137. With `--retry-gb G2`, a job killed at its cap is queued again once at G2 GB.
5. **Records.** `memsafe log` lists every finished job with its result, exit code, peak memory and waiting time;
   `memsafe suggest LABEL` turns earlier peaks of a label into a cap.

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
Options: `bash -s -- --version v1.2.0` (a given release), `--prefix /path/bin` (another folder).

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

Choose GB from a measured peak plus 10-15% (`memsafe log` shows the peak of earlier runs; `memsafe suggest LABEL`
does the arithmetic).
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

### Threads, queues, priority

```bash
memsafe run --threads 8 40 align_s1 -- bowtie2 -p 8 ...     # also reserve 8 of CPU_BUDGET threads
memsafe run --queue small 4 qc_s1 -- fastqc s1.fq.gz        # own queue: not blocked by a big job waiting in 'default'
memsafe run --priority 10 20 urgent_fix -- Rscript fix.R    # starts before priority-0 jobs of its queue
```

- `--threads N` is a reservation for admission: a job starts only while the threads reserved by running jobs plus N
  fit `CPU_BUDGET` (default: all CPUs). The job sees `MEMSAFE_THREADS=N`; pass it to the tool's own thread option.
  `CPU_CAP=1` also caps the job's CPU time at N CPUs (needs the cpu controller delegated; `memsafe doctor` checks).
  Jobs without `--threads` reserve no threads.
- `--queue NAME`: first in, first out holds within a queue; queues share the memory and CPU budget. A big job waiting
  in one queue does not block small jobs of another, but it can then wait longer.
- `--priority P` (integer, default 0): a higher priority goes before lower-priority jobs that are still waiting in its
  queue; equal priorities stay first in, first out.

### Soft limit, dependencies, finish hooks

```bash
memsafe run --soft 90 40 fit -- Rscript fit.R             # MemoryHigh at 90% of 40 GB: reclaim / throttle before the kill
memsafe run --after align_s1 8 call_s1 -- macs3 ...        # queue only after run 'align_s1' has finished
memsafe run --after-ok align_s1 8 call_s1 -- macs3 ...     # ... and only if it succeeded (else: dependency-failed, exit 2)
memsafe run --on-finish 'echo "$MEMSAFE_LABEL $MEMSAFE_RESULT" >> ~/done.txt' 8 job -- ./job.sh
memsafe wait align_s1 call_s1                              # block until both finished; exit code of the first failure
memsafe wait --timeout 3600 align_s1                       # 124 after one hour
```

A run is named by its folder path, folder name or a unique part of the name (usually the label). A dependency waits
outside the queue, so it holds no budget. The finish hook runs after the job, outside its cgroup, in the run folder,
with `MEMSAFE_RESULT`, `MEMSAFE_RC`, `MEMSAFE_PEAK_GB`, `MEMSAFE_LABEL` and `MEMSAFE_RUN_DIR`; its output goes to
`hook.log` and its exit code to `meta.tsv` (it never changes the job's exit code). `SOFT_PCT` and `ON_FINISH` set
defaults for every job.

### Several hosts, old folders

```bash
memsafe status --hosts server1,server2,node1     # status of each host over ssh (keys only); HOSTS in the config
memsafe gc 14                                     # list finished run folders older than 14 days
memsafe gc 14 --yes --owner "project X" ~/old_scratch   # MOVE them and the given folders into ~/memsafe/legacy
```

`memsafe gc` never deletes: it moves folders into `LEGACY` (default `~/memsafe/legacy`) and writes one line per move
to `LEGACY/MOVED.tsv` (moved_at, host, from, to, size, last change, likely owner). It refuses the home folder, the run
and legacy folders, and any folder that is the working folder of a running process. `memsafe clean` deletes.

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
| `CPU_BUDGET` | all CPUs | threads that `--threads` jobs may reserve together |
| `CPU_CAP` | 0 | 1 = also cap a `--threads` job's CPU time (CPUQuota) |
| `SOFT_PCT` | 0 (off) | default for `--soft` |
| `ON_FINISH` | none | default for `--on-finish` |
| `HOSTS` | none | comma-separated hosts for `status --hosts` |
| `REMOTE_MEMSAFE` | `$HOME/.local/bin/memsafe` | memsafe command on the other hosts |
| `LEGACY` | `~/memsafe/legacy` | target folder of `memsafe gc` |

Environment variables `MEMSAFE_<KEY>` (e.g. `MEMSAFE_BUDGET_GB`, `MEMSAFE_POLL`, `MEMSAFE_CPU_BUDGET`) override the
config file. Run `memsafe setup` after changing the budget.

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

## Upgrading from 1.1

1.2 keeps the 1.1 ledger and queue format: a host can run 1.1 and 1.2 wrappers at the same time on one queue (jobs that
started with the old copy keep running). Extra 1.2 information lives in `STATE/info/`; the old copy ignores it and sees
1.2 jobs as plain jobs. Old jobs count as 0 threads, queue `default`, priority 0. An old wrapper keeps strict first in,
first out over the whole queue, so it may wait behind a job of another queue. `memsafe status` keeps its first two lines
and the `  label  cap ...` lines unchanged, so scripts that read them keep working.

## Limits

- Memory is enforced; CPU is a reservation (enforced only with `CPU_CAP=1`). GPUs are not scheduled.
- One host per queue. `status --hosts` shows several hosts but does not place jobs; for that use a cluster scheduler.
- Within a queue, first in, first out: a small job waits behind a large queued one (use a second queue).
- Priorities and named queues can make a large job wait for a long time; there is no ageing.

## Known issues

- **`memory.peak` includes page cache.** Jobs that read large files show peaks above their heap size; the cap must
  cover it too (the kernel reclaims cache before an OOM kill, so this rarely kills a job, but `suggest` is generous).
- **fastq-dump / fasterq-dump (sra-tools 3.0.x) segfault inside a memory-capped cgroup** on some hosts, at any cap.
  Run the SRA reading step outside memsafe under `ulimit -v` and the aligner inside memsafe.
- **systemd < 250** does not report `Result=oom-kill` for scopes; memsafe reads the cgroup's `oom_kill` count instead
  (1.0.2). A job whose scope is gone before the count is read is reported as `exit-code` (137).
- **Thread pools after fork** (OpenMP / BLAS): a job that forks after starting OpenMP can hang until killed; this is not
  memsafe's doing, but it shows up as a job that never ends. Use spawn-based pools or `OMP_NUM_THREADS=1` in workers.
- **`memsafe status | grep -q`** under `set -o pipefail` can return 141 when grep stops reading before the status is written; 1.2
  writes the status in one piece.
- **Relative paths:** since 1.1 a job starts in its run folder; give absolute paths or `--cwd`.

## Tests

```bash
bash tests/run_tests.sh    # needs a host where 'memsafe doctor' passes; uses ~2 GB for a few seconds
bash tests/compat_test.sh  # 1.1.1 (git tag) and this version on one shared queue
```

The tests use their own slice and state folder and never touch a running memsafe queue.

## Licence

MIT, see [LICENSE](LICENSE).
