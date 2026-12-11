#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables are read inside check() via eval
# memsafe integration tests. Need a host where 'memsafe doctor' passes; use a separate slice + state folder,
# so they never touch a real memsafe queue. Uses about 2 GB of RAM for a few seconds.
#   bash tests/run_tests.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd); MS=$here/bin/memsafe
export MEMSAFE_DIR MEMSAFE_RUNS; MEMSAFE_DIR=$(mktemp -d); MEMSAFE_RUNS=$MEMSAFE_DIR/runs
export MEMSAFE_SLICE=memsafe-test-$$.slice MEMSAFE_BUDGET_GB=3 MEMSAFE_HOST_RESERVE_GB=0 MEMSAFE_POLL=1 MEMSAFE_PSI_FULL_MAX=101
cleanup() { rm -rf "$MEMSAFE_DIR"; rm -f "$HOME/.config/systemd/user/$MEMSAFE_SLICE"; systemctl --user daemon-reload 2>/dev/null; }
trap cleanup EXIT
pass=0; fail=0
check() { if eval "$2"; then echo "ok    $1"; pass=$((pass+1)); else echo "FAIL  $1"; fail=$((fail+1)); fi; }
alloc() { echo "python3 -c \"b = b'x' * int($1 * 2**30); import time; time.sleep(0.2)\""; }
last_result() { tail -1 "$MEMSAFE_DIR/jobs.tsv" | cut -f5; }

"$MS" version | grep -q '^memsafe [0-9]' ; check "version prints" '[ $? -eq 0 ]'
"$MS" doctor >/dev/null; check "doctor passes" '[ $? -eq 0 ]'

"$MS" run 1 t_ok -- true; rc=$?
check "plain job succeeds" '[ $rc -eq 0 ] && [ "$(last_result)" = success ]'

"$MS" run 1 t_rc -- bash -c 'exit 3'; rc=$?
check "exit code passed through" '[ $rc -eq 3 ] && [ "$(last_result)" = exit-code ]'

"$MS" run 1 t_oom -- bash -c "$(alloc 1.5)" 2>/dev/null; rc=$?
check "job over its cap is OOM-killed (verified)" '[ $rc -ne 0 ] && [ "$(last_result)" = oom-kill ]'

"$MS" run --retry-gb 2 1 t_retry -- bash -c "$(alloc 1.5)" 2>/dev/null; rc=$?
check "--retry-gb reruns at the larger cap" '[ $rc -eq 0 ] && [ "$(tail -2 "$MEMSAFE_DIR/jobs.tsv" | cut -f4,5 | tr "\t\n" ":,")" = "1:oom-kill,2:success," ]'

"$MS" run 4 t_big -- true 2>/dev/null; rc=$?
check "request above the budget is refused" '[ $rc -eq 2 ]'

# FIFO + budget: A holds 2 of 3 GB for 4 s; B (2 GB) must wait until A ends
"$MS" run 2 t_A -- sleep 4 & pa=$!
sleep 1.5
"$MS" run 2 t_B -- true; wait $pa
a_end=$(grep -P '\tt_A\t' "$MEMSAFE_DIR/jobs.tsv" | cut -f2); b_start=$(grep -P '\tt_B\t' "$MEMSAFE_DIR/jobs.tsv" | cut -f1)
check "second job waits for budget (FIFO)" '[ "$(date -d "$b_start" +%s)" -ge "$(date -d "$a_end" +%s)" ]'

# a queued job stopped with TERM leaves the queue at once
"$MS" run 2 t_hold -- sleep 4 & ph=$!
sleep 1.5
MEMSAFE_POLL=30 "$MS" run 2 t_queued -- true & pq=$!
sleep 1.5
grep -q t_queued "$MEMSAFE_DIR/queue"; inq=$?
t0=$(date +%s.%N); kill -TERM $pq; wait $pq 2>/dev/null; t1=$(date +%s.%N)
check "TERM while queued: exits within 2 s and leaves the queue" \
  '[ $inq -eq 0 ] && ! grep -q t_queued "$MEMSAFE_DIR/queue" && awk -v a=$t0 -v b=$t1 "BEGIN{exit !(b-a < 2)}"'
wait $ph

