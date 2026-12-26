#!/usr/bin/env ucode

// Keep this worker outside Xrust. procd can respawn a crashed core,
// but an explicit stop or a permanently failing runtime otherwise leaves
// dnsmasq forwarding to an unavailable local DNS listener indefinitely.
let fs = require("fs");
let uci = require("core.uci");
let locks = require("core.locks");
let constants = require("core.constants");
let service_bypass = require("service.bypass");

const LIB_DIR = getenv("FORKOP_LIB") || "/usr/lib/forkop";
const BIN_PATH = getenv("FORKOP_BIN") || "/usr/bin/forkop";
const CONFIG_NAME = getenv("FORKOP_CONFIG_NAME") || "forkop";
const STATE_UC = getenv("FORKOP_SERVICE_STATE_UC") || LIB_DIR + "/service/state.uc";
const UI_UC = LIB_DIR + "/service/ui.uc";
const PACKAGE_UPGRADE_QUIESCE_FILE = getenv("FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE") || "/var/run/forkop/package-upgrade.quiesce";
const DIAGNOSTICS_UC = LIB_DIR + "/diagnostics/runtime.uc";
const LIFECYCLE_UC = LIB_DIR + "/service/lifecycle.uc";
const NFT_UC = LIB_DIR + "/nft/apply.uc";
const TRANSPORT_UC = LIB_DIR + "/service/proxy_transport.uc";
const TRANSPORT_UPGRADE_LOCK = (getenv("FORKOP_PROXY_TRANSPORT_RUN_DIR") || "/var/run") +
    "/forkop-proxy-transport-upgrade";
const TRANSPORT_RETRY_SECONDS = 15;
const RUNTIME_STATE_DIR = getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop";
const RULESET_GUARD = (getenv("FORKOP_RULESET_RUNTIME_CACHE_DIR") || "/tmp/xrust/ruleset-cache") + "/guard.json";
const RELOAD_LOCK_DIR = getenv("FORKOP_RELOAD_LOCK_DIR") || "/var/run/forkop.reload.lock";
const INTERVAL_SECONDS = int(getenv("FORKOP_WATCHDOG_INTERVAL_SECONDS") || "5");
const UPDATE_CHECK_INTERVAL_SECONDS = int(getenv("FORKOP_WATCHDOG_UPDATE_CHECK_INTERVAL_SECONDS") || "60");
const GRACE_SECONDS = int(getenv("FORKOP_WATCHDOG_GRACE_SECONDS") || "90");
const FAILURE_SECONDS = int(getenv("FORKOP_WATCHDOG_FAILURE_SECONDS") || "60");
const WATCHDOG_READY_FILE = getenv("FORKOP_WATCHDOG_READY_FILE") ||
    RUNTIME_STATE_DIR + "/watchdog.ready";
const PENDING_RELOAD_FILE = getenv("FORKOP_PENDING_RELOAD_FILE") || RUNTIME_STATE_DIR + "/reload.pending";
const POST_START_LATENCY_FILE = getenv("FORKOP_POST_START_LATENCY_FILE") || RUNTIME_STATE_DIR + "/post-start-latency.pending";
const AUTOMATIC_LATENCY_PENDING_FILE = getenv("FORKOP_AUTOMATIC_LATENCY_PENDING_FILE") ||
    "/etc/forkop/automatic-latency-test.pending";
const LATENCY_LOCK_DIR = getenv("FORKOP_AUTOMATIC_LATENCY_TEST_LOCK_DIR") || RUNTIME_STATE_DIR + "/automatic-latency-test.lock";

