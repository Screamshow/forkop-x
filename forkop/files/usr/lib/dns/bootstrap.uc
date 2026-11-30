#!/usr/bin/env ucode

let fs = require("fs");
let common = require("core.common");
let ip = require("core.ip");
let url = require("core.url");
let uci = require("core.uci");
let endpoint = require("dns.bootstrap_endpoint");
let runtime_health = require("core.runtime_health");
let xrust = require("xrust.binary");
let runtime_dns = require("xrust.dns");

const CONFIG_NAME = getenv("FORKOP_CONFIG_NAME") || "forkop";
const SECTION_CACHE_DIR = getenv("FORKOP_SECTION_CACHE_DIR") ||
    (getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop") + "/section-cache";
const CA_BUNDLE = "/etc/ssl/certs/ca-certificates.crt";
const DEFAULT_TIMEOUT = 3;

let has_timeout;

function shell_quote(value) {
    return "'" + replace("" + value, /'/g, "'\\''") + "'";
}

function direct_settings(protocol, mode, values, provider) {
    if (type(values) != "array")
        values = split(trim(values || ""), /[ \t\r\n]+/);
    return {
        protocol, mode, provider,
        servers: filter(values, value => endpoint.parse(value, protocol) != null)
    };
}

function configured(require_provider) {
    let settings = common.object_or_empty(uci.get_all(CONFIG_NAME, "settings"));
    let applied_path = SECTION_CACHE_DIR + "/" + runtime_dns.APPLIED_DNS_CACHE_NAME;
    let applied = common.read_json_file(applied_path);
    let service_pid = runtime_health.service_pid(xrust.SERVICE_NAME);
    if (service_pid === 0)
        applied = null;
    else if (applied == null)
        // A reload can briefly be between two section-cache renames.
        applied = common.read_json_file(applied_path);

    if (applied?.version == 1 && applied.provider) {
        // Send provider queries through Xrust's uncached loopback probe so
        // WAN bindings and mwan3 marks remain in force.
        if (!length(applied.bootstrap_servers))
            return { protocol: "udp", provider: true, servers: [] };
        let state = runtime_dns.failover_selection(applied,
            common.read_json_file(runtime_dns.DNS_FAILOVER_STATE_FILE)) || applied;
        let probe = runtime_dns.health_probe("bootstrap",
            applied.dns_query_mode == "parallel" ? 0 : state.bootstrap_index, applied);
        let address = runtime_dns.DNS_HEALTH_ADDRESS;
        if (ip.ip_family(address) == 6)
            address = "[" + address + "]";
        return {
            protocol: "udp", mode: "parallel", provider: true,
            servers: [address + ":" + probe.port],
            provider_probe: probe
        };
    }
    if (applied?.version == 1 && !require_provider) {
        let state = runtime_dns.failover_selection(applied,
            common.read_json_file(runtime_dns.DNS_FAILOVER_STATE_FILE)) || applied;
        let values = state.bootstrap_servers;
        let index_value = state.bootstrap_index || 0;
        if (state.dns_query_mode != "parallel" && index_value > 0 && index_value < length(values))
            values = [ values[index_value], ...slice(values, 0, index_value), ...slice(values, index_value + 1) ];
        return direct_settings(state.bootstrap_dns_type || "udp", state.dns_query_mode, values, false);
    }

    // Cold start can need Bootstrap DNS before Xrust can be started. Preserve
    // the configured direct UDP fallback for provider mode during this phase.
    let provider = require_provider || common.bool_option(settings, "dns_use_provider", false);
    return direct_settings(provider ? "udp" : endpoint.protocol(settings),
        common.option(settings, "dns_query_mode", "sequential"), settings.bootstrap_dns_server, provider);
}

function query_command(host, server, protocol, timeout_seconds, query_type) {
    // Ignore .digrc to keep the selected transport and strict TLS settings.
    let args = ["dig", "-r", "+short", "+nosearch", "@" + server.address,
        "-p", server.port, "-q", host, "-t", query_type, "+time=" + timeout_seconds, "+tries=1"];
    if (server.source)
        push(args, "-b", server.source);
    if (protocol == "doh")
        push(args, "+https=" + server.path);
    else if (protocol == "dot")
        push(args, "+tls");
    if (protocol != "udp") {
        push(args, "+tls-ca=" + CA_BUNDLE);
        // With an IP destination dig can otherwise verify only the CA chain.
        push(args, "+tls-hostname=" + (server.tls_name || server.address));
    }

    if (has_timeout == null)
        has_timeout = system("command -v timeout >/dev/null 2>&1") == 0;
    if (has_timeout)
        args = ["timeout", "-s", "KILL", timeout_seconds, ...args];
    return join(" ", map(args, shell_quote)) + " 2>/dev/null";
}

function read_answer(command, query_type, accept) {
    let pipe = fs.popen(command, "r");
    if (!pipe)
        return "";
    let family = query_type == null ? 0 : (query_type == "AAAA" ? 6 : 4);
    let line;
    let answer = "";
    while ((line = pipe.read("line")) != null) {
        let address = trim(line);
        let address_family = ip.ip_family(address);
        if (address_family && (!family || family == address_family) && (!accept || accept(address))) {
            answer = address;
            break;
        }
    }
    pipe.close();
    return answer;
}

function print_success(command) {
    // Buffer each dig result so a failed invocation cannot supply an answer.
    return "answer=$(" + command + ") && printf '%s\\n' \"$answer\"";
}

function query(host, server, protocol, timeout_seconds, query_type, accept) {
    return read_answer(print_success(query_command(host, server, protocol, timeout_seconds, query_type)),
        query_type, accept);
}

function lookup(host, value, protocol, timeout_seconds, query_type, accept) {
    let server = endpoint.parse(value, protocol);
    let timeout = timeout_seconds == null ? DEFAULT_TIMEOUT : int(timeout_seconds);
    if (server == null || host == "" || timeout <= 0)
        return "";
    let deadline = int(clock(true)[0]) + timeout;
    let address = query(host, server, protocol, timeout, query_type || "A", accept);
    if (address != "" || query_type != null)
        return address;
    let remaining = deadline - int(clock(true)[0]);
    return remaining > 0 ? query(host, server, protocol, remaining, "AAAA", accept) : "";
}

function parallel_queries(settings) {
    return settings.provider_probe != null || (settings.mode == "parallel" && length(settings.servers) >= 2);
}

function lookup_servers(host, settings, timeout_seconds, query_type, deadline, accept) {
    let timeout = timeout_seconds == null ? DEFAULT_TIMEOUT : int(timeout_seconds);
    if (host == "" || timeout <= 0)
        return "";
    if (!parallel_queries(settings)) {
        for (let server in settings.servers) {
            let remaining = deadline == null ? timeout : min(timeout, deadline - int(clock(true)[0]));
            if (remaining <= 0)
                break;
            let address = lookup(host, server, settings.protocol, remaining, query_type, accept);
            if (address != "")
                return address;
        }
        return "";
    }

    let remaining = deadline == null ? timeout : min(timeout, deadline - int(clock(true)[0]));
    if (remaining <= 0)
        return "";

    // Start both families within the same budget. An unresponsive A server
    // must not hold back AAAA answers from other servers.
    let commands = [];
    let record_types = query_type == null ? [ "A", "AAAA" ] : [ query_type ];
    for (let value in settings.servers) {
        let server = endpoint.parse(value, settings.protocol);
        if (!server)
            continue;
        server.source = settings.provider_probe?.source;
        for (let record_type in record_types)
            push(commands, "( " + print_success(query_command(host, server, settings.protocol,
                remaining, record_type)) + " ) </dev/null &");
    }
    // The shell exits after launching the bounded queries. Close the shared
    // pipe as soon as one server returns an address of a requested family.
    return length(commands) ? read_answer(join(" ", commands), query_type, accept) : "";
}

function ipv6_route_exists(address) {
    let ip_command = fs.stat("/usr/libexec/ip-full") != null ? 'PATH="$PATH:/usr/libexec" ip-full' : "ip";
    return system(ip_command + " -6 route get " + shell_quote(address) + " >/dev/null 2>&1") == 0;
}

function resolve_url(url_value, settings, timeout, deadline) {
    let host = url.host(url_value);
    if (host == "" || ip.valid_ip(host))
        return null;
    let addresses = [];
    let parallel = parallel_queries(settings);
    lookup_servers(host, settings, timeout, null, deadline, address => {
        if (ip.ip_family(address) == 4) {
            push(addresses, address);
            return true;
        }
        if (length(addresses) || !ipv6_route_exists(address))
            return false;
        push(addresses, address);
        // A route does not guarantee a connection. Keep waiting for an
        // in-flight A answer so curl can fall back within the same transfer.
        return !parallel;
    });
    return !length(addresses) ? null : {
        host,
        port: url.port(url_value) || (url.scheme(url_value) == "http" ? "80" : "443"),
        addresses
    };
}

function curl_resolve(resolved) {
    let addresses = map(resolved.addresses, address => ip.ip_family(address) == 6 ? "[" + address + "]" : address);
    return resolved.host + ":" + resolved.port + ":" + join(",", addresses);
}

return { configured, lookup, lookup_servers, resolve_url, curl_resolve };
