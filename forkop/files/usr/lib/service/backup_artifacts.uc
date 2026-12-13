#!/usr/bin/env ucode

let fs = require("fs");
let common = require("core.common");
let xrust = require("xrust.binary");

const TMP_XRUST = getenv("TMP_XRUST_FOLDER") || getenv("TMP_SING_BOX_FOLDER") || "/tmp/xrust";
const RUN = getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop";
const GENERATION = getenv("FORKOP_RUNTIME_LIST_GENERATION_DIR") || TMP_XRUST + "/list-generation";
const PERSISTENT = getenv("FORKOP_PERSISTENT_LIST_CACHE_DIR") || "/etc/forkop/list-cache";
const RULESETS = getenv("FORKOP_RULESET_CACHE_DIR") || "/etc/forkop/ruleset-cache";
const RULESETS_RUNTIME = getenv("FORKOP_RULESET_RUNTIME_CACHE_DIR") || "/tmp/xrust/ruleset-cache";
const LIST_DIRECTORIES = {
    materialized: getenv("TMP_RULESET_FOLDER") || TMP_XRUST + "/rulesets",
    active: GENERATION,
    previous_active: GENERATION + ".previous",
    persistent: PERSISTENT,
    previous_persistent: PERSISTENT + ".previous"
};
const LIST_FILES = {
    update_timestamp: getenv("FORKOP_LIST_UPDATE_STATE_FILE") || PERSISTENT + "/last-success.timestamp",
    update_runtime_timestamp: getenv("FORKOP_LIST_UPDATE_RUNTIME_STATE_FILE") || RUN + "/list-update-last-success.timestamp",
    update_signature: getenv("FORKOP_LIST_UPDATE_RUNTIME_SIGNATURE_FILE") || RUN + "/list-update-signature",
    update_reload: getenv("FORKOP_LIST_UPDATE_RELOAD_FILE") || RUN + "/list-update.reload",
    list_manifest: getenv("FORKOP_PERSISTENT_LIST_CACHE_MANIFEST") || PERSISTENT + "/manifest.json",
    ruleset_manifest: getenv("FORKOP_RULESET_CACHE_MANIFEST") || RULESETS + "/manifest.json",
    ruleset_applied: RULESETS + "/applied.json",
    ruleset_guard: RULESETS_RUNTIME + "/guard.json",
    ruleset_runtime_manifest: getenv("FORKOP_RULESET_RUNTIME_MANIFEST") || "/var/run/forkop/ruleset-cache-runtime.json"
};
const RULESET_DIRECTORIES = { rulesets: RULESETS, rulesets_runtime: RULESETS_RUNTIME };

function run(args) {
    return system([ "sh", "-c", 'exec "$@" </dev/null >/dev/null 2>&1', "forkop-backup", ...args ]) == 0;
}

function ensure_parent(path) {
    return run([ "mkdir", "-p", "--", substr(path, 0, rindex(path, "/")) || "/" ]);
}

function with_cache_lock(path, action) {
    if (!ensure_parent(path))
        return false;
    let handle = fs.open(path, "a");
    if (!handle)
        return false;
    let result = false;
    try { result = handle.lock("x") && action(); }
    catch (e) {}
    handle.close();
    return result;
}

function with_cache_locks(action) {
    return with_cache_lock(GENERATION + ".guard", () =>
        with_cache_lock(RULESETS_RUNTIME + "/.lock", action));
}

function copy(source, target, type) {
    let stat = fs.lstat(source);
    return !stat || (stat.type == type && run([ "cp", type == "directory" ? "-Rp" : "-p", "--", source, target ]));
}

function remove(path, type) {
    let stat = fs.lstat(path);
    return !stat || (stat.type == type &&
        (type == "directory" ? run([ "rm", "-rf", "--", path ]) : fs.unlink(path)));
}