"$MS" status | grep -q "budget 3 GB"; check "status shows the budget" '[ $? -eq 0 ]'

# run folders (1.1.0): the job starts in its own folder with TMPDIR inside it; output is copied into run.log
lastrun() { ls -1d "$MEMSAFE_RUNS"/*_"$1"_*/ 2>/dev/null | tail -1; }
out=$("$MS" run 1 t_dir -- bash -c 'pwd; echo "$TMPDIR"; echo err >&2; touch stray.txt' 2>/dev/null); rd=$(lastrun t_dir)
check "job starts in its run folder; stray files land there" '[ -n "$rd" ] && [ "$(echo "$out" | head -1)/" = "$rd" ] && [ -f "$rd/stray.txt" ]'
check "TMPDIR is the run folder tmp/" '[ "$(echo "$out" | sed -n 2p)" = "${rd}tmp" ]'
check "run.log has stdout and stderr; meta.tsv has result and peak" 'grep -q err "$rd/run.log" && grep -q "^${rd%/}$" "$rd/run.log" && grep -q $'"'"'^result\tsuccess'"'"' "$rd/meta.tsv" && grep -q $'"'"'^peak_gb\t'"'"' "$rd/meta.tsv"'
check "cmd.txt records the command" 'grep -q "stray.txt" "$rd/cmd.txt" && grep -q "^cd " "$rd/cmd.txt"'
here2=$(mktemp -d); "$MS" run --cwd "$here2" 1 t_cwd -- bash -c 'pwd > where.txt'; rd=$(lastrun t_cwd)
check "--cwd DIR starts the job in DIR, run folder still made" '[ "$(cat "$here2/where.txt")" = "$here2" ] && [ -f "$rd/meta.tsv" ]'
rm -rf "$here2"
"$MS" run --cwd /nonexistent 1 t_badcwd -- true 2>/dev/null; rc=$?
check "--cwd to a missing folder is refused" '[ $rc -eq 2 ]'
"$MS" run 1 t_rc2 -- bash -c 'exit 5' 2>/dev/null; rc=$?; rd=$(lastrun t_rc2)
check "exit code passed through with logging" '[ $rc -eq 5 ] && grep -q $'"'"'^rc\t5'"'"' "$rd/meta.tsv"'
n=$(MEMSAFE_LOG_MAX_MB=1 "$MS" run 1 t_big_out -- bash -c 'head -c 3000000 /dev/zero' | wc -c); rd=$(lastrun t_big_out)
check "stdout passes through in full; run.log copy capped" '[ "$n" -eq 3000000 ] && [ "$(stat -c %s "$rd/run.log")" -le 1048576 ]'
"$MS" run --retry-gb 2 1 t_retry2 -- bash -c "$(alloc 1.5)" 2>/dev/null; rd=$(lastrun t_retry2)
check "retry keeps one run folder with both attempts" '[ "$(grep -c "^attempt" "$rd/meta.tsv")" -eq 2 ] && [ "$(awk -F"\t" "\$1==\"result\"{r=\$2} END{print r}" "$rd/meta.tsv")" = success ]'
"$MS" runs 50 | grep -q t_dir; check "runs lists run folders" '[ $? -eq 0 ]'
check "run folder name has no stray underscore" 'ls -1d "$MEMSAFE_RUNS"/*_t_cwd_[0-9]*/ >/dev/null 2>&1 && ! ls -1d "$MEMSAFE_RUNS"/*_t_cwd__*/ >/dev/null 2>&1'
old=$(lastrun t_dir); touch -d '30 days ago' "$old"; mkdir -p "$MEMSAFE_RUNS/not_ours"; touch -d '30 days ago' "$MEMSAFE_RUNS/not_ours"
"$MS" clean 14 | grep -q "would remove ${old%/}"; dry=$?
"$MS" clean 14 --yes >/dev/null
check "clean: dry run lists, --yes removes only old memsafe folders" '[ $dry -eq 0 ] && [ ! -d "$old" ] && [ -d "$MEMSAFE_RUNS/not_ours" ] && [ -n "$(lastrun t_cwd)" ]'
echo "passed $pass, failed $fail"; [ "$fail" -eq 0 ]
