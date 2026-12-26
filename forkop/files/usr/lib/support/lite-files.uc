// The API, worker and installer share one definition of a usable private client.
let fs = require('fs');
const BINARY = 'tailscale.combined';
const MARKER = '.forkop-lite';
const CONTENT = 'forkop-tailscale-lite\n';
function owned(path) {
    let marker = path + '/' + MARKER;
    return fs.lstat(path)?.type == 'directory' && fs.lstat(marker)?.type == 'file' &&
        fs.readfile(marker, length(CONTENT) + 1) === CONTENT;
}
function installed(path) {
    if (!owned(path)) return false;
    let binary = path + '/' + BINARY;
    let info = fs.lstat(binary);
    return info?.type == 'file' && info.size > 0 && !!fs.access(binary, 'x') &&
        fs.readlink(path + '/tailscale') === BINARY && fs.readlink(path + '/tailscaled') === BINARY;
}
function exclusive(path) {
    if (!owned(path)) return false;
    let entries = fs.lsdir(path);
    if (!entries || !length(entries)) return false;
    for (let entry in entries) {
        if (entry == MARKER) continue;
        if (entry == BINARY && fs.lstat(path + '/' + entry)?.type == 'file') continue;
        if ((entry == 'tailscale' || entry == 'tailscaled') && fs.readlink(path + '/' + entry) === BINARY) continue;
        return false;
    }
    return true;
}
// A crash can leave a partly populated staging directory. Never recurse
// or follow a link. Keep the ownership marker until the last file is gone.
function discard(path) {
    if (!fs.lstat(path)) return true;
    if (fs.lstat(path)?.type != 'directory') return false;
    if (!exclusive(path)) return !!fs.rmdir(path); // empty before/after marker
    for (let name in ['tailscale', 'tailscaled', BINARY]) {
        let file = path + '/' + name;
        if (fs.lstat(file) && !fs.unlink(file)) return false;
    }
    return fs.unlink(path + '/' + MARKER) && fs.rmdir(path);
}
function transaction(op, path) {
    let stage = path + '.pending';
    if (op == 'installed') return installed(path);
    if (op == 'discard') return discard(stage);
    if (op == 'prepare') {
        if (fs.lstat(path) || !discard(stage) || !fs.mkdir(stage, 0700)) return false;
        let marker = stage + '/' + MARKER;
        if (fs.writefile(marker, CONTENT, 0600) == length(CONTENT) && owned(stage)) return true;
        fs.unlink(marker);
        fs.rmdir(stage);
        return false;
    }
    if (op == 'commit')
        return installed(stage) && exclusive(stage) && !fs.lstat(path) && fs.rename(stage, path);
    if (op == 'remove')
        return installed(path) && exclusive(path) && discard(stage) && fs.rename(path, stage) && discard(stage);
    return false;
}
return { installed, exclusive, transaction };
