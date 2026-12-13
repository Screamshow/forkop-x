#!/usr/bin/env ucode

let common = require("core.common");
let connections = require("config.connections");
let rule_config = require("config.rule");

let option = common.option;
let list_option = common.list_option;
let bool_option = common.bool_option;
let condition = connections.rule_condition_csv;

function priority_action(section) {
    let action = option(section, "action");
    if (action == "bypass")
        return "bypass";
    if (action == "connection" || action == "proxy" || action == "outbound" ||
        action == "vpn" || action == "block")
        return "capture";
    return "";
}

function section_priority_inputs(section, sources, guarded) {
    let action = priority_action(section);
    if (action == "")
        return null;

    let ports = rule_config.rule_ports_csv_value(option(section, "ports"), option(section, "ports_text"));
    let ip_values = condition(section, "ip_cidr", "subnets");
    sources = sources ?? connections.materialized_list_sources(section);
    let dynamic = length(sources.community_lists) > 0 || length(sources.remote_subnet_lists) > 0 ||
        length(sources.rule_set_with_subnets) > 0 || length(sources.domain_ip_lists) > 0;
    let has_ip = ip_values != "" || dynamic;
    let fully = length(list_option(section, "fully_routed_ips")) > 0;
    let port_only = ports != "" && !has_ip && !connections.has_dns_matchers(section);
    if (!fully && !has_ip && !port_only && !guarded)
        return null;

    let rulesets = length(sources.rule_set_with_subnets) > 0;
    let discord = index(sources.community_lists, "discord") >= 0 && bool_option(section, "community_subnets", true);
    return {
        action, ports, ip_values, fully, port_only,
        sources: condition(section, "source_ip_cidr", "subnets"),
        excluded: condition(section, "excluded_source_ip_cidr", "subnets"),
        plain: has_ip && ports == "",
        scoped: has_ip && (ports != "" || rulesets),
        transport: rulesets || discord,
        projected: rulesets || length(sources.remote_subnet_lists) > 0,
        dynamic
    };
}

function source_aware_dns_inputs(section) {
    let action = option(section, "action");
    let fully = list_option(section, "fully_routed_ips");
    let dns_matchers = connections.has_dns_matchers(section);
    return {
        sources: dns_matchers ? condition(section, "source_ip_cidr", "subnets") : "",
        excluded: dns_matchers || length(fully) > 0 ? condition(section, "excluded_source_ip_cidr", "subnets") : "",
        fully: action == "bypass" || action == "dns" ? fully : []
    };
}

function signature_body(settings, sections, ipv6_tproxy) {
    let priority = [];
    let dns = [];
    for (let section in sections) {
        let name = option(section, ".name");
        if (name == "" || !bool_option(section, "enabled", true))
            continue;
        let lists = connections.materialized_list_sources(section);
        let plan = section_priority_inputs(section, lists);
        if (plan != null) {
            push(priority, [
                name, plan, list_option(section, "fully_routed_ips"),
                lists.community_lists, lists.remote_subnet_lists,
                lists.rule_set_with_subnets, lists.domain_ip_lists
            ]);
        }
        let dns_inputs = source_aware_dns_inputs(section);
        if (dns_inputs.sources != "" || dns_inputs.excluded != "" || length(dns_inputs.fully) > 0)
            push(dns, [ name, dns_inputs ]);
    }

    return sprintf("%J", [
        ipv6_tproxy,
        option(settings, "source_network_interfaces", "br-lan"),
        bool_option(settings, "exclude_ntp", false),
        bool_option(settings, "disable_quic", true),
        priority,
        dns
    ]);
}

return {
    section_priority_inputs,
    source_aware_dns_inputs,
    signature_body
};
