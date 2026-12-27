// Never infer the active group from ordering. Only an owned live selector
// can authorize a new omission. A rebuild can reuse the same choice solely
// for the accepted input, including source bytes, filters and private pins.
let fs = require("fs");
let common = require("core.common");
let connections = require("config.connections");
let sources = require("subscription.source_cache");
let hash = require("xrust.rulesets").hash12;
const config = getenv("FORKOP_CONFIG_NAME") || "forkop";
const cache = getenv("FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR") || "/etc/forkop/subscription-cache";
const tmp = getenv("TMP_XRUST_FOLDER") || getenv("TMP_SING_BOX_FOLDER") || "/tmp/xrust";
const runtime = getenv("TMP_SUBSCRIPTION_FOLDER") || tmp + "/subscriptions";
const transaction = runtime + "/.update-rollback";
const sections = getenv("FORKOP_SECTION_CACHE_DIR") ||
    (getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop") + "/section-cache";
const marker = cache + "/.priority-omissions";
const pending = transaction + "/.priority-omissions";
const snapshot = getenv("FORKOP_REFRESH_SELECTORS") || "";
const offline = getenv("FORKOP_RECHECK_PRIORITY_CACHE") == "1";
let permits = {};

// UCI bookkeeping (.index etc.) and object key order are not policy.
function canonical(value) {
    if (type(value) == "array")
        return map(value, canonical);
    if (type(value) != "object")
        return value;
    let result = {};
    for (let key in sort(keys(value)))
        if (substr(key, 0, 1) != ".")
            result[key] = canonical(value[key]);
    return result;
}

function group_policy(section, cursor, group) {
    let params = [ section[".name"], group, connections.priority_group_settings(section, group) ];
    for (let url in connections.subscription_urls(section))
        push(params, [ url, connections.subscription_url_settings(section, url) ]);
    for (let level in connections.priority_levels(group))
        push(params, [ level, cursor.get_all(config, level) ]);
    return hash(sprintf("%J", canonical(params)));
}

// Include legacy filters inherited from the parent and child source settings.
function urltest_policy(section, id) {
    let params = [ section[".name"], section, id, connections.urltest_settings(section, id) ];
    for (let url in connections.subscription_urls(section))
        push(params, [ url, connections.subscription_url_settings(section, url) ]);
    return hash(sprintf("%J", canonical(params)));
}

function identity(section, cursor, bindings, missing) {
    let urls = [], revisions = {}, omitted = {};
    for (let i, url in connections.subscription_urls(section)) {
        let source = section[".name"] + "-subscription-" + (i + 1);
        let revision = sources.revision(runtime, source);
        if (revision == null)
            return null;
        revisions[source] = revision;
        push(urls, [ url, connections.subscription_url_settings(section, url) ]);
    }
    if (!length(urls))
        return null;
    let parts = [ section, bindings, urls ];
    for (let item in missing)
        if (item.kind == "URLTest")
            omitted[item.missing] = urltest_policy(section, item.group_id);
    for (let id in connections.urltests(section))
        push(parts, [ id, connections.urltest_settings(section, id) ]);
    for (let group in connections.priority_groups(section)) {
        let policy = group_policy(section, cursor, group);
        push(parts, [ group, policy ]);
        for (let item in missing)
            if (item.kind != "URLTest" && item.group_id == group)
                omitted[item.missing] = policy;
    }
    return { signature: hash(sprintf("%J", canonical([ parts, omitted ]))), revisions, omitted };
}

function unchanged(saved, id) {
    return saved?.signature === id.signature &&
        sprintf("%J", saved.revisions) == sprintf("%J", id.revisions);
}

// Never transfer an approval to an arbitrary replacement feed. For an
// offline candidate, reconstruct the accepted input from the rollback
// journal. Only this transaction's new bytes may differ.
function renewing(saved, id) {
    if (saved?.signature !== id.signature)
        return false;
    for (let source, current in id.revisions) {
        let previous = fs.stat(transaction + "/" + source + ".json")
            ? sources.revision(transaction, source)
            : fs.stat(transaction + "/" + source + ".absent") ? "" : current;
        if (previous == null || previous !== saved.revisions?.[source])
            return false;
    }
    return true;
}

function approved(section, cursor, bindings, parent, missing, usable) {
    let id = identity(section, cursor, bindings, missing);
    if (!id)
        return null;
    let saved = common.read_json_file(marker)?.[parent];
    let selected;
    if (offline) {
        if (!renewing(saved, id))
            return null;
        selected = saved.selected;
    }
    else if (snapshot != "") {
        selected = common.read_json_file(snapshot)?.[parent];
        let groups = common.read_json_file(snapshot + ".groups")?.[parent];
        if (type(groups) != "array")
            return null;
        let applied = common.read_json_file(sections + "/" + section[".name"] + ".json");
        let refreshed = false;
        for (let url in connections.subscription_urls(section))
            if (fs.stat(transaction + "/" + section[".name"] + "." + hash(url) + ".timestamp"))
                refreshed = true;
        for (let tag, key in id.omitted) {
            // A pending configuration edit (or a new group) is not a feed
            // failure. Require evidence from the previously applied policy.
            if (index(groups, tag) >= 0) {
                let policy = applied?.priorityGroups?.[tag]?.refreshPolicy ?? applied?.urltestGroups?.[tag]?.refreshPolicy;
                if (!refreshed || policy !== key)
                    return null;
            }
            else if (saved?.omitted?.[tag] !== key)
                return null;
        }
        if (!refreshed && (saved?.selected !== selected || !unchanged(saved, id)))
            return null;
    }
    else {
        if (!unchanged(saved, id))
            return null;
        selected = saved.selected;
    }
    if (type(selected) != "string" || index(usable, selected) < 0)
        return null;
    permits[parent] = { ...id, selected };
    return selected;
}

function stage(dir) {
    if (!offline && snapshot == "") {
        // A normal rebuild can revoke, never grant. Apply the revocation
        // only when its section cache is actually published, not on preview.
        if (!fs.stat(marker))
            return true;
        let old = common.object_or_empty(common.read_json_file(marker));
        let remove = filter(keys(old), parent => !permits[parent]);
        return !length(remove) || common.write_private_json_file(dir + "/.retire-priority", remove) != null;
    }
    // A successful live or offline generation also attests an empty
    // omission set. Never recheck a validated candidate after runtime ACK.
    if (!offline && !length(keys(permits)) && !fs.stat(marker) && !fs.stat(transaction))
        return true;
    return common.secure_private_dir(transaction) &&
        common.write_private_json_file(pending + ".new", permits) != null &&
        fs.rename(pending + ".new", pending);
}

// A manual selection can change between the probe and the backup for HUP.
function matches(current) {
    if (!fs.stat(pending))
        return true;
    let staged = common.read_json_file(pending);
    if (type(staged) != "object")
        return false;
    for (let parent, permit in staged)
        if (type(permit?.selected) != "string" || current?.[parent] !== permit.selected)
            return false;
    return true;
}

function publish(next) {
    if (!length(keys(next)))
        return !fs.stat(marker) || fs.unlink(marker);
    if (fs.readfile(marker) === sprintf("%J\n", next))
        return true;
    return common.secure_private_dir(cache) &&
        common.write_private_json_file(marker + ".new", next) != null &&
        fs.rename(marker + ".new", marker);
}

function retire(dir) {
    let path = dir + "/.retire-priority";
    if (!fs.stat(path))
        return true;
    let remove = common.read_json_file(path);
    if (type(remove) != "array")
        return false;
    let next = common.object_or_empty(common.read_json_file(marker));
    for (let parent in remove)
        delete next[parent];
    return publish(next);
}

// A stopped service, a deferred reload or metadata-only changes may
// bypass the live probe. Check before writing the irrevocable .commit.
function needs_recheck(sections_to_check) {
    if (fs.stat(pending))
        return false;
    // A prior permit is not a prerequisite: the first disappearance of
    // a managed group may otherwise put an unbootable cache on flash.
    for (let section in sections_to_check) {
        if (!length(connections.priority_groups(section)) && !length(connections.urltests(section)))
            continue;
        let rule = section[".name"];
        if (fs.stat(transaction + "/" + rule + ".filters"))
            return true;
        for (let i, url in connections.subscription_urls(section)) {
            let source = rule + "-subscription-" + (i + 1);
            let path = transaction + "/" + source;
            if (fs.stat(path + ".json")) {
                let previous = sources.revision(transaction, source);
                if (previous == null || sources.revision(runtime, source) !== previous)
                    return true;
            }
            else if (fs.stat(path + ".absent") && fs.stat(runtime + "/" + source + ".json"))
                return true;
        }
    }
    if (!fs.stat(marker))
        return false;
    let accepted = common.read_json_file(marker);
    if (type(accepted) != "object")
        return true;
    for (let parent, saved in accepted)
        for (let source, revision in common.object_or_empty(saved.revisions)) {
            let rule = replace(source, /-subscription-[0-9]+$/, "");
            if (fs.stat(transaction + "/" + rule + ".filters") ||
                ((fs.stat(transaction + "/" + source + ".json") ||
                  fs.stat(transaction + "/" + source + ".absent")) &&
                 sources.revision(runtime, source) !== revision))
                return true;
        }
    return false;
}

function commit() {
    if (!fs.stat(pending))
        return true;
    let staged = common.read_json_file(pending);
    return type(staged) == "object" && publish(staged);
}

return { group_policy, urltest_policy, approved, stage, matches, needs_recheck, commit, retire };
