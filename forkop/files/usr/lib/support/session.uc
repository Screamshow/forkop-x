// Temporary support sessions. Credentials never enter argv, UCI or status output.
let fs = require('fs');
const DIR = '/var/run/forkop/support';
const SERVICE = '/etc/init.d/forkop-support';
const LITE = '/usr/lib/forkop-support';
const CANCELLED = DIR + '/cancelled';
let lite_files = loadfile((getenv('FORKOP_SUPPORT_LIB_DIR') || '/usr/lib/forkop/support') + '/lite-files.uc')();

function lite_installed() {
    return lite_files.installed(LITE);
}

function output(command) {
    let p = fs.popen('(' + command + ') 2>/dev/null', 'r');
    if (!p) return '';
    let value = p.read('all');
    return p.close() == 0 ? trim(value || '') : '';
}
function read_json(path) {
    try {
        let value = json(fs.readfile(path) || '{}');
        return type(value) == 'object' ? value : {};
    } catch (e) { return {}; }
}
function publish(name, contents) {
    let path = DIR + '/' + name, tmp = path + '.pending';
    let file = fs.open(tmp, 'w', 0600);
    if (!file) die('Cannot prepare support state');
    let written = file.write(contents);
    file.close();
    if (written != length(contents) || fs.readfile(tmp) !== contents || !fs.rename(tmp, path)) {
        fs.unlink(tmp);
        die('Cannot publish support state');
    }
}
function version(command, path, cache) {
    let info = fs.stat(path);
    if (!info) return '';
    let stamp = join(':', [path, info.dev, info.inode, info.size, info.mtime, info.ctime]);
    let previous = read_json(cache);
    if (previous?.stamp == stamp && previous.version) return previous.version;
    let value = trim(split(output(command + ' version'), '\n')[0] || '');
    if (value) {
        if (!fs.stat(DIR)) { fs.mkdir('/var/run/forkop'); fs.mkdir(DIR, 0700); }
        let tmp = cache + '.' + fs.readlink('/proc/self');
        if (fs.writefile(tmp, sprintf('%J', {stamp, version:value})) != null && !fs.rename(tmp, cache))
            fs.unlink(tmp);
    }
    return value;
}
function uptime() { return int(split(fs.readfile('/proc/uptime') || '0', ' ')[0]); }
function available() {
    if (fs.lstat(LITE)) return lite_installed();
    return output('command -v tailscale') != '' && output('command -v tailscaled') != '';
}
function packaged() {
    return system('(if command -v apk >/dev/null 2>&1; then apk info -e tailscale; else opkg status tailscale | grep -Eq "^Status: install (ok|user) installed$"; fi) >/dev/null 2>&1') == 0;
}
function primary_enabled() {
    return system('/etc/init.d/tailscale enabled >/dev/null 2>&1') == 0;
}
function primary_running() {
    for (let path in fs.glob('/proc/[0-9]*/cmdline')) {
        // procfs argv is NUL-separated; regexp replacement truncates at NUL.
        let args = split(fs.readfile(path) || '', chr(0));
        if (match(args[0] || '', /(^|\/)tailscaled$/) && index(join(' ', args), DIR + '/socket') == -1)
            return true;
    }
    return false;
}
function session_service_running(snapshot) {
    let running = output("ubus -t 2 call service list '{\"name\":\"forkop-support\"}'");
    try {
        let services = json(running);
        if (type(services) != 'object') return null;
        let service = services['forkop-support'];
        for (let name, instance in service?.instances || {}) {
            if (!instance.running) continue;
            if (snapshot && int(instance.pid) > 1) snapshot.pid = int(instance.pid);
            return true;
        }
    } catch (e) { return null; }
    return false;
}
function status() {
    let state = read_json(DIR + '/status.json');
    let running = session_service_running();
    // A completed attempt from the old package installer is not current Lite state.
    // Never discard the status of a running operation.
    if (running === false && state.schema != 2) state = {};
    let cancelled = fs.stat(CANCELLED) != null;
    let managed = packaged();
    let lite = lite_installed();
    let conflict = !lite && !!fs.lstat(LITE);
    let extra_files = lite && !lite_files.exclusive(LITE);
    let system_path = output('command -v tailscale');
    let system_installed = system_path != '';
    let primary = primary_running();
    let lite_version = lite ? version(LITE + '/tailscale', LITE + '/tailscale', DIR + '/lite-version.json') : '';
    let system_version = system_installed ? version('tailscale', system_path, DIR + '/system-version.json') : '';
    let remaining = max(0, int(state.deadline || 0) - uptime());
    let access = index(['starting', 'connected', 'degraded', 'recovering'], state.phase) != -1;
    let unknown = running === null || (running && (!state.phase ||
        (access && (!match(state.session_id || '', /^[a-f0-9-]{36}$/) || !state.deadline))));
    let active = running === true && !unknown && !cancelled && (!access || remaining > 0);
    let result = {
        installed: lite || (!conflict && system_installed && output('command -v tailscaled') != ''),
        package_installed: managed,
        lite_installed: lite,
        system_installed,
        lite_version,
        system_version,
        removable: running === false && !conflict && !extra_files && (lite || (managed && !primary && !primary_enabled())),
        version: lite ? lite_version : system_version,
        primary_running: primary,
        active,
        phase: unknown ? 'unknown' : (active ? state.phase : (state.phase == 'failed' ? 'failed' : 'stopped')),
        session_id: state.session_id || '',
        recovery_attempts: int(state.recovery_attempts || 0),
        error: state.error || (conflict ? 'Tailscale Lite installation changed' :
            (extra_files ? 'Unexpected files in the Tailscale Lite directory' : '')),
        free_kib: int(state.free_kib || 0),
        required_kib: int(state.required_kib || 0),
        error_detail: '',
        remaining_seconds: active ? remaining : 0,
        address: active && state.phase == 'connected' && match(state.address || '', /^100\.[0-9]+\.[0-9]+\.[0-9]+$/) ? state.address : ''
    };
    if (result.phase == 'failed') {
        let detail = fs.open(DIR + '/auth-detail.txt', 'r');
        if (detail) {
            result.error_detail = detail.read(4096) || '';
            detail.close();
        }
    }
    if (result.phase == 'failed' && index(['Tailscale installation failed', 'Tailscale Lite installation failed', 'Tailscale Lite download failed', 'Tailscale Lite is unavailable for this architecture'], state.error) != -1) {
        let log = fs.open(DIR + '/package.log', 'r');
        if (log) {
            result.error_detail = log.read(4096) || '';
            log.close();
        }
    }
    return result;
}
function request(data) {
    if (type(data) != 'object') die('Invalid request');
    if (data.operation == 'status') return status();
    if (data.operation == 'announce') {
        let current = status();
        let granted = false;
        if (current.active && current.phase == 'connected' && current.remaining_seconds > 0 &&
            data.session_id == current.session_id && match(current.session_id, /^[a-f0-9-]{36}$/)) {
            // Atomic, RAM-only acknowledgement shared by all browser tabs.
            // Independent of browser storage and of worker status rewrites.
            granted = fs.mkdir(DIR + '/announced.' + current.session_id, 0700);
        }
        current.announcement_granted = !!granted;
        return current;
    }
    if (index(['stop', 'start', 'install', 'remove'], data.operation) == -1) die('Invalid operation');
    if (!fs.stat(DIR)) {
        if (data.operation == 'stop') die('Support session is no longer current');
        fs.mkdir('/var/run/forkop');
        fs.mkdir(DIR, 0700);
    }
    if (!fs.chmod(DIR, 0700)) die('Cannot prepare support directory');
    // Serialize request handoff and stale-lock reclamation between LuCI tabs.
    let guard = fs.open(DIR + '/request.guard', 'a', 0600);
    if (!guard || !guard.lock('x')) die('Cannot lock support operation');
    let lock = fs.stat(DIR + '/lock');
    if (lock && int(clock()[0]) - lock.mtime >= 15 && session_service_running() === false)
        fs.rmdir(DIR + '/lock');
    if (data.operation == 'stop') {
        let current = read_json(DIR + '/status.json');
        if (!match(current.session_id || '', /^[a-f0-9-]{36}$/) || data.session_id !== current.session_id)
            die('Support session is no longer current');
        if (index(['install', 'remove', 'remove-lite', 'remove-package'], trim(fs.readfile(DIR + '/operation') || '')) != -1 &&
            fs.stat(DIR + '/lock') != null)
            die('Wait for the package operation to finish');
        if (!fs.stat(CANCELLED) && fs.writefile(CANCELLED, '1\n') == null)
            die('Cannot revoke support authorization');
        fs.unlink(DIR + '/auth.key');
        let previous = {};
        session_service_running(previous);
        if (system('exec ' + SERVICE + ' stop >/dev/null 2>&1', 8000) != 0)
            die('Support authorization was revoked but service stop did not complete');
        // procd may remove its service entry before the worker finishes cleanup.
        // Keep the request guard until the original process has gone away.
        let until = uptime() + 7;
        while ((previous.pid && fs.stat('/proc/' + previous.pid)) ||
            fs.lstat(DIR + '/lock/' + current.session_id) || session_service_running() !== false) {
            if (uptime() >= until) die('Support authorization was revoked but worker exit was not confirmed');
            sleep(100);
        }
        let final_state = read_json(DIR + '/status.json');
        if (final_state.phase != 'failed')
            publish('status.json', '{"phase":"stopped"}');
        fs.unlink(DIR + '/operation');
        fs.rmdir(DIR + '/lock');
        if (match(current.session_id || '', /^[a-f0-9-]{36}$/))
            fs.rmdir(DIR + '/announced.' + current.session_id);
        return status();
    }
    if (fs.stat('/var/run/forkop/component-action.lock') != null ||
        fs.stat('/var/run/forkop/package-upgrade.quiesce') != null ||
        fs.stat('/tmp/forkop-full-uninstall.lock') != null)
        die('Wait for the current package operation to finish');
    if (session_service_running() !== false) die('Cannot confirm that the support service is idle');
    if (fs.lstat(LITE) && !lite_installed()) die('Tailscale Lite installation changed');
    let operation = data.operation;
    if (data.operation == 'start') {
        if (!available()) die('Install Tailscale first');
        if (output('command -v dropbear') == '') die('Dropbear SSH is required');
        if (type(data.auth_key) != 'string' || !match(data.auth_key, /^tskey-auth-[A-Za-z0-9-]{20,200}$/))
            die('Invalid Tailscale auth key');
        if (data.consent != 'full-router-access') die('Explicit consent is required');
    } else if (data.operation == 'remove') {
        if (lite_installed()) {
            if (data.consent !== 'remove-tailscale-lite') die('Confirm Tailscale Lite removal');
            if (!lite_files.exclusive(LITE)) die('Unexpected files in the Tailscale Lite directory');
            operation = 'remove-lite';
        } else {
            if (data.consent !== 'remove-system-tailscale') die('Confirm system Tailscale removal');
            operation = 'remove-package';
            if (!packaged()) die('Tailscale is not managed by the package manager');
            if (primary_running() || primary_enabled()) die('Stop and disable the existing Tailscale service before removing it');
        }
    } else if (available()) {
        return status();
    } else if (primary_running()) {
        die('An existing Tailscale process needs manual inspection');
    }
    if (!fs.mkdir(DIR + '/lock', 0700)) die('A support operation is already starting');
    try {
        let previous = read_json(DIR + '/status.json');
        if (match(previous.session_id || '', /^[a-f0-9-]{36}$/))
            fs.rmdir(DIR + '/announced.' + previous.session_id);
        let id = trim(fs.readfile('/proc/sys/kernel/random/uuid') || '');
        let now = uptime();
        if (!match(id, /^[a-f0-9-]{36}$/) || now <= 0) die('Invalid support identity or clock');
        if (fs.stat(CANCELLED) && !fs.unlink(CANCELLED)) die('Cannot clear prior cancellation');
        if (data.operation == 'start') {
            if (system(SERVICE + ' enable >/dev/null 2>&1') != 0) die('Cannot enable boot cleanup');
            publish('auth.key', data.auth_key);
        }
        publish('status.json', sprintf('%J', {
            schema: 2,
            session_id: id,
            operation,
            phase: data.operation == 'install' ? 'installing' : (data.operation == 'remove' ? 'removing' : 'starting'),
            deadline: now + 1800
        }));
        // The init script checks this file before starting the worker.
        publish('operation', operation);
        if (system(SERVICE + ' start >/dev/null 2>&1') != 0) die('Cannot start support service');
    } catch (e) {
        fs.unlink(DIR + '/auth.key');
        fs.unlink(DIR + '/operation');
        fs.unlink(DIR + '/status.json');
        fs.rmdir(DIR + '/lock');
        die('Cannot start support operation');
    }
    return status();
}
return { request, status };
