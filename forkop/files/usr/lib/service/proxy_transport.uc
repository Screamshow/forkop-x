#!/usr/bin/env ucode
// Shared with ZMS: protect Connection transport without exempting Direct.
let fs = require("fs");
const GUARD = "meta mark & 0x02000000 == 0 ct mark & 0x02000000 == 0";
const TABLE = "forkop_proxy_transport";
const TABLE_OWNER = 'comment "Forkop proxy transport guard v1"';
const HOLD_OWNER = 'comment "Forkop proxy transport upgrade hold"';
const COMPONENTS = ["zapret", "zapret2"];
const UPGRADE_LOCK = (getenv("FORKOP_PROXY_TRANSPORT_RUN_DIR") || "/var/run") +
    "/forkop-proxy-transport-upgrade";
const ZAPRET_ROOT = getenv("FORKOP_ZAPRET_ROOT") || "/opt";
const HOLD_BASELINE = UPGRADE_LOCK + "/baseline.json";
function quote(s) { return "'" + replace(s, /'/g, "'\\''") + "'"; }
function capture(args) {
    let p = fs.popen(join(" ", map(args, quote)) + " 2>/dev/null", "r");
    if (!p) return { ok: false, output: "" };
    let output = p.read("all");
    return { ok: p.close() == 0, output };
}
function batch(text) {
    let p = capture(["mktemp"]); if (!p.ok) return false;
    let path = trim(p.output);
    let ok = fs.writefile(path, text) != null && capture(["nft", "-f", path]).ok;
    fs.unlink(path); return ok;
}
function file_hash(path) {
    let value = capture(["sha256sum", path]);
    let hash = split(trim(value.output), /[ \t]+/)[0];
    return value.ok && match(hash, /^[a-f0-9]{64}$/) ? hash : "";
}
function text_hash(text) {
    let allocated = capture(["mktemp"]); if (!allocated.ok) return "";
    let path = trim(allocated.output);
    if (fs.writefile(path, text) == null) { fs.unlink(path); return ""; }
    let hash = file_hash(path); fs.unlink(path); return hash;
}
function injected_rule(op) {
    return "\t# Forkop proxy transport NFQUEUE guard v1\n" +
        "\tlocal FORKOP_NFQ_GUARD=\n" +
        "\tcase \" $* \" in *\" queue \"*) FORKOP_NFQ_GUARD='" + GUARD + "' ;; esac\n" +
        "\tnft " + op + " rule inet $ZAPRET_NFT_TABLE $chain $FORKOP_NFQ_GUARD $FW_EXTRA_PRE \"$@\"";
}
function original_helper(text) {
    for (let op in ["add", "insert"])
        text = replace(text, injected_rule(op), "\tnft " + op + " rule inet $ZAPRET_NFT_TABLE $chain $FW_EXTRA_PRE \"$@\"");
    return text;
}
function helper_path(component) {
    let root = ZAPRET_ROOT + "/" + component;
    let path = root + "/common/nft.sh";
    for (let part in [root, root + "/common", path])
        if (fs.readlink(part) != null) return null;
    return path;
}
function binary_path(component) {
    return ZAPRET_ROOT + "/" + component + (component == "zapret" ? "/nfq/nfqws" : "/nfq2/nfqws2");
}
function replace_helper(path, updated) {
    let original = fs.lstat(path);
    if (original?.type != "file") die("Cannot stat zapret transport helper\n");
    let allocated = capture(["mktemp", path + ".forkop-new.XXXXXX"]);
    if (!allocated.ok) die("Cannot stage zapret transport helper\n");
    let stage = trim(allocated.output);
    if (fs.writefile(stage, updated) != length(updated) ||
        !fs.chown(stage, original.uid, original.gid) || !fs.chmod(stage, original.mode & 0777) ||
        !fs.rename(stage, path)) {
        fs.unlink(stage);
        die("Cannot replace zapret transport helper\n");
    }
}
function managed_manager() {
    let path = ZAPRET_ROOT + "/zapret-manager-luci/backend.sh";
    if (fs.readlink(ZAPRET_ROOT + "/zapret-manager-luci") != null || fs.readlink(path) != null) return false;
    let source = fs.readfile(path) || "";
    return match(source, /(^|\n)ZM_FLAVOR="forkop-five-section-v1"(\r?\n|$)/) != null &&
        match(source, /(^|\n)ZM_SCRIPT_URL="https:\/\/raw\.githubusercontent\.com\/Screamshow\/Zapret-Manager\/(refs\/heads\/)?main\/ZapretManager_LuCI\.sh"(\r?\n|$)/) != null;
}
function managed_core(component) {
    if (!managed_manager()) return false;
    let binary = binary_path(component);
    let helper = helper_path(component);
    if (helper == null || fs.readlink(fs.dirname(binary)) != null || fs.readlink(binary) != null) return false;
    let binary_hash = file_hash(binary), source = fs.readfile(helper);
    if (binary_hash == "" || source == null) return false;
    let base_hash = text_hash(original_helper(source));
    let receipt = null;
    try { receipt = json(fs.readfile(ZAPRET_ROOT + "/zapret-manager-luci/state/transport-ownership/" + component + ".json")); } catch(e) {}
    if (type(receipt) == "object" && receipt.schema == 1 && receipt.owner == "forkop-zms-v1" &&
        receipt.component == component && receipt.binary_sha256 == binary_hash &&
        (receipt.helper_sha256 == base_hash || receipt.helper_sha256 == text_hash(source))) return true;
    // Conservative legacy recognition: our published r100 ARM packages plus
    // exact producer/binary hashes and our manager contract. Generic upstream
    // packages, directory names and version matches alone are not ownership.
    let legacy = component == "zapret" ? {
        version:"72.20260307-r100",
        binary:"9688b545c810a942824026449b156db8eebac838e3618125f818302815245214",
        helper:"3474434485a677785efd62053e95baaadbcc32b0aaaad58c952e7dea093fb4ba"
    } : {
        version:"1.0.5.2-r100",
        binary:"36be8acaf41758f81fc213f70337c47622911711bfd047feab9b3ff659cab9e1",
        helper:"5d726b060c6d2af150c1d486d16591dcd00297a0effe56cb4aa0f73aaa9090c8"
    };
    let installed = capture(["apk", "info", "-v", component]);
    return binary_hash == legacy.binary && base_hash == legacy.helper && installed.ok &&
        index(split(trim(installed.output), "\n"), component + "-" + legacy.version) >= 0;
}
function unowned_producer(component) {
    let binary = binary_path(component), helper = helper_path(component);
    if (helper == null || fs.readlink(fs.dirname(binary)) != null) return "unproven";
    let hashes = [];
    for (let path in [binary, helper]) {
        let stat = fs.lstat(path);
        if (stat == null) {
            push(hashes, "absent");
            continue;
        }
        let hash = stat.type == "file" ? file_hash(path) : "";
        if (hash == "") return "unproven";
        push(hashes, join(":", [stat.inode, stat.ctime, hash]));
    }
    return hashes[0] == "absent" && hashes[1] == "absent" ? "absent" : "foreign:" + join(":", hashes);
}
function guarded_helper(text) {
    if (index(text, "# Forkop proxy transport NFQUEUE guard v1") >= 0) {
        for (let op in ["add", "insert"])
            if (index(text, injected_rule(op)) < 0)
                die("Incomplete zapret transport guard; refusing unprotected startup\n");
        return text;
    }
    for (let op in ["add", "insert"]) {
        let line = "\tnft " + op + " rule inet $ZAPRET_NFT_TABLE $chain $FW_EXTRA_PRE \"$@\"";
        if (index(text, line) < 0) die("Unsupported zapret nft helper; refusing unprotected startup\n");
        text = replace(text, line, injected_rule(op));
    }
    return text;
}
function queue_rule_updates(text, table, remove_guard) {
    let chain = "", commands = "";
    for (let raw in split(text, "\n")) {
        let line = trim(raw), found = match(line, /^chain ([A-Za-z0-9_]+) \{/);
        if (found) { chain = found[1]; continue; }
        if (!match(line, /(^|[ \t])queue([ \t]|$)/)) continue;
        let guard = match(line, /^meta mark & 0x02000000 == (0x00000000|0) ct mark & 0x02000000 == (0x00000000|0) /);
        if ((guard != null) != remove_guard) continue;
        let handle = match(line, / # handle ([0-9]+)$/);
        if (chain == "" || !handle) die("Cannot guard zapret queue rule\n");
        let rule = replace(line, / # handle [0-9]+$/, "");
        commands += "replace rule inet " + table + " " + chain + " handle " + handle[1] + " " +
            (remove_guard ? substr(rule, length(guard[0])) : GUARD + " " + rule) + "\n";
    }
    return commands;
}
function owner_identity(pid) {
    if (!match(pid, /^[1-9][0-9]*$/)) return null;
    let stat = fs.readfile("/proc/" + pid + "/stat");
    if (stat == null) return null;
    let fields = split(substr(trim(stat), rindex(stat, ") ") + 2), " ");
    if (fields[0] == "Z" || fields[0] == "X" || !match(fields[19] || "", /^[0-9]+$/)) return null;
    return pid + ":" + fields[19];
}
function recorded_owner() {
    return trim(fs.readfile(UPGRADE_LOCK + "/owner") || "");
}
function owner_active(owner) {
    return owner_identity(split(owner, ":")[0]) == owner;
}
function clear_owner() {
    fs.unlink(HOLD_BASELINE);
    fs.unlink(UPGRADE_LOCK + "/owner");
    fs.rmdir(UPGRADE_LOCK);
}
function list_table(table) {
    let result = capture(["nft", "-a", "list", "table", "inet", table]);
    if (result.ok) return result.output;
    let tables = capture(["nft", "list", "tables"]);
    if (!tables.ok || index(split(trim(tables.output), "\n"), "table inet " + table) >= 0)
        die("Cannot inspect " + table + " transport rules\n");
    return null;
}
function owns_table(text) {
    return index(map(split(text, "\n"), line => trim(line)), TABLE_OWNER) >= 0;
}
function has_upgrade_chain(text) {
    return match(text || "", /(^|\n)[ \t]*chain upgrade \{/) != null;
}
function has_upgrade_hold(text) {
    return index(text || "", HOLD_OWNER) >= 0;
}
function read_hold_baseline() {
    // Older versions only recorded the owner. An unknown baseline cannot
    // establish that an installed producer predated the interrupted upgrade.
    let baseline;
    try { baseline = json(fs.readfile(HOLD_BASELINE)); } catch (e) {}
    return baseline?.schema == 1 && type(baseline.components) == "object" ? baseline.components : {};
}
const REMOVE_HOLD = "flush chain inet " + TABLE + " upgrade\n" +
    "delete chain inet " + TABLE + " upgrade\n";

function prepare(recover_orphan, releasing) {
    // Patch the supported producer before it can recreate any queue rules.
    // Write atomically; never truncate the script of a concurrently starting service.
    let owner = recorded_owner();
    let existing = list_table(TABLE);
    if (existing != null && !owns_table(existing))
        die("Refusing to overwrite a foreign proxy transport table\n");
    let orphan = recover_orphan && !owner_active(owner) && (has_upgrade_chain(existing) || fs.stat(UPGRADE_LOCK) != null);
    let baseline = (releasing || orphan) && has_upgrade_hold(existing) ? read_hold_baseline() : null;
    let commands = (existing == null ? "add table inet " + TABLE + " { " + TABLE_OWNER + "; }\n" : "") +
        (existing == null ? "add chain inet " + TABLE + " output { type filter hook output priority -151; policy accept; }\n" :
            "flush chain inet " + TABLE + " output\n") +
        "add rule inet " + TABLE + " output ct direction original meta mark & 0x08000000 != 0 meta mark & 0x02000000 == 0 ct mark set ct mark & 0xfdffffff\n" +
        "add rule inet " + TABLE + " output meta mark & 0x02000000 != 0 ct mark set ct mark | 0x02000000\n";

    for (let component in COMPONENTS) {
        if (managed_core(component)) {
            let path = helper_path(component), original = fs.readfile(path);
            if (original == null) die("Cannot read zapret transport helper\n");
            let updated = guarded_helper(original);
            if (updated != original) replace_helper(path, updated);
            let rules = list_table(component);
            if (rules != null) commands += queue_rule_updates(rules, component, false);
        } else if (baseline != null) {
            let current = unowned_producer(component);
            if (index(current, "foreign:") == 0 && current == baseline[component]) continue;
            if (current != "absent")
                die("Cannot recover zapret upgrade: " + component + " producer ownership is unverified\n");
            let rules = list_table(component);
            if (rules != null && queue_rule_updates(rules, component, false) != "")
                die("Cannot recover zapret upgrade: an unowned queue is unprotected\n");
        }
    }
    if (orphan && has_upgrade_chain(existing))
        commands += REMOVE_HOLD;
    if (!batch(commands)) die("Cannot apply proxy transport protection\n");
    if (orphan) clear_owner();
}
function hold(pid) {
    let owner = owner_identity(pid);
    if (owner == null) die("Invalid or inactive upgrade owner\n");
    let previous = recorded_owner();
    if (previous != owner && owner_active(previous))
        die("Another zapret upgrade holds the transport guard\n");
    if (!fs.mkdir(UPGRADE_LOCK, 0700) && fs.lstat(UPGRADE_LOCK)?.type != "directory")
        die("Cannot create zapret upgrade guard lock\n");
    let existing = list_table(TABLE), baseline = {};
    if (existing != null && !owns_table(existing))
        die("Refusing to overwrite a foreign proxy transport table\n");
    if (has_upgrade_hold(existing)) {
        // A retry can take over the hold, but it must keep the original
        // baseline, including a conservative unknown one from older Forkop.
        baseline = read_hold_baseline();
    } else {
        for (let component in COMPONENTS)
            baseline[component] = managed_core(component) ? "managed" : unowned_producer(component);
    }
    let saved = sprintf("%J", { schema: 1, components: baseline });
    if (fs.writefile(HOLD_BASELINE, saved) != length(saved))
        die("Cannot record zapret upgrade producer baseline\n");
    if (fs.writefile(UPGRADE_LOCK + "/owner", owner) != length(owner))
        die("Cannot record zapret upgrade guard owner\n");
    prepare(false);
    let exists = has_upgrade_chain(existing);
    let commands = (exists ? "flush chain inet " + TABLE + " upgrade\n" :
        "add chain inet " + TABLE + " upgrade { type filter hook output priority -152; policy accept; }\n") +
        "add rule inet " + TABLE + " upgrade meta mark & 0x02000000 != 0 counter drop " + HOLD_OWNER + "\n";
    if (!batch(commands)) die("Cannot hold protected transport during zapret package replacement\n");
}
function release(pid) {
    let owner = owner_identity(pid);
    let previous = recorded_owner();
    let existing = list_table(TABLE);
    if (owner != null && previous == "" && !has_upgrade_chain(existing)) return;
    if (previous != owner)
        die("Zapret upgrade guard owner mismatch\n");
    // Repair the producer and its live queues before unblocking transport.
    // A failed upgrade/unknown rule format leaves the hold in place.
    prepare(false, true);
    if (has_upgrade_chain(existing) && !batch(REMOVE_HOLD)) die("Cannot release zapret upgrade guard\n");
    clear_owner();
}
function remove_protection() {
    if (owner_active(recorded_owner()))
        die("A zapret upgrade holds the transport guard; retry removal after it finishes\n");
    let existing = list_table(TABLE);
    let commands = "";
    for (let component in COMPONENTS) {
        let path = helper_path(component);
        if (path == null || fs.lstat(path)?.type != "file") continue;
        let source = fs.readfile(path);
        if (source == null) die("Cannot read zapret transport helper\n");
        let restored = original_helper(source);
        if (existing != null && owns_table(existing) && managed_core(component)) {
            let rules = list_table(component);
            if (rules != null) commands += queue_rule_updates(rules, component, true);
        }
        if (source != restored) replace_helper(path, restored);
    }
    if (existing != null && owns_table(existing)) commands += "delete table inet " + TABLE + "\n";
    if (commands != "" && !batch(commands)) die("Cannot remove proxy transport protection\n");
    clear_owner();
}

if (ARGV[0] == "guard-helper-fixture") print(guarded_helper(fs.readfile(ARGV[1])));
else if (ARGV[0] == "guard-rules-fixture") print(queue_rule_updates(fs.readfile(ARGV[1]), "zapret", false));
else if (ARGV[0] == "locked-operation") {
    if (ARGV[1] == "prepare") prepare(true);
    else if (ARGV[1] == "recover") {
        if (fs.stat(UPGRADE_LOCK) != null && !owner_active(recorded_owner()))
            prepare(true);
    }
    else if (ARGV[1] == "hold") hold(ARGV[2] || "");
    else if (ARGV[1] == "release") release(ARGV[2] || "");
    else if (ARGV[1] == "remove") remove_protection();
    else die("Expected prepare, recover, hold, release or remove\n");
} else {
    // Keep a permanent flock inode to serialize owner recovery with new holds.
    let lock = 'umask 077; exec 9>>"$1.guard" || exit 1\n' +
        'if command -v flock >/dev/null 2>&1; then set_flock() { flock "$@"; }; else set_flock() { busybox flock "$@"; }; fi\n' +
        'if [ "$4" = recover ]; then set_flock -nx 9 || exit 75; else set_flock -x 9 || exit 1; fi\n' +
        'shift; exec ucode "$@"';
    exit(system(["sh", "-c", lock, "forkop-proxy-transport", UPGRADE_LOCK, sourcepath(0), "locked-operation", ...ARGV]));
}
