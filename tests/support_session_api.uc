// Exercise the API projection and request identity without changing procd/UCI.
let fs = require('fs');
let root = getenv('TEST_ROOT');
let source = fs.readfile(getenv('LIB') + '/session.uc');
source = replace(source, "const DIR = '/var/run/forkop/support';", "const DIR = '" + root + "/session';");
source = replace(source, "const LITE = '/usr/lib/forkop-support';", "const LITE = '" + root + "/lite';");
source = replace(source, "const SERVICE = '/etc/init.d/forkop-support';", "const SERVICE = '" + root + "/service';");
fs.writefile(root + '/session.uc', source);
let module = loadfile(root + '/session.uc')();
function reject(data) {
    try { module.request(data); } catch (e) { return; }
    die('Unexpectedly accepted ' + data.operation);
}
for (let name in ['auth.key', 'operation', 'status.json']) {
    let path = root + '/session/' + name + '.pending';
    if (!fs.mkdir(path)) die('Cannot inject handoff failure');
    reject({operation: 'start', auth_key: 'tskey-auth-synthetic-fixture-not-real', consent: 'full-router-access'});
    if (fs.stat(root + '/active') || fs.stat(root + '/session/lock') ||
        fs.stat(root + '/session/operation') || fs.stat(root + '/session/auth.key'))
        die('Failed handoff was not cleaned up');
    fs.rmdir(path);
}
let requested = module.request({operation: 'start', auth_key: 'tskey-auth-synthetic-fixture-not-real', consent: 'full-router-access'});
if (!requested.active || requested.phase != 'starting' || !match(requested.session_id, /^[a-f0-9-]{36}$/)) die('start identity failed');
let deadline = json(fs.readfile(root + '/session/status.json')).deadline;
let id = requested.session_id;
for (let phase in ['connected', 'degraded', 'recovering']) {
    fs.writefile(root + '/session/status.json', sprintf('%J', {schema: 2, session_id: id, deadline, phase, recovery_attempts: 2}));
    let status = module.status();
    if (!status.active || status.phase != phase || status.session_id != id || status.recovery_attempts != 2) die('phase projection failed');
    if (phase != 'connected' && status.address != '') die('unhealthy address exposed');
    if (status.remaining_seconds > 1800 || status.remaining_seconds < 1790) die('deadline projection failed');
    if (phase != 'connected' && module.request({operation: 'announce', session_id: id}).announcement_granted) die('unhealthy announcement granted');
    if (phase == 'connected') {
        if (module.request({operation: 'announce', session_id: 'wrong-session'}).announcement_granted) die('wrong session announcement');
        if (!module.request({operation: 'announce', session_id: id}).announcement_granted) die('first announcement denied');
        if (module.request({operation: 'announce', session_id: id}).announcement_granted) die('duplicate announcement granted');
    }
}
fs.writefile(root + '/session/status.json', sprintf('%J', {schema: 2, session_id: id, deadline, phase:'connected', address:'100.64.0.1'}));
fs.writefile(root + '/unknown', '1');
let unknown = module.status();
if (unknown.phase != 'unknown' || unknown.active || unknown.address || unknown.removable) die('Unknown service state was not handled');
fs.unlink(root + '/unknown');
fs.writefile(root + '/session/status.json', sprintf('%J', {schema: 2, session_id: id, deadline:1, phase:'connected', address:'100.64.0.1'}));
let expired = module.status();
if (expired.phase != 'stopped' || expired.active || expired.address || expired.remaining_seconds) die('Expired session projected as active');
reject({operation: 'stop'});
let stopped = module.request({operation: 'stop', session_id: id});
if (stopped.active || stopped.phase != 'stopped' || fs.stat(root + '/session/auth.key') != null) die('stop projection failed');
if (module.request({operation: 'announce', session_id: id}).announcement_granted) die('stopped announcement granted');
let second = module.request({operation: 'start', auth_key: 'tskey-auth-synthetic-fixture-not-real', consent: 'full-router-access'});
if (second.session_id == id) die('identity reused');
reject({operation: 'stop', session_id:id});
if (!module.status().active || fs.stat(root + '/session/cancelled')) die('Stale stop affected new session');
fs.writefile(root + '/session/status.json', sprintf('%J', {schema: 2, session_id: second.session_id,
    phase: 'failed', error: 'Temporary SSH authorization cleanup failed'}));
let failed = module.request({operation: 'stop', session_id:second.session_id});
if (failed.phase != 'failed' || failed.error != 'Temporary SSH authorization cleanup failed')
    die('Cancellation masked cleanup failure');
fs.writefile(root + '/lite/.unexpected', 'owner');
if (module.status().removable) die('Removal offered with foreign files');
reject({operation:'remove', consent:'remove-tailscale-lite'});
fs.unlink(root + '/lite/.unexpected');
reject({operation:'remove', consent:'remove-system-tailscale'});
reject({operation:'remove', consent:'remove-tailscale-package'});
fs.unlink(root + '/lite/.forkop-lite');
reject({operation:'remove', consent:'remove-tailscale-lite'});
fs.writefile(root + '/lite/.forkop-lite', 'forkop-tailscale-lite\n');
module.request({operation:'remove', consent:'remove-tailscale-lite'});
if (fs.readfile(root + '/session/operation') != 'remove-lite' ||
    json(fs.readfile(root + '/session/status.json')).operation != 'remove-lite') die('Removal target not bound');
printf('API identity, phases, deadline and cancellation passed\n');
