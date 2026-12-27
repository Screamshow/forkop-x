const MULTIPLEX_FEATURE = "outbound.vless.xray-multiplex";
const CURVES_FEATURE = "tls.curve-preferences";
const DOMAIN_FEATURE = "outbound.xray-domain-strategy";
const MUX_LIMITS = ["maxInnerConns", "xudpMaxInnerConns", "maxReuseTimes", "xudpMaxReuseTimes"];
const MUX_UDP443 = "xudpProxyUDP443";
const DOMAIN_STRATEGIES = {
    useip: "UseIP", useipv4: "UseIPv4", useipv6: "UseIPv6", useipv4v6: "UseIPv4v6", useipv6v4: "UseIPv6v4",
    forceip: "ForceIP", forceipv4: "ForceIPv4", forceipv6: "ForceIPv6",
    forceipv4v6: "ForceIPv4v6", forceipv6v4: "ForceIPv6v4"
};
const GO_CURVES = {
    curvep256: "p256", curvep384: "p384", x25519: "x25519", x25519mlkem768: "x25519mlkem768"
};
const NATIVE_CURVES = ["p256", "p384", "x25519", "x25519mlkem768"];

function normalize_multiplex(value, xray_json) {
    if (value == null)
        return { params: null };
    if (type(value) != "object")
        return { error: "VLESS settings.multiplex must be an object" };
    let names = {}, seen = {}, params = {};
    for (let name in [...MUX_LIMITS, MUX_UDP443])
        names[xray_json ? lc(name) : name] = name;
    for (let key, field in value) {
        let name = names[xray_json ? lc(key) : key];
        if (name == null || seen[name])
            return { error: "VLESS settings.multiplex has an unknown or duplicate field" };
        seen[name] = true;
        if (field == null)
            continue;
        if (name == MUX_UDP443) {
            if (type(field) != "string" || index(["", "reject", "allow", "skip"], field) < 0)
                return { error: "VLESS settings.multiplex.xudpProxyUDP443 must be reject, allow or skip" };
            if (field != "")
                params[name] = field;
            continue;
        }
        let compact = xray_json && (name == "maxInnerConns" || name == "xudpMaxInnerConns");
        if (type(field) != "int" || field < 0 || field > (compact ? 32767 : 2147483647))
            return { error: "VLESS settings.multiplex." + name + " is out of range" };
        if (field != 0)
            params[name] = field;
    }
    return { params: params.maxInnerConns || params.xudpMaxInnerConns ? params : null };
}

function normalize_domain_strategy(value) {
    if (value == null || value === "" || (type(value) == "string" && lc(value) == "asis"))
        return { strategy: "" };
    let strategy = type(value) == "string" ? DOMAIN_STRATEGIES[lc(value)] : null;
    return strategy != null ? { strategy } : { error: "sockopt.domainStrategy is unsupported" };
}

function normalize_go_curves(value) {
    if (value == null)
        return { curves: [] };
    let names = type(value) == "string" ? split(value, ",") : value;
    if (type(names) != "array")
        return { error: "tlsSettings.curvePreferences must contain TLS group names" };
    let curves = [];
    for (let name in names) {
        let curve = type(name) == "string" ? GO_CURVES[lc(name)] : null;
        if (curve == null || index(curves, curve) >= 0)
            return { error: "tlsSettings.curvePreferences has an unsupported or duplicate group" };
        push(curves, curve);
    }
    return { curves };
}

function has_curves(tls) {
    let curves = tls?.curve_preferences;
    return curves != null && (type(curves) != "array" || length(curves) > 0);
}

function tls_curves_error(tls) {
    let names = tls.curve_preferences;
    if (type(names) != "array")
        names = [names];
    let classic = false;
    for (let name in names) {
        let curve = type(name) == "string" ? lc(name) : "";
        if (index(NATIVE_CURVES, curve) < 0)
            return "TLS curve preferences have an unsupported group";
        classic = classic || curve != "x25519mlkem768";
    }
    if (!classic && tls.max_version == "1.2")
        return "TLS curve preferences have no TLS 1.2 group";
    if (tls.enabled !== true || tls.utls?.enabled === true || tls.reality?.enabled === true ||
        index(["core", "own"], tls.stack) >= 0 || tls.fragment === true || tls.record_fragment === true)
        return "TLS curve preferences require plain TLS";
    return "";
}

function domain_strategy_conflicts(outbound) {
    return !!outbound.detour || outbound.inet4_bind_address != null || outbound.inet6_bind_address != null ||
        index([null, "", "as_is"], outbound.domain_strategy) < 0 ||
        index([null, "", "as_is"], outbound.domain_resolver?.strategy) < 0 ||
        outbound.transport?.type == "quic" ||
        outbound.xray_freedom?.forceIP === true || outbound.xray_freedom?.useIPv4 === true;
}

