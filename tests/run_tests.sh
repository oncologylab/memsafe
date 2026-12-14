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
# ---- 1.2.0 ----
started() { grep -P "\t$1\t" "$MEMSAFE_DIR/jobs.tsv" | tail -1 | cut -f1 | xargs -I{} date -d {} +%s; }
ended()   { grep -P "\t$1\t" "$MEMSAFE_DIR/jobs.tsv" | tail -1 | cut -f2 | xargs -I{} date -d {} +%s; }
out=$(MEMSAFE_CPU_BUDGET=4 "$MS" run --threads 3 1 t_thr -- bash -c 'echo "$MEMSAFE_THREADS"')
check "--threads N: job sees MEMSAFE_THREADS" '[ "$out" = 3 ]'
MEMSAFE_CPU_BUDGET=4 "$MS" run --threads 5 1 t_thr_big -- true 2>/dev/null; rc=$?
check "--threads above the CPU budget is refused" '[ $rc -eq 2 ]'
MEMSAFE_CPU_BUDGET=4 "$MS" run --threads 3 1 t_cA -- sleep 3 & pa=$!
sleep 1.5
MEMSAFE_CPU_BUDGET=4 "$MS" run --threads 2 1 t_cB -- true; wait $pa
check "thread reservations: second job waits for CPU budget" '[ "$(started t_cB)" -ge "$(ended t_cA)" ]'
"$MS" run 1 t_c0 -- true
check "jobs without --threads ignore the CPU budget" '[ "$(last_result)" = success ]'

# queue visibility: position, waiting time and the reason are shown
"$MS" run 2 t_vA -- sleep 4 & pa=$!
sleep 1.5
"$MS" run 2 t_vB -- true & pb=$!
sleep 2.5
st=$("$MS" status)
wait $pa $pb
check "status shows queue position, wait and reason" 'echo "$st" | grep -q "t_vB  wants 2 GB  (pid [0-9]*)  #1 in queue default, waiting [0-9]*s; budget: reserved 2+2 > 3 GB"'
check "status keeps the 1.1 reserved line" 'echo "$st" | grep -q "; reserved 2 GB (+ 0 GB in EXTRA_LEDGER)"'

# named queues: a blocked head in queue default does not block queue q2
"$MS" run 2 t_qA -- sleep 4 & pa=$!
sleep 1.2
"$MS" run 2 t_qB -- true & pb=$!
sleep 1.2
"$MS" run --queue q2 1 t_qC -- true; wait $pa $pb
check "--queue: job of another queue passes a blocked head" '[ "$(started t_qC)" -lt "$(ended t_qA)" ] && [ "$(started t_qB)" -ge "$(ended t_qA)" ]'

# priority: a later high-priority job starts before an earlier priority-0 job
"$MS" run 2 t_pA -- sleep 4 & pa=$!
sleep 1.2
"$MS" run 2 t_pB -- sleep 1 & pb=$!
sleep 1.2
"$MS" run --priority 5 2 t_pC -- sleep 1 & pc=$!
wait $pa $pb $pc
check "--priority: higher priority starts first" '[ "$(started t_pC)" -lt "$(started t_pB)" ]'

out=$("$MS" suggest 't_retry*')
check "suggest: cap from peaks, larger after OOMs" 'echo "$out" | grep -q "suggested: memsafe run --retry-gb [0-9]* [2-9] LABEL"'
"$MS" suggest no_such_label >/dev/null; rc=$?
check "suggest: unknown label exits non-zero" '[ $rc -ne 0 ]'

mh() { echo 'cat /sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)/memory.high'; }
out=$("$MS" run --soft 50 1 t_soft -- bash -c "$(mh)"); out0=$("$MS" run 1 t_soft0 -- bash -c "$(mh)")
check "--soft 50 sets memory.high to half the cap; default none" '[ "$out" = 536870912 ] && [ "$out0" = max ]'

# wait + finish hook
"$MS" run --on-finish 'echo "$MEMSAFE_RESULT $MEMSAFE_RC $MEMSAFE_LABEL" > hook_out.txt' 1 t_wA -- sleep 2 & pa=$!
sleep 0.7
"$MS" wait t_wA >/dev/null; rc=$?; rd=$(lastrun t_wA); wait $pa
check "wait blocks until the run (and its hook) finished" '[ $rc -eq 0 ] && [ "$(cat "$rd/hook_out.txt")" = "success 0 t_wA" ] && grep -q $'"'"'^finished\t'"'"' "$rd/meta.tsv"'
"$MS" wait t_rc2 >/dev/null; rc=$?
check "wait returns the exit code of a failed run" '[ $rc -eq 5 ]'
"$MS" run 1 t_wlong -- sleep 4 & pa=$!
sleep 0.7
"$MS" wait --timeout 1 t_wlong 2>/dev/null; rc=$?; wait $pa
check "wait --timeout gives 124" '[ $rc -eq 124 ]'

# dependencies
"$MS" run 1 t_dA -- sleep 2 & pa=$!
sleep 0.7
"$MS" run --after t_dA 1 t_dB -- true; rc=$?; wait $pa
check "--after: starts only after the run ended" '[ $rc -eq 0 ] && [ "$(started t_dB)" -ge "$(ended t_dA)" ]'
"$MS" run --after-ok t_rc2 1 t_dC -- true 2>/dev/null; rc=$?; rd=$(lastrun t_dC)
check "--after-ok on a failed run: not started, dependency-failed" '[ $rc -eq 2 ] && grep -q $'"'"'^result\tdependency-failed'"'"' "$rd/meta.tsv" && ! grep -qP "\tt_dC\t" "$MEMSAFE_DIR/jobs.tsv"'

out=$("$MS" status --hosts localhost)
check "status --hosts: one block per host" 'echo "$out" | grep -q "^== localhost ==" && echo "$out" | grep -q "budget 3 GB"'

# gc moves (never deletes) and records every move
export MEMSAFE_LEGACY=$MEMSAFE_DIR/legacy
old=$(lastrun t_cwd); touch -d '30 days ago' "$old"
x=$(mktemp -d "$MEMSAFE_DIR/scratchXXXX"); echo hi > "$x/f.txt"
dryout=$("$MS" gc 14 "$x"); echo "$dryout" | grep -q "would move ${old%/}"; dry=$?
"$MS" gc 14 --yes --owner tester "$x" >/dev/null
check "gc: dry run lists; --yes moves run folder + path, MOVED.tsv lines" '[ $dry -eq 0 ] && [ ! -d "$old" ] && [ ! -d "$x" ] && [ -f "$MEMSAFE_LEGACY/$(basename "$x")/f.txt" ] && [ "$(grep -c "tester" "$MEMSAFE_LEGACY/MOVED.tsv")" -eq 1 ] && grep -q "memsafe run t_cwd" "$MEMSAFE_LEGACY/MOVED.tsv"'
"$MS" gc --yes "$HOME" >/dev/null 2>&1; rc=$?
check "gc refuses to move HOME" '[ $rc -eq 2 ] && [ -d "$HOME" ]'
check "side files are cleaned after jobs end" '[ -z "$(ls -A "$MEMSAFE_DIR/info")" ]'

echo "passed $pass, failed $fail"; [ "$fail" -eq 0 ]