function temporary_file(target) {
    let template = "'" + replace(target + ".forkop-backup.XXXXXX", /'/g, "'\\''") + "'";
    let pipe = fs.popen("mktemp " + template + " 2>/dev/null", "r");
    if (!pipe)
        return "";
    let path = trim(pipe.read("all") || "");
    return pipe.close() == 0 ? path : "";
}

function restore_file(snapshot, target) {
    let original = fs.lstat(snapshot);
    if (!original)
        return remove(target, "file");
    let current = fs.lstat(target);
    if (original.type != "file" || (current && current.type != "file") || !ensure_parent(target))
        return false;
    let staged = temporary_file(target);
    if (!staged)
        return false;
    let restored = copy(snapshot, staged, "file") && fs.rename(staged, target);
    if (!restored)
        fs.unlink(staged);
    return restored;
}

function restore_directory(snapshot, target) {
    let staged = target + ".forkop-backup-restore";
    let displaced = staged + ".previous";
    // Both names belong to this transaction under the runtime lock. Recovery
    // can restart after either rename because the original snapshot is kept.
    if (!remove(staged, "directory") || !remove(displaced, "directory"))
        return false;
    if (!fs.lstat(snapshot))
        return remove(target, "directory");
    let current = fs.lstat(target);
    if (fs.lstat(snapshot)?.type != "directory" || (current && current.type != "directory") ||
        !ensure_parent(target) || !copy(snapshot, staged, "directory"))
        return false;
    if (current && !fs.rename(target, displaced))
        return false;
    if (!fs.rename(staged, target)) {
        if (current)
            fs.rename(displaced, target);
        return false;
    }
    return remove(displaced, "directory");
}

function ruleset_files(directory) {
    return filter(fs.lsdir(directory) || [], name =>
        match(name, /^([0-9a-f]{12}(-[0-9a-f]{64})?\.(json|srs)(\.validated)?|empty-[0-9a-f]{12}\.json)$/) != null);
}

function snapshot_lists(root) {
    for (let name, path in LIST_DIRECTORIES)
        if (!copy(path, root + "/" + name, "directory"))
            return false;
    for (let name, path in LIST_FILES)
        if (!copy(path, root + "/" + name, "file"))
            return false;
    for (let name, directory in RULESET_DIRECTORIES) {
        let stage = root + "/" + name;
        if (!fs.mkdir(stage, 0700))
            return false;
        for (let file in ruleset_files(directory))
            if (!copy(directory + "/" + file, stage + "/" + file, "file"))
                return false;
    }
    return true;
}

function restore_lists(root) {
    // An unpublished generation has no recovery value. Leaving a candidate's
    // stage behind would let the next update read files from the wrong import.
    if (!remove(GENERATION + ".stage", "directory") || !remove(PERSISTENT + ".stage", "directory"))
        return false;
    for (let name, path in LIST_DIRECTORIES)
        if (!restore_directory(root + "/" + name, path))
            return false;
    for (let name, directory in RULESET_DIRECTORIES) {
        let stage = root + "/" + name;
        if (fs.lstat(stage)?.type != "directory")
            return false;
        let saved = ruleset_files(stage);
        for (let file in ruleset_files(directory))
            if (index(saved, file) < 0 && !remove(directory + "/" + file, "file"))
                return false;
        // Keep the cache directory and its .lock inode in place so in-flight
        // refreshers still use the same guard.
        for (let file in saved)
            if (!restore_file(stage + "/" + file, directory + "/" + file))
                return false;
    }
    for (let name, path in LIST_FILES)
        if (!restore_file(root + "/" + name, path))
            return false;
    return true;
}

function snapshot(root, current, candidate) {
    if (!root || !current || !candidate || substr(candidate, 0, 1) != "/")
        return false;
    let applied = split(fs.readfile(xrust.APPLIED_CONFIG_PATH_FILE) || "", "\n")[0] || xrust.CONFIG_PATH;
    // A settings edit whose runtime reload is still pending has a different
    // destination. Let that edit settle before taking a rollback snapshot.
    if (applied != current)
        return false;
    let destination = current == candidate ? "" : candidate;
    return fs.mkdir(root, 0700) && (!destination || copy(destination, root + "/destination", "file")) &&
        with_cache_locks(() => snapshot_lists(root)) &&
        common.write_private_json_file(root + "/state.json", { version: 1, destination }) != null;
}

let mode = ARGV[0];
let root = ARGV[1];
if (mode == "snapshot")
    exit(snapshot(root, ARGV[2], ARGV[3]) ? 0 : 1);
let state = root ? common.read_json_file(root + "/state.json") : null;
if (state?.version != 1 || type(state.destination) != "string")
    exit(1);
if (mode == "restore-lists")
    exit(with_cache_locks(() => restore_lists(root)) ? 0 : 1);
if (mode == "restore-destination")
    exit((!state.destination || restore_file(root + "/destination", state.destination)) ? 0 : 1);
exit(1);