function outbound_error(outbound, has_feature) {
    let mux = normalize_multiplex(outbound?.xray_multiplex);
    if (mux.error)
        return mux.error;
    if (mux.params != null) {
        if (mux.params.maxInnerConns && outbound.flow)
            return "VLESS settings.multiplex TCP pool is incompatible with Vision";
        if (outbound.type != "vless" || outbound.multiplex?.enabled === true ||
            (outbound.packet_encoding != null && outbound.packet_encoding != "xudp"))
            return "VLESS settings.multiplex requires VLESS and is incompatible with native multiplex or non-XUDP encoding";
        if (!has_feature(MULTIPLEX_FEATURE))
            return "VLESS settings.multiplex requires an updated Xrust core";
    }

    let domain = normalize_domain_strategy(outbound?.xray_domain_strategy);
    if (domain.error)
        return domain.error;
    let download = outbound?.transport?.download_settings;
    let download_domain = normalize_domain_strategy(download?.xray_domain_strategy);
    if (download_domain.error ||
        (download_domain.strategy != "" && (index(["vless", "trojan"], outbound?.type) < 0 ||
            outbound.transport?.type != "xhttp" || download.transport?.type != "xhttp" ||
            domain_strategy_conflicts(outbound))))
        return "sockopt.domainStrategy is unsupported on the download connection";
    if (domain.strategy != "") {
        if (index(["vless", "trojan", "socks", "direct"], outbound.type) < 0 || domain_strategy_conflicts(outbound))
            return "sockopt.domainStrategy is incompatible with this outbound's dialer options";
        if (!has_feature(DOMAIN_FEATURE))
            return "sockopt.domainStrategy requires an updated Xrust core";
    }
    if (download_domain.strategy != "" && !has_feature(DOMAIN_FEATURE))
        return "sockopt.domainStrategy on the download connection requires an updated Xrust core";

    for (let tls in [outbound?.tls, outbound?.transport?.download_settings?.tls]) {
        if (!has_curves(tls))
            continue;
        let error = tls_curves_error(tls);
        if (error != "")
            return error;
        if (!has_feature(CURVES_FEATURE))
            return "TLS curve preferences require an updated Xrust core";
    }
    return "";
}

function canonicalize_outbound(outbound) {
    let mux = normalize_multiplex(outbound.xray_multiplex);
    if (exists(outbound, "xray_multiplex") && !mux.error) {
        if (mux.params != null)
            outbound.xray_multiplex = mux.params;
        else
            delete outbound.xray_multiplex;
    }
    let domain = normalize_domain_strategy(outbound.xray_domain_strategy);
    if (exists(outbound, "xray_domain_strategy") && !domain.error) {
        if (domain.strategy != "")
            outbound.xray_domain_strategy = domain.strategy;
        else
            delete outbound.xray_domain_strategy;
    }
    if (type(outbound.tls) == "object" && exists(outbound.tls, "curve_preferences") && !has_curves(outbound.tls)) {
        outbound.tls = { ...outbound.tls };
        delete outbound.tls.curve_preferences;
    }
    let download = outbound.transport?.download_settings;
    if (type(download?.tls) == "object" && exists(download.tls, "curve_preferences") && !has_curves(download.tls)) {
        let tls = { ...download.tls };
        delete tls.curve_preferences;
        outbound.transport = { ...outbound.transport, download_settings: { ...download, tls } };
        download = outbound.transport.download_settings;
    }
    if (type(download) == "object" && exists(download, "xray_domain_strategy")) {
        let nested = normalize_domain_strategy(download.xray_domain_strategy);
        if (!nested.error) {
            download = { ...download };
            if (nested.strategy != "")
                download.xray_domain_strategy = nested.strategy;
            else
                delete download.xray_domain_strategy;
            outbound.transport = { ...outbound.transport, download_settings: download };
        }
    }
    return outbound;
}

function requires_json(outbound) {
    let mux = normalize_multiplex(outbound?.xray_multiplex);
    let domain = normalize_domain_strategy(outbound?.xray_domain_strategy);
    let download_domain = normalize_domain_strategy(outbound?.transport?.download_settings?.xray_domain_strategy);
    return mux.error || mux.params != null || domain.error || domain.strategy != "" ||
        download_domain.error || download_domain.strategy != "" ||
        has_curves(outbound?.tls) || has_curves(outbound?.transport?.download_settings?.tls);
}

return { MULTIPLEX_FEATURE, CURVES_FEATURE, DOMAIN_FEATURE, normalize_multiplex,
    normalize_domain_strategy, normalize_go_curves, outbound_error, canonicalize_outbound, requires_json };
