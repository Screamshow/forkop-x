#!/usr/bin/env ucode

let fs = require("fs");
let uci = require("uci");
let common = require("core.common");
let constants = require("core.constants");
let cache_identity = require("xrust.cache_identity");

const FORMAT = "forkop-x-backup";
const SCHEMA = 1;
const MAX_BACKUP = 8 * 1024 * 1024;
const MAX_CONFIG = 1024 * 1024;
const MAX_ASSET = 2 * 1024 * 1024;
const MAX_ASSETS = 4 * 1024 * 1024;
const MAX_BINDINGS = 512 * 1024;
const ASSET_URI = "forkop-asset:";
const ASSET_ROOTS = [ "/etc/forkop/backup-assets/", "/etc/forkop/lists/", "/etc/forkop/rulesets/" ];
const RULE_LISTS = {
    domain_ip_lists: [ "lst" ],
    rule_set: [ "json", "srs" ],
    rule_set_with_subnets: [ "json", "srs" ],
    remote_domain_lists: [ "lst", "json", "srs" ],
    remote_subnet_lists: [ "lst", "json", "srs" ]
};
const JSON_OUTBOUNDS = [ "outbound_json", "outbound_jsons", "native_tunnel_profile" ];
const EXTERNAL_FILE_FIELDS = [ "certificate_path", "client_certificate_path", "client_key_path",
    "key_path", "private_key_path", "static_key_path", "mca_certificate_path", "mca_key_path",
    "config_path", "protect_path", "state_directory" ];

function error(reason) {
    return { ok: false, reason };
}

function identifier(value) {
    return type(value) == "string" && match(value, /^[A-Za-z0-9_][A-Za-z0-9_-]{0,127}$/) != null;
}

function version(value) {
    return value == "dev" || (type(value) == "string" && match(value, /^[0-9][A-Za-z0-9.+_-]{0,63}$/) != null);
}

function bounded_string(value, limit) {
    return type(value) == "string" && length(value) <= limit && index(value, "\x00") < 0;
}

function starts_with(value, prefix) {
    return substr(value, 0, length(prefix)) == prefix;
}

function path_parts(path, input) {
    if (!bounded_string(path, 512) || !starts_with(path, "/"))
        return null;
    let parts = split(substr(path, 1), "/");
    for (let part in parts)
        if (part == "" || part == "." || part == ".." ||
            (input ? match(part, /[[:cntrl:]]/) != null : match(part, /^[A-Za-z0-9._-]+$/) == null))
            return null;
    return parts;
}

// Every existing ancestor must be a real root-owned directory. The sticky
// system temporary directory can contain a root-owned private work directory.
function safe_path(path, kind, allow_missing, input) {
    let parts = path_parts(path, input);
    if (parts == null)
        return false;
    let prefix = "";
    for (let i = 0; i < length(parts); i++) {
        prefix += "/" + parts[i];
        let info = fs.lstat(prefix);
        if (info == null)
            return allow_missing;
        let final = i == length(parts) - 1;
        if (info.uid != 0 || info.type != (final ? kind : "directory"))
            return false;
        if ((info.mode & 0022) != 0 && !(prefix == "/tmp" && (info.mode & 01000) != 0))
            return false;
        if (final && kind == "file" && info.nlink != null && info.nlink != 1)
            return false;
    }
    return true;
}

function private_stage(path) {
    return safe_path(path, "directory", false) && (fs.lstat(path).mode & 0777) == 0700;
}

function read_bounded(path, limit, input) {
    if (!safe_path(path, "file", false, input))
        return null;
    let before = fs.lstat(path);
    if (before == null || before.size > limit)
        return null;
    let file = fs.open(path, "r");
    if (file == null)
        return null;
    let data = file.read(limit + 1);
    file.close();
    let after = fs.lstat(path);
    if (before.size == 0 && data == null)
        data = "";
    return type(data) == "string" && length(data) == before.size &&
        after?.type == "file" && before.inode == after.inode && before.size == after.size &&
        before.mtime == after.mtime && before.ctime == after.ctime ? data : null;
}

