#!/bin/sh
set -eu

source="${1:-luci-app-forkop/root/usr/libexec/forkop-backup-ui}"
work=$(mktemp -d /tmp/forkop-backup-ui-test.XXXXXX)
trap 'rm -rf -- "$work"' EXIT

mkdir "$work/jobs" "$work/config" "$work/bin"
touch "$work/config/backup.uc"
sed -e "s|^ROOT=.*|ROOT=$work/jobs|" \
    -e "s|^UCODE=.*|UCODE=$work/ucode|" \
    -e "s|^LIB=.*|LIB=$work|" \
    -e 's/^RETENTION=.*/RETENTION=5/' \
    -e 's/^SWEEP_INTERVAL=.*/SWEEP_INTERVAL=1/' \
    "$source" >"$work/helper"
cat >"$work/ucode" <<'STUB'
#!/bin/sh
set -eu
job=${5%/archive}
test ! -e "/proc/$$/fd/9"
printf '%s\n' "$PPID" >"$job/../../ready"
while [ -e "$job/../../hold" ]; do sleep 1; done
printf '%s\n' '{"ok":true,"status":"applied"}'
STUB
chmod +x "$work/ucode"
FORKOP_TEST_SETSID=$(command -v setsid)
export FORKOP_TEST_SETSID
cat >"$work/bin/setsid" <<'STUB'
#!/bin/sh
if [ "${3:-}" = worker ]; then
    gate=${2%/*}/delay-start
    while [ -e "$gate" ]; do sleep 1; done
fi
exec "$FORKOP_TEST_SETSID" "$@"
STUB
chmod +x "$work/bin/setsid"
PATH="$work/bin:$PATH"
export PATH

helper() {
    /bin/sh "$work/helper" "$@"
}

wait_until() {
    local attempts=15
    until "$@"; do
        attempts=$((attempts - 1))
        if [ "$attempts" -eq 0 ]; then
            echo "Timed out: $*" >&2
            return 1
        fi
        sleep 1
    done
}

present() { [ -e "$1" ]; }
absent() { [ ! -e "$1" ]; }
check_status() {
    local expected="$1"
    local status=0
    shift
    helper "$@" || status=$?
    if [ "$status" -ne "$expected" ]; then
        echo "Expected $expected from $*, got $status" >&2
        return 1
    fi
}

make_job() {
    mkdir "$1"
    printf 'fixture' >"$1/archive"
    touch "$1/ready"
    helper prepare "$1"
}

# Expiry also refuses an import before physical cleanup has run.
expired="$work/jobs/job.00000000000000000000000000000001"
exec 8>>"$work/jobs/sweep.lock"
flock -x 8
make_job "$expired"
printf '0\n' >"$expired/deadline"
check_status 66 start "$expired"
present "$expired/archive"
flock -u 8
exec 8>&-
helper sweep
wait_until absent "$expired"

# An abandoned job is removed by the detached sweeper without another request.
abandoned="$work/jobs/job.00000000000000000000000000000002"
make_job "$abandoned"
wait_until absent "$abandoned"

# A launcher delayed after taking the lease cannot use an expired archive.
delayed="$work/jobs/job.00000000000000000000000000000005"
touch "$work/delay-start"
make_job "$delayed"
check_status 0 start "$delayed"
printf '0\n' >"$delayed/deadline"
rm "$work/delay-start"
wait_until present "$delayed/result"
grep -q '"reason":"job_unavailable"' "$delayed/result"
absent "$work/ready"
absent "$delayed/archive"

# An import keeps its archive after the original deadline, even when unchecked.
active="$work/jobs/job.00000000000000000000000000000003"
touch "$work/hold"
make_job "$active"
check_status 0 start "$active"
wait_until present "$work/ready"
printf '0\n' >"$active/deadline"
sleep 2
present "$active/archive"
check_status 75 cancel "$active"
rm "$work/hold" "$work/ready"
wait_until present "$active/result"
grep -q '"status":"applied"' "$active/result"
absent "$active/archive"
wait_until absent "$active"

# A dead launcher cannot invalidate an importer whose own PID and start ticks
# still match. The sweeper can publish that importer's terminal result.
orphan="$work/jobs/job.00000000000000000000000000000004"
touch "$work/hold"
make_job "$orphan"
check_status 0 start "$orphan"
wait_until present "$work/ready"
read -r worker_pid <"$work/ready"
tr '\0' ' ' <"/proc/$worker_pid/cmdline" | grep -Fq "$work/helper worker $orphan "
kill -KILL "$worker_pid"
printf '0\n' >"$orphan/deadline"
sleep 2
present "$orphan/archive"
absent "$orphan/result"
rm "$work/hold"
wait_until present "$orphan/result"
grep -q '"status":"applied"' "$orphan/result"
absent "$orphan/archive"
wait_until absent "$orphan"

interrupted="$work/jobs/job.00000000000000000000000000000006"
make_job "$interrupted"
touch "$interrupted/started"
wait_until present "$interrupted/result"
grep -q '"reason":"operation_failed"' "$interrupted/result"
absent "$interrupted/archive"

echo 'LuCI backup job expiry and worker checks passed'
