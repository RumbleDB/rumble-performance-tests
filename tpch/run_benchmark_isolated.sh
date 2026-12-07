#!/bin/bash
# Runs the benchmark of TPC-H.ipynb with one fresh JVM per (query, format, SF) measurement.
# See Step 7 of the notebook. Usage: ./run_benchmark_isolated.sh   (from any directory)
# Runs one pass per RumbleDB session (Step 1 of the notebook): "default" (Delta, Hive, Iceberg), then "hudi".
# To run only some of them: SESSIONS=hudi ./run_benchmark_isolated.sh
cd "$(dirname "$0")"

PY=${PY:-/opt/homebrew/Caskroom/miniconda/base/envs/practical_work/bin}
OUT=benchmark-fixed
LOG=$OUT/run.log
STALL_S=$((35 * 60))       # watchdog: no finished run for this long -> kill and record TIMEOUT
TMP=${TMPDIR:-/tmp}
SESSIONS=${SESSIONS:-default hudi}
mkdir -p "$OUT"

# code cells of the notebook as an IPython script
SCRIPT=$(mktemp "$TMP/tpch-bench.XXXXXX").ipy
"$PY/python" - "$SCRIPT" <<'EOF'
import json, sys
nb = json.load(open("TPC-H.ipynb"))
cells = [f"# ---- cell {i}\n" + "".join(c["source"]) + "\n" for i, c in enumerate(nb["cells"]) if c["cell_type"] == "code"]
open(sys.argv[1], "w").write("\n".join(cells))
EOF

record_timeout() {
  "$PY/python" - "$OUT" <<'EOF'
import json, sys, math
import pandas as pd
out = sys.argv[1]
cur = json.load(open(f"{out}/current.json"))
row = {"query": cur["query"], "sf": cur["sf"], "label": cur["label"], "runs": 0, "warmup": 0, "mean": math.nan,
       "std": math.nan, "median": math.nan, "status": "TIMEOUT",
       "detail": "killed by watchdog: a run did not finish within 35 min", "times": "[]"}
path = f"{out}/fixed_queries_benchmark.csv"
pd.DataFrame([row]).to_csv(path, mode="a", header=False, index=False)
s = pd.read_csv(path)
s[(s["query"] == cur["query"]) & (s["sf"] == cur["sf"])][["label", "runs", "warmup", "mean", "std", "median"]] \
    .to_csv(f"{out}/q{cur['q']}_benchmark_{cur['sf']}.csv", index=False)
print(f"{cur['query']:<4} TIMEOUT  killed by watchdog ({cur['label']})")
EOF
}

for session in $SESSIONS; do
echo "===== session $session =====" >> "$LOG"
first=1
failures=0
while true; do
  before=$(ls -d "$TMP"/blockmgr-* "$TMP"/spark-* 2>/dev/null | sort)
  start_line=$(($(wc -l < "$LOG" 2>/dev/null || echo 0) + 1))
  rm -f "$OUT/current.json"
  touch "$OUT/heartbeat"

  set -m   # own process group, so the JVM can be killed together with IPython
  BENCH_ONE=1 BENCH_SESSION=$session BENCH_RETRY_ERRORS=$first MPLBACKEND=Agg PYTHONUNBUFFERED=1 \
    "$PY/ipython" --no-banner "$SCRIPT" >> "$LOG" 2>&1 &
  pid=$!
  set +m
  first=0

  killed=0
  while kill -0 $pid 2>/dev/null; do
    sleep 20
    age=$(( $(date +%s) - $(stat -f %m "$OUT/heartbeat") ))
    if [ $age -gt $STALL_S ] && [ -f "$OUT/current.json" ]; then
      kill -TERM -- -$pid 2>/dev/null; sleep 10; kill -KILL -- -$pid 2>/dev/null
      record_timeout >> "$LOG" 2>&1
      killed=1
      break
    fi
  done
  wait $pid 2>/dev/null

  # delete the Spark temp directories of this process (shuffle and block files)
  after=$(ls -d "$TMP"/blockmgr-* "$TMP"/spark-* 2>/dev/null | sort)
  comm -13 <(echo "$before") <(echo "$after") | while read -r d; do [ -n "$d" ] && rm -rf "$d"; done

  new_output=$(tail -n +$start_line "$LOG")
  if grep -q "^ALL DONE" <<<"$new_output"; then
    echo "===== session $session finished =====" >> "$LOG"
    break
  elif [ $killed -eq 1 ] || grep -q "^MEASURED ONE" <<<"$new_output"; then
    failures=0
  else
    failures=$((failures + 1))
    echo "===== process exited without a result ($failures in a row) =====" >> "$LOG"
    if [ $failures -ge 3 ]; then
      echo "===== giving up after 3 failed starts =====" >> "$LOG"
      break 2
    fi
  fi
done
done
rm -f "$SCRIPT"