function input_file_path(path) {
    if (!bounded_string(path, 512) || path == "")
        return null;
    if (!starts_with(path, "/")) {
        let cwd = fs.readlink("/proc/self/cwd");
        if (cwd == null)
            return null;
        path = cwd + "/" + path;
    }
    return "/" + join("/", filter(split(path, "/"), part => part != "" && part != "."));
}

function parse(value) {
    try { return json(value); } catch (e) { return null; }
}

function read_config(config_dir, delta_dir) {
    let cursor = uci.cursor(config_dir, delta_dir, "");
    if (!cursor.load("forkop"))
        return null;
    let config = [];
    cursor.foreach("forkop", null, function(section) {
        let options = [];
        for (let name, value in section)
            if (!starts_with(name, "."))
                push(options, { name, value });
        push(config, { name: section[".name"], type: section[".type"],
            anonymous: section[".anonymous"] === true, options });
        return length(config) <= 1024;
    });
    return config;
}

function config_index(config) {
    if (type(config) != "array" || length(config) > 1024)
        return null;
    let by_name = {};
    let size = 0;
    for (let section in config) {
        if (type(section) != "object" || !identifier(section.name) || !identifier(section.type) ||
            type(section.anonymous) != "bool" || by_name[section.name] != null ||
            type(section.options) != "array" || length(section.options) > 256)
            return null;
        let options = {};
        for (let item in section.options) {
            if (type(item) != "object" || !identifier(item.name) || options[item.name] != null)
                return null;
            let values = type(item.value) == "array" ? item.value : [ item.value ];
            if (length(values) == 0 || length(values) > 4096)
                return null;
            for (let value in values) {
                if (!bounded_string(value, MAX_CONFIG))
                    return null;
                size += length(item.name) + length(value) + 12;
            }
            options[item.name] = item.value;
        }
        size += length(section.name) + length(section.type) + 12;
        if (size > MAX_CONFIG)
            return null;
        by_name[section.name] = { type: section.type, options };
    }
    return by_name.settings?.type == "settings" ? by_name : null;
}

function safe_runtime_paths(settings) {
    let config = settings.config_path ?? "/etc/xrust/config.json";
    let cache = settings.cache_path ?? "/tmp/xrust/cache.db";
    let workdir = settings.xrust_workdir ?? "/usr/share/xrust";
    return type(config) == "string" &&
        match(config, /^\/(tmp\/xrust|etc\/xrust|etc\/forkop\/runtime)\/[A-Za-z0-9_-][A-Za-z0-9._-]*\.json$/) &&
        safe_path(config, "file", true) && safe_path(config + ".section-cache", "directory", true) &&
        type(cache) == "string" && (cache == "/usr/share/xrust/cache.db" ||
            match(cache, /^\/(tmp\/xrust|etc\/xrust|etc\/forkop\/runtime)\/[A-Za-z0-9_-][A-Za-z0-9._-]*\.db$/)) &&
        safe_path(cache, "file", true) && safe_path(cache_identity.path(cache), "file", true) &&
        type(workdir) == "string" &&
        match(workdir, /^\/(usr\/share\/xrust|etc\/xrust|etc\/forkop\/runtime)(\/[A-Za-z0-9._-]+)*$/) &&
        safe_path(workdir, "directory", true);
}

function has_external_file(value) {
    if (type(value) == "array")
        return length(filter(value, item => has_external_file(item))) > 0;
    if (type(value) != "object")
        return false;
    for (let field, item in value)
        if ((index(EXTERNAL_FILE_FIELDS, field) >= 0 && item != null && item != "" &&
                (type(item) != "array" || length(item) > 0)) || has_external_file(item))
            return true;
    return false;
}

function external_outbound_files(config) {
    for (let section in config)
        for (let item in section.options)
            if (index(JSON_OUTBOUNDS, item.name) >= 0) {
                let values = type(item.value) == "array" ? item.value : [ item.value ];
                for (let value in values)
                    if (has_external_file(parse(value)))
                        return true;
            }
    return false;
}

