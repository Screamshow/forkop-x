#!/bin/sh
# Startup can leave an automatic latency worker holding the runtime lock.
# Wait for the same idle window required by a manual restart.
wait_for_idle_runtime() {
    local remaining=60
    while [ "$remaining" -gt 0 ]; do
        if [ ! -d /var/run/forkop.reload.lock ] &&
           ucode -L "$1" "$1/service/ui.uc" service-action-idle; then
            sleep 1
            if [ ! -d /var/run/forkop.reload.lock ]; then return 0; fi
        fi
        remaining=$((remaining - 1))
        sleep 1
    done
    echo 'Runtime remained busy before manual restart' >&2
    return 1
}
