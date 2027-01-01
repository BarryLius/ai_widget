#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
checks=()
run_test() {
    local task="$1"
    shift
    "$@" > "$work/$task" 2>&1 &
    checks+=("$!:$task")
}
run_test AI python3 -B -m unittest discover -s Collectors/ai
run_test Traffic python3 -B -m unittest discover -s Collectors/traffic
run_test Migration python3 -B -m unittest discover -s Scripts
run_test JavaScript node --test Tests/WidgetScripts/*.test.mjs
run_test Swift swift test "$@"
failed=0
for task in "${checks[@]}"; do
    if wait "${task%%:*}"; then
        echo "PASS ${task#*:}"
        tail -n 9 "$work/${task#*:}"
    else
        echo "FAIL ${task#*:}"
        cat "$work/${task#*:}"
        failed=1
    fi
done
exit "$failed"