function extension(path) {
    return match(path, /\.(lst|json|srs)$/)?.[1];
}

function asset_contents_valid(value, ext) {
    if (ext == "lst")
        return index(value, "\x00") < 0 && match(replace(value, /[\t\r\n]/g, ""), /[[:cntrl:]]/) == null;
    if (ext == "srs")
        return length(value) > 4 && starts_with(value, "SRS");
    let data = parse(value);
    return type(data) == "object" && type(data.version) == "int" && type(data.rules) == "array";
}

function rewrite_options(config, rewrite) {
    for (let section in config) {
        for (let item in section.options) {
            if (section.type != "section" && section.type != "rule")
                continue;
            let extensions = RULE_LISTS[item.name];
            if (extensions == null)
                continue;
            let match_reference = reference => rewrite(reference, extensions);
            let value = type(item.value) == "array" ? map(item.value, match_reference) :
                replace(item.value, /[^ \t\r\n]+/g, match_reference);
            // libuci derives an anonymous ID from option strings. Keep the
            // original ID as a name when a new resource path changes that hash.
            if (section.anonymous && type(value) == "string" && value != item.value)
                section.anonymous = false;
            item.value = value;
        }
    }
}

function collect_assets(config) {
    let assets = {}, by_path = {};
    let total = 0;
    let reason = null;
    rewrite_options(config, function(reference, extensions) {
        if (starts_with(reference, ASSET_URI))
            reason = "invalid_asset_reference";
        if (reason != null || !starts_with(reference, "/"))
            return reference;
        let ext = extension(reference);
        if (index(extensions, ext) < 0 || !length(filter(ASSET_ROOTS, root => starts_with(reference, root)))) {
            reason = "external_asset";
            return reference;
        }
        if (by_path[reference] == null) {
            let data = read_bounded(reference, MAX_ASSET);
            if (data == null || !asset_contents_valid(data, ext)) {
                reason = "invalid_asset";
                return reference;
            }
            total += length(data);
            let count = length(keys(assets));
            if (total > MAX_ASSETS || count >= 64) {
                reason = "asset_limit";
                return reference;
            }
            let id = sprintf("asset-%d.%s", count + 1, ext);
            assets[id] = b64enc(data);
            by_path[reference] = id;
        }
        return ASSET_URI + by_path[reference];
    });
    return reason == null ? { ok: true, assets } : error(reason);
}

function valid_selectors(value) {
    return type(value) == "array" && length(value) <= 4096 &&
        length(filter(value, item => !bounded_string(item, 4096))) == 0;
}

function valid_records(value) {
    if (type(value) != "array" || length(value) > 4096)
        return false;
    for (let record in value) {
        if (type(record) != "object" || length(keys(record)) != 2 || !bounded_string(record.name, 4096) ||
            type(record.keys) != "array" || length(record.keys) > 4096)
            return false;
        for (let key in record.keys) {
            if (!bounded_string(key, 64 * 1024))
                return false;
            let pair = parse(key);
            if (type(pair) != "array" || length(pair) != 2 || !bounded_string(pair[0], 8192) ||
                !bounded_string(pair[1], 48 * 1024) || type(parse(pair[1])) != "object")
                return false;
        }
    }
    return true;
}

function known_binding_key(rule, key, config) {
    let value = split(key, ":");
    if (length(value) == 3 && value[0] == "urltest" && value[1] == rule) {
        let child = config[value[2]];
        return value[2] == "urltest" || (child?.type == "urltest" && child.options.section == rule);
    }
    if (length(value) == 2 && value[0] == "priority") {
        let child = config[value[1]];
        let group = type(child?.options.group) == "string" ? config[child.options.group] : null;
        return child?.type == "priority_level" && group?.type == "priority_group" && group.options.section == rule;
    }
    return false;
}

function valid_binding(value) {
    if (type(value) != "object")
        return false;
    for (let field, data in value) {
        if (field == "include" || field == "exclude") {
            if (!valid_records(data))
                return false;
        }
        else if (field == "_include_values" || field == "_exclude_values") {
            if (!valid_selectors(data))
                return false;
        }
        else if (field == "_include_previous" || field == "_exclude_previous") {
            if (type(data) != "object" || length(keys(data)) != 2 ||
                !valid_selectors(data.values) || !valid_records(data.records))
                return false;
        }
        else return false;
    }
    return true;
}