function quote(value) {
    return "'" + replace(value == null ? "" : "" + value, /'/g, "'\\''") + "'";
}

function active() {
    return fs.stat(WATCHDOG_READY_FILE) != null &&
        uci.get(CONFIG_NAME + ".settings.shutdown_correctly") == "0";
}

function transitioning() {
    return locks.held(RELOAD_LOCK_DIR) ||
        (fs.stat(PACKAGE_UPGRADE_QUIESCE_FILE) != null &&
            system([ "ucode", "-L", LIB_DIR, UI_UC, "package-upgrade-transition-active" ]) == 0);
}

function xrust_runtime_kind() {
    let pipe = fs.popen("ucode -L " + quote(LIB_DIR) + " " + quote(STATE_UC) +
        " xrust-watchdog-runtime-kind 2>/dev/null", "r");
    if (!pipe)
        return "ambiguous";
    let kind = trim(pipe.read("all") || "");
    return pipe.close() == 0 ? kind : "ambiguous";
}

function transition_guard_present() {
    return system([ "ucode", "-L", LIB_DIR, NFT_UC,
        "transition-guard-present", constants.NFT_TABLE_NAME ]) == 0;
}

function recover_runtime() {
    return system("ucode -L " + quote(LIB_DIR) + " " + quote(LIFECYCLE_UC) +
        " watchdog-recover >/dev/null 2>&1");
}

function resume_due_latency_test(now) {
    let pending = fs.readfile(AUTOMATIC_LATENCY_PENDING_FILE);
    if (pending == null || fs.stat(PENDING_RELOAD_FILE) != null || fs.stat(POST_START_LATENCY_FILE) != null)
        return;

    let marker;
    try {
        marker = json(pending);
    }
    catch (e) {
        return;
    }
    if (type(marker) != "object" || "" + marker.format != "1" ||
        match("" + marker.signature, /^[0-9a-f]{32}$/) == null ||
        int(marker.retry_after || 0) > now ||
        locks.held(LATENCY_LOCK_DIR) || locks.held(LATENCY_LOCK_DIR + ".retry"))
        return;

    // The diagnostics worker rechecks the pending generation and takes the
    // shared latency and reload locks before sending any probes.
    system("ucode -L " + quote(LIB_DIR) + " " + quote(DIAGNOSTICS_UC) +
        " automatic-latency-test resume </dev/null >/dev/null 2>&1 &");
}

function log(message, level) {
    system("logger -t forkop " + quote("[" + level + "] " + message) + " >/dev/null 2>&1");
}

function main() {
    let started = int(clock(true)[0]);
    let update_check_interval = UPDATE_CHECK_INTERVAL_SECONDS > 0 ? UPDATE_CHECK_INTERVAL_SECONDS : 60;
    let next_update_check = started + update_check_interval;
    let failed_since = null;
    let guard_retry_at = 0;
    let transport_retry_at = 0;
    let transport_failure_reported = false;
    let ambiguity_reported = false;
    let replacement_attempted = false;
    let bypass_sync_needed = true;

    while (true) {
        let now = int(clock(true)[0]);

        // Forkop is intentionally stopped, or its own lifecycle currently
        // owns a transition.  Neither case is an outage for this watchdog.
        let uci_loaded = uci.reload(CONFIG_NAME);
        let stable = active() && !transitioning();
        if (stable && uci_loaded) {
            let selected = service_bypass.selected();
            if (bypass_sync_needed || length(selected))
                bypass_sync_needed = !service_bypass.reconcile(selected) || length(selected) > 0;
        }
        let observing = stable && now - started >= GRACE_SECONDS;
        let kind = observing ? xrust_runtime_kind() : "ambiguous";
        if (!observing) {
            failed_since = null;
        }
        else if (kind == "ambiguous") {
            failed_since = null;
            if (!ambiguity_reported)
                log("Xrust ownership could not be verified; preserving the existing runtime", "warn");
            ambiguity_reported = true;
        }
        else if (transition_guard_present()) {
            failed_since = null;
            ambiguity_reported = false;
            if (now >= guard_retry_at) {
                recover_runtime();
                guard_retry_at = int(clock(true)[0]) + FAILURE_SECONDS;
            }
        }
        else if (kind == "deleted") {
            failed_since = null;
            ambiguity_reported = false;
            if (!replacement_attempted) {
                replacement_attempted = true;
                log("replacing the verified procd-owned deleted Xrust runtime", "warn");
                system([ "ucode", "-L", LIB_DIR, LIB_DIR + "/service/initd.uc", "restart-deleted-service" ]);
            }
        }
        else if (kind == "current") {
            failed_since = null;
            ambiguity_reported = false;
            replacement_attempted = false;
            if (!constants.FORKOP_LITE && fs.stat(TRANSPORT_UPGRADE_LOCK) != null) {
                if (now >= transport_retry_at) {
                    transport_retry_at = now + TRANSPORT_RETRY_SECONDS;
                    let status = system("ucode " + quote(TRANSPORT_UC) + " recover >/dev/null 2>&1");
                    if (status != 0 && status != 75 && !transport_failure_reported) {
                        log("Could not recover the cancelled Zapret transport hold; retrying", "warn");
                        transport_failure_reported = true;
                    }
                }
            } else {
                transport_retry_at = 0;
                transport_failure_reported = false;
            }
            resume_due_latency_test(int(clock()[0]));
            if (now >= next_update_check) {
                next_update_check = now + update_check_interval;
                if (fs.stat(RULESET_GUARD) != null)
                    system("ucode -L " + quote(LIB_DIR) + " " + quote(LIFECYCLE_UC) +
                        " retry-guarded-rulesets </dev/null >/dev/null 2>&1 &");
                // The update workers own their locks and can download independently
                // without delaying the watchdog's runtime health checks.
                for (let command in [ "list_update_if_due", "component_updates_if_due" ])
                    system(quote(BIN_PATH) + " " + command + " </dev/null >/dev/null 2>&1 &");
            }
        }
        else if (kind == "absent") {
            ambiguity_reported = false;
            if (failed_since == null) {
                failed_since = now;
                log("Xrust became unavailable; waiting " + FAILURE_SECONDS + " seconds before DNS rollback", "warn");
            }
            else if (now - failed_since >= FAILURE_SECONDS) {
                log(fs.stat(RULESET_GUARD) != null
                    ? "Xrust remained unavailable; keeping rule-set protection and retrying the managed core"
                    : "Xrust remained unavailable; stopping Forkop and restoring dnsmasq DNS", "fatal");
                recover_runtime();
                failed_since = null;
            }
        }

        sleep(1000 * (INTERVAL_SECONDS > 0 ? INTERVAL_SECONDS : 5));
    }
}

main();
