// Manage only the temporary support line, preserving other authorized keys.
let fs = require('fs');
let path = getenv('FORKOP_SUPPORT_AUTHORIZED_KEYS') || '/etc/dropbear/authorized_keys';
let keypath = getenv('FORKOP_SUPPORT_PUBLIC_KEY') || '/usr/lib/forkop/support/operator.pub';
let parent = fs.dirname(path);
let operation = ARGV[0];
if (operation != 'add' && operation != 'remove') die('Invalid SSH key operation');

function same_inode(a, b) {
    return a && b && a.type == b.type && a.inode == b.inode &&
        a.dev.major == b.dev.major && a.dev.minor == b.dev.minor;
}

function same_file(a, b) {
    return same_inode(a, b) && a.size == b.size && a.mode == b.mode &&
        a.uid == b.uid && a.gid == b.gid && a.mtime == b.mtime && a.ctime == b.ctime;
}

function snapshot() {
    let info = fs.lstat(path);
    if (!info) {
        // A failed stat alone does not distinguish an absent file from an I/O error.
        let names = fs.lsdir(parent);
        if (names == null || index(names, fs.basename(path)) >= 0)
            die('Cannot inspect authorized_keys');
        return { info: null, data: '' };
    }

    if (info.type != 'file') die('Unsupported authorized_keys file type');
    let file = fs.open(path, 'r');
    if (!file) die('Cannot read authorized_keys');
    if (!same_file(info, fs.stat('/proc/self/fd/' + file.fileno()))) {
        file.close();
        die('SSH authorization changed concurrently');
    }
    let data = info.size == 0 ? '' : file.read('all');
    file.close();
    if (type(data) != 'string' || length(data) != info.size)
        die('Cannot read complete authorized_keys');
    if (!same_file(info, fs.lstat(path))) die('SSH authorization changed concurrently');
    return { info, data };
}

function update(dir_info) {
    // A worker killed while waiting for the lock must not grant access after
    // its guardian has already revoked this session.
    let lease = getenv('FORKOP_SUPPORT_LEASE');
    if (operation == 'add' && lease && !(fs.lstat(lease)?.size > 0))
        die('Support session is no longer current');
    let before = snapshot();
    let after = replace(before.data, /\ncommand="\/usr\/lib\/forkop\/support\/ssh-gate.sh",no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 [A-Za-z0-9+\/=]+ forkop-support-temporary\n/g, '');
    if (operation == 'add') {
        let key = trim(fs.readfile(keypath) || '');
        let parts = match(key, /^ssh-ed25519 ([A-Za-z0-9+\/=]+)( [^\r\n]*)?$/);
        if (!parts) die('Invalid support public key');
        after += '\ncommand="/usr/lib/forkop/support/ssh-gate.sh",no-port-forwarding,no-agent-forwarding,no-X11-forwarding ssh-ed25519 ' + parts[1] + ' forkop-support-temporary\n';
    }
    if (after == before.data) return;

    let stage, tmp, error;
    try {
        if (after != '') {
            let temp = parent + '/.forkop-ssh.' + fs.readlink('/proc/self');
            if (!fs.mkdir(temp, 0700)) die('Cannot stage temporary SSH authorization');
            stage = temp;
            tmp = stage + '/authorized_keys';
            let file = fs.open(tmp, 'wx', 0600);
            if (!file) die('Cannot write temporary SSH authorization');
            let written = file.write(after);
            file.close();
            // Buffered write may report success even when close cannot flush to disk.
            if (written != length(after) || fs.readfile(tmp) !== after)
                die('Cannot write complete temporary SSH authorization');
        }

        let current = snapshot();
        if (!same_inode(dir_info, fs.stat(parent)) || current.data !== before.data ||
            ((current.info || before.info) && !same_file(current.info, before.info)))
            die('SSH authorization changed concurrently');
        if (!(tmp ? fs.rename(tmp, path) : fs.unlink(path)))
            die('Cannot update temporary SSH authorization');
    } catch (e) {
        error = e.message || 'Cannot update temporary SSH authorization';
    }
    if (tmp) fs.unlink(tmp);
    if (stage) fs.rmdir(stage);
    if (error != null) die(error);
}

// Keep the lock on the directory inode across rename and unlink. This serializes
// Forkop writers. Recheck the file immediately before publishing for other edits.
let dir = fs.open(parent, 'r');
if (!dir) die('Cannot access authorized_keys directory');
let info = fs.stat('/proc/self/fd/' + dir.fileno());
if (info?.type != 'directory' || !dir.lock('x') || !same_inode(info, fs.stat(parent)))
    die('Cannot lock authorized_keys directory');
update(info);
dir.close();
