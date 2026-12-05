let fs = require("fs");

const ROOT = "/sys/fs/cgroup";

function process_cgroup(pid) {
    for (let line in split(fs.readfile("/proc/" + pid + "/cgroup") || "", "\n")) {
        let value = match(line, /^[0-9]+::((\/[A-Za-z0-9_.@:-]+){2,})$/);
        if (value)
            return value[1];
    }
    return "";
}

function dedicated_cgroup(path, owns_pid) {
    if (!path)
        return false;
    let pending = [ ROOT + path ];
    let found = false;
    while (length(pending)) {
        let group = pop(pending);
        let pids = fs.readfile(group + "/cgroup.procs");
        let entries = fs.lsdir(group);
        if (pids == null || entries == null)
            return false;
        // The socket expression also matches descendants of this group.
        for (let pid in split(trim(pids), /[\r\n]+/)) {
            if (!pid)
                continue;
            if (!match(pid, /^[0-9]+$/) || !owns_pid(pid))
                return false;
            found = true;
        }
        for (let entry in entries)
            if (entry != "." && entry != ".." && fs.lstat(group + "/" + entry)?.type == "directory")
                push(pending, group + "/" + entry);
    }
    return found;
}

function inode(path) {
    return fs.stat(ROOT + path)?.inode;
}

return { process_cgroup, dedicated_cgroup, inode };