function checked_bindings(bindings, config, drop_stale) {
    if (type(bindings) != "object" || length(sprintf("%J", bindings)) > MAX_BINDINGS)
        return false;
    for (let rule, descriptors in bindings) {
        if (!identifier(rule) || config[rule]?.type != "section" || type(descriptors) != "object")
            return false;
        for (let key, value in descriptors) {
            if (!known_binding_key(rule, key, config)) {
                if (!drop_stale)
                    return false;
                delete descriptors[key];
            }
            else if (!valid_binding(value))
                return false;
        }
    }
    return true;
}

function read_bindings(directory, config) {
    let bindings = {};
    let total = 0;
    if (!safe_path(directory, "directory", true))
        return null;
    for (let rule, section in config) {
        if (section.type != "section")
            continue;
        let path = directory + "/" + rule + ".filter-bindings";
        if (fs.lstat(path) == null)
            continue;
        let data = read_bounded(path, MAX_BINDINGS - total);
        if (data == null)
            return null;
        total += length(data);
        bindings[rule] = parse(data);
    }
    return checked_bindings(bindings, config, true) ? bindings : null;
}

function quote(value) {
    return "'" + replace(value, /'/g, "'\\''") + "'";
}

function write_config(directory, delta_dir, config) {
    let lines = [];
    for (let section in config) {
        push(lines, "config " + section.type + (section.anonymous ? "" : " " + quote(section.name)));
        for (let item in section.options) {
            if (type(item.value) == "array")
                for (let value in item.value)
                    push(lines, "\tlist " + item.name + " " + quote(value));
            else
                push(lines, "\toption " + item.name + " " + quote(item.value));
        }
        push(lines, "");
    }
    let output = join("\n", lines);
    if (length(output) > MAX_CONFIG || common.write_private_file(directory + "/forkop", output) == null)
        return false;
    // Reparse with libuci before returning a candidate. This also verifies
    // that names, order, multiline strings and lists survive the serialization.
    return sprintf("%J", config) == sprintf("%J", read_config(directory, delta_dir));
}

function create(config_dir, binding_dir, stage_dir, source_version) {
    if (!private_stage(stage_dir) || !version(source_version))
        return error("invalid_stage");
    let delta_dir = stage_dir + "/deltas";
    if (!fs.mkdir(delta_dir, 0700))
        return error("invalid_stage");
    let live_path = config_dir + "/forkop";
    let snapshot = read_bounded(live_path, MAX_CONFIG);
    if (snapshot == null || common.write_private_file(stage_dir + "/forkop", snapshot) == null)
        return error("unreadable_config");
    let config = read_config(stage_dir, delta_dir);
    let index = config_index(config);
    if (index == null)
        return error("invalid_config");
    if (!safe_runtime_paths(index.settings.options))
        return error("unsafe_runtime_path");
    if (external_outbound_files(config))
        return error("external_asset");
    let bindings = read_bindings(binding_dir, index);
    if (bindings == null)
        return error("invalid_bindings");
    let collected = collect_assets(config);
    if (!collected.ok)
        return collected;
    let assets = collected.assets;
    for (let section in config)
        if (section.name == "settings")
            section.options = filter(section.options, item => item.name != "shutdown_correctly");
    let source_edition = constants.FORKOP_LITE ? "lite" : "full";
    let backup = sprintf("%J\n", { format: FORMAT, schema: SCHEMA, source_version, source_edition,
        config, assets, bindings });
    if (length(backup) > MAX_BACKUP)
        return error("backup_limit");
    return { ok: true, backup, source_edition, assets: length(keys(assets)), bindings: length(keys(bindings)) };
}

function stage_assets(assets, directory) {
    if (type(assets) != "object" || length(keys(assets)) > 64)
        return null;
    let size = 0;
    let names = {};
    for (let id, encoded in assets) {
        let ext = extension(id);
        if (!match(id, /^asset-[1-9][0-9]?\.(lst|json|srs)$/) ||
            !bounded_string(encoded, 4 * (MAX_ASSET / 3 + 1)))
            return null;
        let data = b64dec(encoded);
        if (type(data) != "string" || length(data) > MAX_ASSET || b64enc(data) != encoded ||
            !asset_contents_valid(data, ext))
            return null;
        size += length(data);
        let path = directory + "/" + id;
        if (size > MAX_ASSETS || common.write_private_file(path, data) == null)
            return null;
        // The runtime fingerprints source paths. Give changed file contents a
        // different path even when every UCI option and asset ID is identical.
        let pipe = fs.popen("sha256sum " + quote(path) + " 2>/dev/null", "r");
        if (!pipe)
            return null;
        let hash = match(pipe.read("all") || "", /^([0-9a-f]{64})[ \t]/)?.[1];
        if (pipe.close() != 0 || !hash)
            return null;
        names[id] = substr(id, 0, rindex(id, ".")) + "-" + hash + "." + ext;
        if (!fs.rename(path, directory + "/" + names[id]))
            return null;
    }
    return names;
}

function restore_references(config, assets, directory) {
    let used = {};
    let valid = true;
    rewrite_options(config, function(reference, extensions) {
        if (starts_with(reference, "/"))
            valid = false;
        if (!starts_with(reference, ASSET_URI))
            return reference;
        let id = substr(reference, length(ASSET_URI));
        if (assets[id] == null || index(extensions, extension(id)) < 0) {
            valid = false;
            return reference;
        }
        used[id] = true;
        return directory + "/" + assets[id];
    });
    return valid && length(keys(used)) == length(keys(assets));
}

function prepare(input_path, stage_dir, live_config_dir, final_asset_dir) {
    if (!private_stage(stage_dir) || !safe_path(live_config_dir, "directory", false) ||
        !starts_with(final_asset_dir, "/etc/forkop/backup-assets/") ||
        !safe_path(final_asset_dir, "directory", true))
        return error("invalid_stage");
    let data = read_bounded(input_file_path(input_path), MAX_BACKUP, true);
    if (data == null)
        return error("unreadable_backup");
    let archive = parse(data);
    if (type(archive) != "object" || archive.format != FORMAT || archive.schema !== SCHEMA ||
        !version(archive.source_version) || (archive.source_edition != "full" && archive.source_edition != "lite"))
        return error("unsupported_backup");
    let index = config_index(archive.config);
    if (index == null)
        return error("invalid_config");
    if (!safe_runtime_paths(index.settings.options))
        return error("unsafe_runtime_path");
    if (external_outbound_files(archive.config))
        return error("external_asset");
    if (!checked_bindings(archive.bindings, index, false))
        return error("invalid_bindings");
    let asset_dir = stage_dir + "/assets";
    let binding_dir = stage_dir + "/bindings";
    let delta_dir = stage_dir + "/deltas";
    if (!fs.mkdir(asset_dir, 0700) || !fs.mkdir(binding_dir, 0700) || !fs.mkdir(delta_dir, 0700))
        return error("invalid_stage");
    let names = stage_assets(archive.assets, asset_dir);
    if (names == null)
        return error("invalid_asset");
    for (let rule, binding in archive.bindings)
        if (common.write_private_json_file(binding_dir + "/" + rule + ".filter-bindings", binding) == null)
            return error("invalid_stage");
    for (let section in archive.config)
        if (section.name == "settings")
            section.options = filter(section.options, item => item.name != "shutdown_correctly");
    if (!restore_references(archive.config, names, final_asset_dir))
        return error("invalid_asset_reference");
    if (!write_config(stage_dir, delta_dir, archive.config))
        return error("invalid_config");
    return { ok: true, config: stage_dir + "/forkop", asset_dir, binding_dir,
        source_version: archive.source_version, source_edition: archive.source_edition, assets: length(keys(archive.assets)),
        bindings: length(keys(archive.bindings)) };
}

return { create, prepare };
