#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables are read inside check() via eval
# Mixed versions on one host: a 1.1.1 wrapper (from git tag v1.1.1) and this memsafe share one state folder, as on a host
# where running jobs still use the old copy. Checks the shared budget, the shared FIFO, status of both, and clean state.
#   bash tests/compat_test.sh        (needs the v1.1.1 tag: git fetch --tags)
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd); NEW=$here/bin/memsafe
export MEMSAFE_DIR MEMSAFE_RUNS; MEMSAFE_DIR=$(mktemp -d); MEMSAFE_RUNS=$MEMSAFE_DIR/runs
OLD=$MEMSAFE_DIR/memsafe-1.1.1
git -C "$here" show v1.1.1:bin/memsafe > "$OLD" 2>/dev/null || { echo "skipped: tag v1.1.1 not available (git fetch --tags)"; rm -rf "$MEMSAFE_DIR"; exit 0; }
chmod +x "$OLD"
export MEMSAFE_SLICE=memsafe-test-$$.slice MEMSAFE_BUDGET_GB=3 MEMSAFE_HOST_RESERVE_GB=0 MEMSAFE_POLL=1 MEMSAFE_PSI_FULL_MAX=101
cleanup() { rm -rf "$MEMSAFE_DIR"; rm -f "$HOME/.config/systemd/user/$MEMSAFE_SLICE"; systemctl --user daemon-reload 2>/dev/null; }
trap cleanup EXIT
pass=0; fail=0
check() { if eval "$2"; then echo "ok    $1"; pass=$((pass+1)); else echo "FAIL  $1"; fail=$((fail+1)); fi; }
started() { grep -P "\t$1\t" "$MEMSAFE_DIR/jobs.tsv" | tail -1 | cut -f1 | xargs -I{} date -d {} +%s; }
ended()   { grep -P "\t$1\t" "$MEMSAFE_DIR/jobs.tsv" | tail -1 | cut -f2 | xargs -I{} date -d {} +%s; }

check "old copy is 1.1.1" '[ "$("$OLD" version)" = "memsafe 1.1.1" ]'

"$OLD" run 2 c_oldA -- sleep 4 & pa=$!
sleep 1.5
"$NEW" run 2 c_newB -- true; wait $pa
check "new job waits for an old job's reservation" '[ "$(started c_newB)" -ge "$(ended c_oldA)" ]'

"$NEW" run --threads 2 --queue x --priority 3 2 c_newA -- sleep 4 & pa=$!
sleep 1.5
"$OLD" run 2 c_oldB -- true & pb=$!
sleep 1.5
so=$("$OLD" status); sn=$("$NEW" status)
wait $pa $pb
check "old job waits for a new job's reservation" '[ "$(started c_oldB)" -ge "$(ended c_newA)" ]'
check "old status reads new lines (label intact)" 'echo "$so" | grep -q "^  c_newA  cap 2 GB" && echo "$so" | grep -q "; reserved 2 GB"'
check "new status reads old lines (default queue)" 'echo "$sn" | grep -q "^  c_oldB  wants 2 GB  (pid [0-9]*)  #1 in queue default" && echo "$sn" | grep -q "^cpu: reserved 2 of"'

"$NEW" run 2 c_hold -- sleep 5 & pa=$!
sleep 1.2
"$OLD" run 2 c_oldC -- sleep 1 & pb=$!
sleep 1.2
"$NEW" run --priority 5 2 c_newC -- sleep 1 & pc=$!
wait $pa $pb $pc
check "new priority job goes ahead of a queued old job" '[ "$(started c_newC)" -lt "$(started c_oldC)" ]'

check "ledger, queue and side files empty afterwards" '[ ! -s "$MEMSAFE_DIR/ledger" ] && [ ! -s "$MEMSAFE_DIR/queue" ] && [ -z "$(ls -A "$MEMSAFE_DIR/info")" ]'
check "jobs.tsv keeps 8 columns on every line" '[ "$(awk -F"\t" "NF != 8" "$MEMSAFE_DIR/jobs.tsv" | wc -l)" -eq 0 ]'
d=$(ls -1d "$MEMSAFE_RUNS"/*_c_oldA_*/ | tail -1)
"$NEW" wait "$d" >/dev/null; rc=$?
check "new wait understands an old run folder" '[ $rc -eq 0 ]'
echo "passed $pass, failed $fail"; [ "$fail" -eq 0 ]
