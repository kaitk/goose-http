# Sourced by the scripts that run steps side by side, each with its output kept
# apart until all have ended:
#
#   lane NAME COMMAND...   starts a command
#   lanes_end              waits for all of them, prints what each said under its
#                          name and time, and fails, naming those that failed
lanes_dir=
lanes=
lane() {
    lane_name=$1
    shift
    [ -n "$lanes_dir" ] || lanes_dir=$(mktemp -d)
    lane_log=$(mktemp "$lanes_dir/XXXXXX")
    (
        trap 'echo $(($(date +%s) - lane_began)) >"$lane_log.took"' EXIT
        lane_began=$(date +%s)
        "$@"
    ) >"$lane_log" 2>&1 &
    lanes="$lanes$! $lane_log $lane_name
"
}

lanes_end() {
    lanes_failed=
    # Not in a pipeline, whose subshell could wait for none of them.
    while read -r lane_pid lane_log lane_name; do
        [ -n "$lane_pid" ] || continue
        lane_status=0
        wait "$lane_pid" || lane_status=$?
        echo
        echo "== $lane_name, $(cat "$lane_log.took" 2>/dev/null || echo "?") s"
        cat "$lane_log"
        if [ $lane_status -ne 0 ]; then
            echo "FAIL: $lane_name: exit $lane_status"
            lanes_failed="$lanes_failed
    $lane_name"
        fi
    done <<LANES
$lanes
LANES
    lanes=
    rm -rf "$lanes_dir"
    lanes_dir=
    if [ -n "$lanes_failed" ]; then
        echo
        echo "failed:$lanes_failed"
        return 1
    fi
}

# What a shell starts in the background ignores an interrupt, so each lane's
# processes, a test's server among them, are ended here.
lanes_kill() {
    for lane_child in $(pgrep -P "$1" 2>/dev/null); do lanes_kill "$lane_child"; done
    kill "$1" 2>/dev/null || true
}
lanes_stop() {
    for lane_pid in $(echo "$lanes" | sed 's/ .*//'); do lanes_kill "$lane_pid"; done
    [ -z "$lanes_dir" ] || rm -rf "$lanes_dir"
    exit 130
}
trap lanes_stop INT TERM
