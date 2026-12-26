// prerm only. Never start, renew or reauthorize a session on package change.
let fs = require('fs');
let dir = getenv('FORKOP_SUPPORT_DIR') || '/var/run/forkop/support';
let action = ARGV[0] || '';
if (action == '' || action == 'remove') {
    let pid = ARGV[1] || '';
    let args = match(pid, /^[0-9]+$/) ? split(fs.readfile('/proc/' + pid + '/cmdline') || '', chr(0)) : [];
    let opkg = match(args[0] || '', /(^|\/)opkg(-cl)?$/) != null;
    let opkg_install = opkg && index(args, 'install') >= 0 && index(args, 'remove') < 0;
    if (action == 'remove') {
        // A forced downgrade can invoke prerm remove. The rollback flag
        // alone is insufficient because recovery also removes extra packages.
        if (getenv('FORKOP_OPKG_ROLLBACK') != '1' || !opkg_install ||
            index(args, '--force-reinstall') < 0 || index(args, '--force-downgrade') < 0)
            exit(1);
    } else if ((opkg && index(args, 'remove') >= 0) ||
        (getenv('PKG_UPGRADE') != '1' && !opkg_install && !(opkg && index(args, 'upgrade') >= 0))) {
        // Some opkg versions omit the action. Require evidence of replacement.
        exit(1);
    }
} else if (action != 'upgrade') exit(1);

if (trim(fs.readfile(dir + '/operation') || '') != 'start' ||
    fs.stat(dir + '/cancelled') || !fs.stat(dir + '/lock') ||
    fs.stat(dir + '/socket')?.type != 'socket' ||
    !fs.stat(dir + '/health.uc') || !fs.stat(dir + '/ssh-access.uc'))
    exit(1);
let state = json(fs.readfile(dir + '/status.json') || '{}');
let now = int(split(fs.readfile('/proc/uptime') || '0', ' ')[0]);
if (state.schema != 2 || !match(state.session_id || '', /^[a-f0-9-]{36}$/) ||
    trim(fs.readfile(dir + '/lite-session') || '') != state.session_id ||
    index(['connected', 'degraded', 'recovering'], state.phase) == -1 ||
    now <= 0 || !(state.deadline > now && state.deadline <= now + 1800))
    exit(1);
exit(0);
