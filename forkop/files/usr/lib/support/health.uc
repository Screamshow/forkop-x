// status --json exposes Health as English strings in upstream and Forkop Lite.
// Self.Online alone is not reliable evidence of a failed control connection.
let fs = require('fs');
let status;
try { status = json(fs.readfile(ARGV[0]) || ''); } catch (e) { exit(1); }
if (type(status) != 'object' || type(status.BackendState) != 'string') exit(1);
if (status.BackendState != 'Running') exit(1);
if (status.Health != null && type(status.Health) != 'array') exit(1);
for (let warning in status.Health || []) {
    if (type(warning) == 'string' && match(lc(warning), /coordination server|network map|control server|control plane/))
        exit(1);
}
// Only advertise a connection once the operator has a usable tailnet IPv4.
if (type(status.Self?.TailscaleIPs) != 'array') exit(1);
for (let ip in status.Self.TailscaleIPs) {
    if (type(ip) != 'string') continue;
    let parts = match(ip, /^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$/);
    if (parts && int(parts[2]) <= 255 && int(parts[3]) <= 255) {
        print(ip);
        exit(0);
    }
}
exit(1);
