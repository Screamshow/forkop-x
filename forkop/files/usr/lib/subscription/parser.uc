#!/usr/bin/env ucode

let fs = require("fs");
let xhttp_quic = require("subscription.xhttp_quic");
let xhttp_h2 = require("subscription.xhttp_h2");
let vless_flow = require("subscription.vless_flow");
let xray_options = require("subscription.xray_options");
let common = require("core.common");
let core_url = require("core.url");
let core_ip = require("core.ip");

const DECODED_SUBSCRIPTION_MAX_BYTES = 16 * 1024 * 1024;
const SOCKS_TRANSPORT_CHECK_VERSION = 2;
const INCOMPATIBLE_XRAY_OPTION = "Incompatible Xray subscription option: ";

function as_string(value) {
    return value == null ? "" : "" + value;
}

function shell_quote(value) {
    return "'" + replace(as_string(value), /'/g, "'\\''") + "'";
}

function trim(value) {
    value = as_string(value);
    let start = 0;
    let end = length(value);

    while (start < end) {
        let c = substr(value, start, 1);
        if (c != " " && c != "\t" && c != "\r" && c != "\n")
            break;
        start++;
    }

    while (end > start) {
        let c = substr(value, end - 1, 1);
        if (c != " " && c != "\t" && c != "\r" && c != "\n")
            break;
        end--;
    }

    return substr(value, start, end - start);
}

function first_non_ws_char(value) {
    value = as_string(value);
    for (let i = 0; i < length(value); i++) {
        let c = substr(value, i, 1);
        if (c != " " && c != "\t" && c != "\r" && c != "\n")
            return c;
    }
    return "";
}

function starts_with(value, prefix) {
    value = as_string(value);
    prefix = as_string(prefix);
    return substr(value, 0, length(prefix)) == prefix;
}

function is_supported_share_link(line) {
    return starts_with(line, "ss://") ||
        starts_with(line, "vmess://") ||
        starts_with(line, "vless://") ||
        starts_with(line, "trojan://") ||
        starts_with(line, "hysteria2://") ||
        starts_with(line, "hy2://") ||
        starts_with(line, "socks://") ||
        starts_with(line, "socks4://") ||
        starts_with(line, "socks4a://") ||
        starts_with(line, "socks5://");
}

function split_csv(value) {
    let result = [];
    for (let item in split(as_string(value), ",")) {
        if (item != "")
            push(result, item);
    }
    return result;
}

function tls_alpn_for_transport(alpn, transport) {
    transport = lc(as_string(transport));
    if ((transport == "xhttp" || transport == "splithttp") && length(alpn) == 0)
        return ["h2", "http/1.1"];
    if ((transport == "ws" || transport == "httpupgrade") && length(alpn) > 0)
        return ["http/1.1"];
    return alpn;
}

function is_true(value) {
    if (value == null || value == "")
        return false;
    let normalized = lc(as_string(value));
    return normalized == "1" || normalized == "true" || normalized == "yes" || normalized == "on";
}

function is_integer_string(value) {
    if (type(value) != "string" || value == "")
        return false;
    for (let i = 0; i < length(value); i++) {
        let code = ord(substr(value, i, 1));
        if (code < 48 || code > 57)
            return false;
    }
    return true;
}

function xhttp_value_present(value) {
    return value != null && as_string(value) != "";
}

function xhttp_object_arg(value) {
    if (type(value) == "object")
        return value;

    try {
        let parsed = json(as_string(value));
        return type(parsed) == "object" ? parsed : {};
    }
    catch (e) {
        return {};
    }
}

const XHTTP_OPTION_KEYS = [
        "headers",
        "xPaddingBytes",
        "x_padding_bytes",
        "noGRPCHeader",
        "no_grpc_header",
        "scMaxEachPostBytes",
        "sc_max_each_post_bytes",
        "scMinPostsIntervalMs",
        "sc_min_posts_interval_ms",
        "scStreamUpServerSecs",
        "sc_stream_up_server_secs",
        "uplinkHttpMethod", "uplinkHTTPMethod", "uplink_http_method",
        "sessionPlacement", "SessionIDPlacement", "sessionIDPlacement", "session_placement",
        "sessionKey", "SessionIDKey", "sessionIDKey", "session_key",
        "scMaxBufferedPosts", "sc_max_buffered_posts",
        "seqPlacement", "seq_placement", "seqKey", "seq_key",
        "uplinkDataPlacement", "uplink_data_placement", "uplinkDataKey", "uplink_data_key",
        "uplinkChunkSize", "uplink_chunk_size",
        "xPaddingObfsMode", "x_padding_obfs_mode", "xPaddingKey", "x_padding_key",
        "xPaddingHeader", "x_padding_header", "xPaddingPlacement", "x_padding_placement",
        "xPaddingMethod", "x_padding_method",
        "sessionIDTable", "SessionIDTable", "session_id_table",
        "sessionIDLength", "SessionIDLength", "session_id_length",
        "xmux", "h2Params"
];

function xhttp_copy_known_settings(target, source) {
    if (type(source) != "object")
        return;

    for (let key in XHTTP_OPTION_KEYS) {
        if (xhttp_value_present(source[key]))
            target[key] = source[key];
    }
}

function xhttp_merge_extra_settings(target, value) {
    let extra = xhttp_object_arg(value);
    if (type(extra) != "object")
        return;

    xhttp_copy_known_settings(target, extra);

    let xhttp_settings = xhttp_object_arg(extra.xhttpSettings);
    xhttp_copy_known_settings(target, xhttp_settings);
    xhttp_copy_known_settings(target, xhttp_object_arg(xhttp_settings.extra));

    let download_settings = xhttp_object_arg(extra.downloadSettings);
    // Older feeds used this envelope to carry options without a second endpoint.
    if (length(keys(download_settings)) == 1 && type(download_settings.xhttpSettings) == "object") {
        xhttp_copy_known_settings(target, download_settings.xhttpSettings);
        xhttp_copy_known_settings(target, xhttp_object_arg(download_settings.xhttpSettings.extra));
    }
}

function xhttp_extra_settings(query) {
    let result = {};
    query = type(query) == "object" ? query : {};
    xhttp_merge_extra_settings(result, query.extra);
    return result;
}

function xhttp_setting_value(query, extra_settings, camel_key, snake_key) {
    query = type(query) == "object" ? query : {};
    extra_settings = type(extra_settings) == "object" ? extra_settings : {};
    let aliases = type(camel_key) == "array" ? camel_key : [camel_key];
    push(aliases, snake_key);
    for (let source in [query, extra_settings]) {
        for (let key in aliases)
            if (xhttp_value_present(source[key]))
                return source[key];
    }
    return null;
}

function xhttp_non_negative_integer_value(value) {
    if (type(value) == "int" || type(value) == "double") {
        let number = int(value);
        return number == value && number >= 0 ? number : null;
    }

    value = trim(as_string(value));
    if (!is_integer_string(value))
        return null;

    return int(value, 10);
}

function xhttp_positive_integer_value(value) {
    let number = xhttp_non_negative_integer_value(value);
    return number != null && number > 0 ? number : null;
}

function xhttp_range_bounds(from, to) {
    return min(from, to) + "-" + max(from, to);
}

function xhttp_range_value(value, positive) {
    if (!xhttp_value_present(value))
        return null;

    if (type(value) == "object") {
        let from = positive ? xhttp_positive_integer_value(value.from) : xhttp_non_negative_integer_value(value.from);
        let to = positive ? xhttp_positive_integer_value(value.to) : xhttp_non_negative_integer_value(value.to);
        return from != null && to != null ? xhttp_range_bounds(from, to) : null;
    }

    let number = positive ? xhttp_positive_integer_value(value) : xhttp_non_negative_integer_value(value);
    if (number != null)
        return number;

    value = trim(as_string(value));
    let dash = index(value, "-");
    if (dash < 0 || index(substr(value, dash + 1), "-") >= 0)
        return null;

    let from = positive ? xhttp_positive_integer_value(substr(value, 0, dash)) : xhttp_non_negative_integer_value(substr(value, 0, dash));
    let to = positive ? xhttp_positive_integer_value(substr(value, dash + 1)) : xhttp_non_negative_integer_value(substr(value, dash + 1));
    return from != null && to != null ? xhttp_range_bounds(from, to) : null;
}

function xhttp_optional_range(object, key, value) {
    let normalized = xhttp_range_value(value, false);
    if (normalized != null)
        object[key] = normalized;
}

function xhttp_optional_positive_range(object, key, value) {
    let normalized = xhttp_range_value(value, true);
    if (normalized != null)
        object[key] = normalized;
}

function xhttp_positive_range_or_default(value, default_value) {
    let normalized = xhttp_range_value(value, true);
    return normalized != null ? normalized : default_value;
}

function xhttp_present_positive_range_or_default(value, default_value) {
    if (!xhttp_value_present(value))
        return null;

    return xhttp_positive_range_or_default(value, default_value);
}

function xhttp_optional_bool(object, key, value) {
    if (xhttp_value_present(value))
        object[key] = is_true(value);
}

function xhttp_apply_remnawave_settings(result, primary, extra) {
    let method = uc(trim(as_string(xhttp_setting_value(primary, extra,
        ["uplinkHttpMethod", "uplinkHTTPMethod"], "uplink_http_method"))));
    if (method == "POST" || method == "GET")
        result.uplink_http_method = method;
    let placement = lc(trim(as_string(xhttp_setting_value(primary, extra,
        ["sessionPlacement", "SessionIDPlacement", "sessionIDPlacement"], "session_placement"))));
    if (placement == "path" || placement == "query" || placement == "header" || placement == "cookie")
        result.session_placement = placement;
    let key = xhttp_setting_value(primary, extra, ["sessionKey", "SessionIDKey", "sessionIDKey"], "session_key");
    if (type(key) == "string" && key != "")
        result.session_key = key;
    let buffered = xhttp_non_negative_integer_value(xhttp_setting_value(primary, extra,
        "scMaxBufferedPosts", "sc_max_buffered_posts"));
    if (buffered != null)
        result.sc_max_buffered_posts = buffered;

    for (let item in [
        ["seqPlacement", "seq_placement", ["path", "query", "header", "cookie"]],
        ["uplinkDataPlacement", "uplink_data_placement", ["auto", "body", "header", "cookie"]],
        ["xPaddingPlacement", "x_padding_placement", ["queryInHeader", "query", "header", "cookie"]],
        ["xPaddingMethod", "x_padding_method", ["repeat-x", "tokenish"]]
    ]) {
        let value = xhttp_setting_value(primary, extra, item[0], item[1]);
        if (index(item[2], value) >= 0)
            result[item[1]] = value;
    }
    for (let item in [
        ["seqKey", "seq_key"], ["uplinkDataKey", "uplink_data_key"],
        ["xPaddingKey", "x_padding_key"], ["xPaddingHeader", "x_padding_header"],
        [["sessionIDTable", "SessionIDTable"], "session_id_table"]
    ]) {
        let value = xhttp_setting_value(primary, extra, item[0], item[1]);
        if (type(value) == "string" && value != "")
            result[item[1]] = value;
    }
    xhttp_optional_bool(result, "x_padding_obfs_mode",
        xhttp_setting_value(primary, extra, "xPaddingObfsMode", "x_padding_obfs_mode"));
    xhttp_optional_range(result, "uplink_chunk_size",
        xhttp_setting_value(primary, extra, "uplinkChunkSize", "uplink_chunk_size"));
    xhttp_optional_positive_range(result, "session_id_length",
        xhttp_setting_value(primary, extra, ["sessionIDLength", "SessionIDLength"], "session_id_length"));
}

function xhttp_object_setting_value(source, camel_key, snake_key) {
    source = type(source) == "object" ? source : {};
    for (let value in [source[camel_key], source[snake_key]]) {
        if (xhttp_value_present(value))
            return value;
    }
    return null;
}

function xhttp_optional_xmux_range(object, key, value) {
    let normalized = xhttp_range_value(value, false);
    if (normalized != null)
        object[key] = normalized;
}

function xhttp_signed_integer_value(value) {
    if (type(value) == "int")
        return value;
    if (type(value) == "double")
        return int(value) == value ? int(value) : null;

    let text = trim(as_string(value));
    let digits = substr(text, 0, 1) == "-" ? substr(text, 1) : text;
    return is_integer_string(digits) ? int(text, 10) : null;
}

function xhttp_post_interval_value(value) {
    if (type(value) == "object") {
        let from = xhttp_signed_integer_value(value.from);
        let to = xhttp_signed_integer_value(value.to);
        return from != null && to != null ? xhttp_range_bounds(from, to) : null;
    }

    let exact = xhttp_signed_integer_value(value);
    if (exact != null)
        return exact;
    let bounds = match(trim(as_string(value)), /^(-?[0-9]+)-(-?[0-9]+)$/);
    if (bounds == null)
        return null;
    let from = xhttp_signed_integer_value(bounds[1]);
    let to = xhttp_signed_integer_value(bounds[2]);
    return xhttp_range_bounds(from, to);
}

function xhttp_normalize_xmux(value) {
    let source = xhttp_object_arg(value);
    if (type(source) != "object")
        return null;

    let result = {};
    xhttp_optional_xmux_range(result, "max_concurrency", xhttp_object_setting_value(source, "maxConcurrency", "max_concurrency"));
    xhttp_optional_xmux_range(result, "max_connections", xhttp_object_setting_value(source, "maxConnections", "max_connections"));
    xhttp_optional_xmux_range(result, "c_max_reuse_times", xhttp_object_setting_value(source, "cMaxReuseTimes", "c_max_reuse_times"));
    xhttp_optional_xmux_range(result, "h_max_request_times", xhttp_object_setting_value(source, "hMaxRequestTimes", "h_max_request_times"));
    xhttp_optional_xmux_range(result, "h_max_reusable_secs", xhttp_object_setting_value(source, "hMaxReusableSecs", "h_max_reusable_secs"));
    let keep_alive = xhttp_signed_integer_value(xhttp_object_setting_value(source, "hKeepAlivePeriod", "h_keep_alive_period"));
    if (keep_alive != null)
        result.h_keep_alive_period = keep_alive;

    return length(keys(result)) > 0 ? result : null;
}

let xray_xhttp_download;

function xhttp_apply_quic_params(transport, security, alpn, finalmask) {
    alpn = type(alpn) == "array" ? alpn : split_csv(alpn);
    if (lc(as_string(security)) != "tls" || length(alpn) != 1 || alpn[0] != "h3" ||
        finalmask == null || finalmask == "")
        return;
    if (type(finalmask) == "string") {
        try { finalmask = json(finalmask); }
        catch (e) { finalmask = null; }
    }
    if (type(finalmask) != "object" ||
        (finalmask.quicParams != null && type(finalmask.quicParams) != "object")) {
        transport.__forkop_xhttp_finalmask_error = "has invalid XHTTP HTTP/3 finalmask settings";
        return;
    }
    if (finalmask.udp != null && (type(finalmask.udp) != "array" || length(finalmask.udp) > 0)) {
        transport.__forkop_xhttp_finalmask_error = "requires unsupported XHTTP HTTP/3 UDP masks";
        return;
    }
    let quic = xhttp_quic.from_finalmask(finalmask);
    if (quic != null)
        transport.quic_params = quic;
}

function xhttp_apply_query_settings(result, query, xray_json, penetrated_sockopt) {
    let extra = xhttp_extra_settings(query);
    let h2_value = xray_json
        ? (query.extra == null ? query.h2Params : query.extra.h2Params)
        : (query.h2Params ?? extra.h2Params);
    if (h2_value != null) {
        let h2 = xhttp_h2.normalize(h2_value);
        if (h2.error)
            die(INCOMPATIBLE_XRAY_OPTION + h2.error);
        if (length(keys(h2.params)))
            result.h2_params = h2.params;
    }

    xhttp_apply_quic_params(result, query.security, query.alpn, query.fm);
    let headers = xhttp_setting_value(query, extra, "headers", "headers");
    if (type(headers) == "object")
        result.headers = headers;
    xhttp_optional_positive_range(result, "x_padding_bytes", xhttp_setting_value(query, extra, "xPaddingBytes", "x_padding_bytes"));
    xhttp_optional_bool(result, "no_grpc_header", xhttp_setting_value(query, extra, "noGRPCHeader", "no_grpc_header"));
    xhttp_optional_positive_range(result, "sc_max_each_post_bytes", xhttp_setting_value(query, extra, "scMaxEachPostBytes", "sc_max_each_post_bytes"));
    let post_interval = xhttp_post_interval_value(xhttp_setting_value(query, extra, "scMinPostsIntervalMs", "sc_min_posts_interval_ms"));
    if (post_interval != null)
        result.sc_min_posts_interval_ms = post_interval;
    xhttp_optional_range(result, "sc_stream_up_server_secs", xhttp_setting_value(query, extra, "scStreamUpServerSecs", "sc_stream_up_server_secs"));
    xhttp_apply_remnawave_settings(result, query, extra);
    let xmux = xhttp_normalize_xmux(xhttp_setting_value(query, extra, "xmux", "xmux"));
    if (xmux)
        result.xmux = xmux;

    let extra_object = xhttp_object_arg(query.extra);
    let download = query.downloadSettings ?? extra_object.downloadSettings;
    if (download == null) {
        let settings = xhttp_object_arg(extra_object.xhttpSettings);
        download = settings.downloadSettings ?? xhttp_object_arg(settings.extra).downloadSettings;
    }
    if (download == null)
        return;
    if (type(download) == "object" && length(keys(download)) == 1 && type(download.xhttpSettings) == "object") {
        let legacy = download.xhttpSettings;
        let h2 = xhttp_h2.normalize(legacy.extra == null ? legacy.h2Params : xhttp_object_arg(legacy.extra).h2Params);
        if (h2.error)
            die(INCOMPATIBLE_XRAY_OPTION + h2.error + " in downloadSettings");
        if (length(keys(h2.params)))
            die(INCOMPATIBLE_XRAY_OPTION + "downloadSettings.h2Params requires a separate download endpoint");
        return;
    }
    try {
        result.download_settings = xray_xhttp_download(download, !xray_json, penetrated_sockopt);
    } catch (e) {
        let message = as_string(e);
        if (starts_with(message, INCOMPATIBLE_XRAY_OPTION))
            die(message + " on the download connection");
        die(e);
    }
}

function json_decode_text(text) {
    try {
        return json(as_string(text));
    }
    catch (e) {
        return null;
    }
}

function apply_xray_tcp_finalmask(endpoint, value, network) {
    let finalmask = type(value) == "string" ? json_decode_text(value) : value;
    if (type(finalmask) != "object" || finalmask.tcp == null ||
        (type(finalmask.tcp) == "array" && length(finalmask.tcp) == 0))
        return;
    endpoint.finalmask = { tcp: finalmask.tcp };
    network = lc(as_string(network));
    if ((endpoint.transport == null || network == "kcp") && network != "" && network != "tcp" && network != "raw")
        endpoint.__forkop_tcp_finalmask_error = "requires unsupported FinalMask transport '" + network + "'";
}

function read_file(path) {
    return fs.readfile(path);
}

function read_json_file(path) {
    let data = read_file(path);
    return data == null ? null : json_decode_text(data);
}

function reality_public_key_valid(value) {
    // A 32-byte unpadded base64url key has two zero bits in its final sextet.
    return match(as_string(value), /^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/) != null;
}

function reality_short_id_valid(reality) {
    let short_id = reality?.short_id;
    return reality?.enabled !== true || type(short_id) != "string" ||
        (length(short_id) <= 16 && length(short_id) % 2 == 0 &&
            match(short_id, /[^0-9a-fA-F]/) == null);
}

function subscription_reality_valid(outbound, check_short_id) {
    let reality = outbound?.tls?.reality;
    if (type(reality) == "object" && reality.enabled !== false && !reality_public_key_valid(reality.public_key))
        return false;

    if (!check_short_id)
        return true;
    let transport = outbound?.transport;
    return (outbound?.tls?.enabled !== true || reality_short_id_valid(reality)) &&
        (transport?.type != "xhttp" || reality_short_id_valid(transport.download_settings?.tls?.reality));
}

function validate_subscription_value(value, check_short_id) {
    if (type(value) != "object" || type(value.outbounds) != "array" || length(value.outbounds) == 0)
        return false;

    for (let outbound in value.outbounds) {
        if (!subscription_reality_valid(outbound, check_short_id))
            return false;
    }

    return true;
}

function validate_subscription(path) {
    return validate_subscription_value(read_json_file(path));
}

function write_json_file(path, value) {
    return common.write_private_json_file(path, value);
}

function write_json(value) {
    print(sprintf("%J", value), "\n");
}

function canonical_runtime_value(value, outbound_root) {
    if (type(value) == "array") {
        let result = [];
        for (let item in value)
            push(result, canonical_runtime_value(item));
        return result;
    }

    if (type(value) == "object") {
        let result = {};
        let names = keys(value);
        sort(names, function(a, b) {
            return a < b ? -1 : (a > b ? 1 : 0);
        });

        for (let name in names) {
            // These are annotations only at the outbound root. A transport
            // header with the same name is part of the actual request.
            if (outbound_root && (name == "share_link" || name == "__forkop_filter_names" || name == "__forkop_repaired_transport"))
                continue;
            result[name] = canonical_runtime_value(value[name]);
        }

        return result;
    }

    return value;
}

function runtime_outbounds_values_equal(left_value, right_value) {
    if (type(left_value?.outbounds) != "array" || type(right_value?.outbounds) != "array" ||
        length(left_value.outbounds) != length(right_value.outbounds))
        return false;

    // Providers may return the same proxy set in a different order. Forkop
    // keeps the previously applied order, so ordering alone must not turn a
    // periodic refresh into an Xrust reload that drops active connections.
    // Nested arrays remain order-sensitive because their order may be part of
    // an individual outbound's runtime configuration.
    let counts = {};
    for (let outbound in left_value.outbounds) {
        let key = sprintf("%J", canonical_runtime_value(outbound, true));
        counts[key] = (counts[key] || 0) + 1;
    }
    for (let outbound in right_value.outbounds) {
        let key = sprintf("%J", canonical_runtime_value(outbound, true));
        if (!counts[key])
            return false;
        if (counts[key] == 1)
            delete counts[key];
        else
            counts[key]--;
    }
    return true;
}

function runtime_outbounds_equal(left_path, right_path) {
    return runtime_outbounds_values_equal(read_json_file(left_path), read_json_file(right_path));
}

function array_or_empty(value) {
    return type(value) == "array" ? value : [];
}

function object_or_empty(value) {
    return type(value) == "object" ? value : {};
}

function base64_decode(value) {
    value = as_string(value);
    if (index(value, "\n") >= 0 || index(value, "\r") >= 0 || index(value, "\t") >= 0 || index(value, " ") >= 0)
        value = replace(value, /\s+/g, "");
    if (index(value, "-") >= 0)
        value = replace(value, /-/g, "+");
    if (index(value, "_") >= 0)
        value = replace(value, /_/g, "/");
    if (value == "")
        return null;

    let remainder = length(value) % 4;
    if (remainder == 1)
        return null;
    if (remainder > 1) {
        for (let i = 0; i < 4 - remainder; i++)
            value += "=";
    }

    return b64dec(value);
}

function urldecode(value) {
    value = as_string(value);
    if (index(value, "%") < 0 && index(value, "+") < 0)
        return value;

    if (index(value, "+") >= 0)
        value = replace(value, /\+/g, " ");
    if (index(value, "%") < 0)
        return value;
    return replace(value, /%([0-9A-Fa-f][0-9A-Fa-f])/g, function(all, hex_value) {
        return chr(hex(hex_value));
    });
}

let fragment_prefix_decode_cache = {};
let fragment_decode_cache = {};
let query_parse_cache = {};

function urldecode_fragment(value) {
    value = as_string(value);
    if (index(value, "%") < 0 && index(value, "+") < 0)
        return value;
    if (value in fragment_decode_cache)
        return fragment_decode_cache[value];

    let marker = rindex(value, "%23");
    if (marker >= 0) {
        let suffix = substr(value, marker + 3);
        if (is_integer_string(suffix)) {
            let prefix = substr(value, 0, marker + 3);
            if (!(prefix in fragment_prefix_decode_cache))
                fragment_prefix_decode_cache[prefix] = urldecode(prefix);
            let decoded = fragment_prefix_decode_cache[prefix] + suffix;
            fragment_decode_cache[value] = decoded;
            return decoded;
        }
    }

    let decoded = urldecode(value);
    fragment_decode_cache[value] = decoded;
    return decoded;
}

function subscription_url_fragment(url) {
    url = as_string(url);
    let marker = index(url, "#");
    if (marker < 0) {
        print("\n");
        return true;
    }

    let fragment = substr(url, marker + 1);
    if (index(fragment, "%") >= 0 || index(fragment, "+") >= 0)
        print(urldecode_fragment(fragment));
    else
        print(fragment, "\n");
    return true;
}

function parse_query(query) {
    let params = {};
    query = as_string(query);
    if (query == "")
        return params;
    if (query in query_parse_cache)
        return query_parse_cache[query];

    for (let pair in split(query, "&")) {
        if (pair == "")
            continue;
        let equals = index(pair, "=");
        let key = equals >= 0 ? substr(pair, 0, equals) : pair;
        let value = equals >= 0 ? substr(pair, equals + 1) : "";
        key = urldecode(key);
        if (key != "")
            params[key] = urldecode(value);
    }

    query_parse_cache[query] = params;
    return params;
}

function parse_port_value(value) {
    value = as_string(value);
    return is_integer_string(value) ? int(value, 10) : value;
}

function parse_host_port(value, default_port) {
    value = as_string(value);
    if (length(value) > 0 && substr(value, length(value) - 1) == "/")
        value = substr(value, 0, length(value) - 1);
    if (starts_with(value, "[")) {
        let m = match(value, /^\[([^\]]+)\]:(.+)$/);
        if (m)
            return [m[1], parse_port_value(m[2])];
        m = default_port ? match(value, /^\[([^\]]+)\]$/) : null;
        return m ? [m[1], parse_port_value(default_port)] : ["", null];
    }

    let colon = rindex(value, ":");
    if (colon < 0)
        return value != "" && default_port ? [value, parse_port_value(default_port)] : ["", null];

    let host = substr(value, 0, colon);
    let port = substr(value, colon + 1);
    return [host, parse_port_value(port)];
}

function parse_url(url) {
    let scheme_pos = index(url, "://");
    if (scheme_pos <= 0)
        return null;

    let scheme = lc(substr(url, 0, scheme_pos));
    let rest = substr(url, scheme_pos + 3);
    let fragment = "";
    let hash_pos = index(rest, "#");
    if (hash_pos >= 0) {
        fragment = urldecode_fragment(substr(rest, hash_pos + 1));
        rest = substr(rest, 0, hash_pos);
    }

    let query = "";
    let question_pos = index(rest, "?");
    if (question_pos >= 0) {
        query = substr(rest, question_pos + 1);
        rest = substr(rest, 0, question_pos);
    }

    let slash_pos = index(rest, "/");
    let authority = slash_pos >= 0 ? substr(rest, 0, slash_pos) : rest;
    let raw_userinfo = "";
    let userinfo = "";
    let hostport = authority;
    let at_pos = rindex(authority, "@");
    if (at_pos >= 0) {
        raw_userinfo = substr(authority, 0, at_pos);
        userinfo = scheme == "trojan" || scheme == "hy2" || scheme == "hysteria2"
            ? core_url.decode(raw_userinfo, true) : urldecode(raw_userinfo);
        hostport = substr(authority, at_pos + 1);
    }

    let host_port = parse_host_port(hostport, core_url.default_port(url));
    return {
        scheme: scheme,
        has_userinfo: at_pos >= 0,
        raw_userinfo: raw_userinfo,
        userinfo: userinfo,
        host: host_port[0] || "",
        port: host_port[1],
        path: slash_pos >= 0 ? substr(rest, slash_pos) : "",
        raw_query: query,
        query: parse_query(query),
        fragment: fragment
    };
}

function normalize_utls_fingerprint(value) {
    if (value == null || value == "")
        return "";

    let allowed = {
        "": true,
        chrome: true,
        firefox: true,
        edge: true,
        safari: true,
        "360": true,
        ios: true,
        android: true,
        randomized: true,
        randomizedalpn: true,
        randomizednoalpn: true
    };

    value = as_string(value);
    if (value == "randomizedalpn" || value == "randomizednoalpn")
        return "randomized";

    // An unknown name (`qq` among them) becomes firefox: of the profiles the
    // cores agree on, it is the one verified byte for byte against the
    // reference, and Xrust's own `random` resolves to it as well.
    return allowed[value] ? value : "firefox";
}

const INVALID_CERTIFICATE_PIN = "Invalid TLS certificate SHA-256 pin";

function add_certificate_pins(tls, value, field) {
    if (value == null || value == "" || (type(value) == "array" && length(value) == 0))
        return;
    let pins = [];
    let seen = {};
    for (let item in type(value) == "array" ? value : split(as_string(value), ",")) {
        item = trim(as_string(item));
        let hex = lc(replace(item, /:/g, ""));
        let pin = "";
        if (match(hex, /^[0-9a-f]{64}$/)) {
            let bytes = "";
            for (let i = 0; i < 64; i += 2)
                bytes += chr(index("0123456789abcdef", substr(hex, i, 1)) * 16 +
                    index("0123456789abcdef", substr(hex, i + 1, 1)));
            pin = b64enc(bytes);
        }
        else if (match(item, /^[A-Za-z0-9+\/]{43}=$/) && length(b64dec(item)) == 32)
            pin = item;
        if (pin == "")
            die(INVALID_CERTIFICATE_PIN);
        if (!seen[pin]) {
            push(pins, pin);
            seen[pin] = true;
        }
    }
    tls[field || "certificate_sha256"] = pins;
}

function add_xray_tls_verification(tls, pins, names) {
    add_certificate_pins(tls, pins, "xray_pinned_peer_cert_sha256");
    if (names == null || names == "")
        return;
    let parsed = [];
    for (let name in type(names) == "array" ? names : split(as_string(names), ",")) {
        name = trim(as_string(name));
        if (name != "" && index(parsed, name) < 0)
            push(parsed, name);
    }
    if (length(parsed) > 0)
        tls.verify_server_name = parsed;
}

function add_tls(url, security, default_tls) {
    let query = object_or_empty(url.query);
    let sni = query.sni || query.peer || "";
    let insecure = query.allowInsecure || query.insecure || "";
    let transport = query.type || "";
    let advertised_alpn = split_csv(query.alpn || "");

    let fingerprint = normalize_utls_fingerprint(query.fp || "");
    let public_key = query.pbk || "";
    let short_id = query.sid || "";

    if (security == "reality" && public_key == "")
        return [null, false];
    if ((security == "reality" || public_key != "") && fingerprint == "")
        fingerprint = "chrome";

    let tls_enabled = false;
    if (security == "tls" || security == "xtls" || security == "reality")
        tls_enabled = true;
    else if (security == null || security == "")
        tls_enabled = default_tls || sni != "" || length(advertised_alpn) > 0 || fingerprint != "" ||
            public_key != "" || as_string(query.pcs) != "" || as_string(query.pinSHA256) != "";

    if (!tls_enabled)
        return [null, true];

    let tls = { enabled: true };
    add_xray_tls_verification(tls, query.pcs, query.vcn);
    add_certificate_pins(tls, query.pinSHA256);
    if (sni != "")
        tls.server_name = sni;
    if (is_true(insecure))
        tls.insecure = true;
    let alpn = tls_alpn_for_transport(advertised_alpn, transport);
    if (length(alpn) > 0)
        tls.alpn = alpn;
    if (fingerprint != "")
        tls.utls = { enabled: true, fingerprint: fingerprint };
    if (security == "reality" || public_key != "") {
        tls.reality = { enabled: true };
        if (public_key != "")
            tls.reality.public_key = public_key;
        if (short_id != "")
            tls.reality.short_id = short_id;
        let preference = query.support_x25519mlkem768;
        if (preference == null)
            preference = query.supportX25519MLKEM768;
        if (preference == null)
            preference = query["support-x25519mlkem768"];
        if (preference != null)
            tls.reality.support_x25519mlkem768 = is_true(preference);
        // ML-DSA-65 server verification (pqv): kept for the cores that can use
        // it; the generator refuses it on Xrust and leaves it out of the config.
        if (as_string(query.pqv || "") != "")
            tls.reality.__forkop_mldsa65_verify = as_string(query.pqv);
    }

    return [tls, true];
}

function add_transport(url) {
    let query = object_or_empty(url.query);
    let transport = lc(as_string(query.type || ""));
    if (transport == "" || transport == "tcp" || transport == "raw")
        return null;
    if (transport == "splithttp")
        transport = "xhttp";
    if (transport == "kcp")
        return { type: "kcp" };

    let path = query.path || "";
    let host = query.host || "";
    let early_data = query.ed || "";
    let grpc_service_name = query.serviceName || "";
    let xhttp_mode = query.mode || "auto";
    let sni = query.sni || "";

    if (xhttp_mode != "auto" && xhttp_mode != "packet-up" && xhttp_mode != "stream-up" && xhttp_mode != "stream-one")
        xhttp_mode = "auto";

    if (transport == "ws") {
        let result = { type: "ws", path: path != "" ? path : "/" };
        if (host != "")
            result.headers = { Host: host };
        if (is_integer_string(early_data))
            result.max_early_data = int(early_data);
        return result;
    }
    if (transport == "grpc") {
        let result = { type: "grpc" };
        if (grpc_service_name != "")
            result.service_name = grpc_service_name;
        if (query.mode == "multi")
            result.multi_mode = true;
        return result;
    }
    if (transport == "http" || transport == "h2") {
        let result = { type: "http" };
        if (path != "")
            result.path = path;
        if (host != "")
            result.host = split_csv(host);
        return result;
    }
    if (transport == "httpupgrade") {
        let result = { type: "httpupgrade" };
        if (path != "")
            result.path = path;
        if (host != "")
            result.host = host;
        return result;
    }
    if (transport == "xhttp") {
        if (path == "")
            path = "/";
        if (host == "")
            host = sni;
        let result = {
            type: "xhttp",
            mode: xhttp_mode,
            path: path,
            x_padding_bytes: "100-1000",
            no_grpc_header: false,
            sc_max_each_post_bytes: 1000000,
            sc_min_posts_interval_ms: 30
        };
        if (host != "")
            result.host = host;

        xhttp_apply_query_settings(result, query);
        return result;
    }

    return { type: "unsupported" };
}

function valid_port(port) {
    let port_type = type(port);
    return (port_type == "int" || port_type == "double") && port >= 1 && port <= 65535 && int(port) == port;
}

function normalize_port_number(value) {
    value = trim(value);
    if (!is_integer_string(value))
        return "";

    let port = int(value, 10);
    if (port < 1 || port > 65535)
        return "";

    return "" + port;
}

function parse_hysteria2_server_ports(value) {
    value = as_string(value);
    if (index(value, ",") < 0 && index(value, "-") < 0)
        return null;

    let result = [];
    for (let entry in split(value, ",")) {
        entry = trim(entry);
        if (entry == "")
            return null;

        let dash = index(entry, "-");
        if (dash >= 0) {
            if (index(substr(entry, dash + 1), "-") >= 0)
                return null;

            let start = normalize_port_number(substr(entry, 0, dash));
            let end = normalize_port_number(substr(entry, dash + 1));
            if (start == "" || end == "" || int(start, 10) > int(end, 10))
                return null;

            push(result, start + ":" + end);
        }
        else {
            let port = normalize_port_number(entry);
            if (port == "")
                return null;

            push(result, port + ":" + port);
        }
    }

    return length(result) > 0 ? result : null;
}

function normalize_vless_encryption(value) {
    value = as_string(value);
    return value != "" && value != "none" ? value : "";
}

function process_vless(raw, url) {
    if (url.host == "" || !valid_port(url.port) || url.userinfo == "")
        return null;

    let flow = url.query.flow || "";
    if (!vless_flow.supported(flow))
        return null;

    let packet_encoding = url.query.packetEncoding || "";
    if (packet_encoding != "xudp" && packet_encoding != "packetaddr")
        packet_encoding = "";
    let encryption = normalize_vless_encryption(url.query.encryption || "");

    let outbound = {
        type: "vless",
        tag: url.fragment != "" ? url.fragment : (url.host + ":" + url.port),
        share_link: raw,
        server: url.host,
        server_port: url.port,
        uuid: url.userinfo
    };
    if (encryption != "")
        outbound.encryption = encryption;
    if (flow != "")
        outbound.flow = flow;
    if (packet_encoding != "")
        outbound.packet_encoding = packet_encoding;

    let tls_result = add_tls(url, url.query.security || "", false);
    if (!tls_result[1])
        return null;
    if (tls_result[0])
        outbound.tls = tls_result[0];

    let transport = add_transport(url);
    if (transport)
        outbound.transport = transport;
    apply_xray_tcp_finalmask(outbound, url.query.fm, url.query.type);
    return outbound;
}

function process_trojan(raw, url) {
    if (url.host == "" || !valid_port(url.port) || url.userinfo == "")
        return null;

    let outbound = {
        type: "trojan",
        tag: url.fragment != "" ? url.fragment : (url.host + ":" + url.port),
        share_link: raw,
        server: url.host,
        server_port: url.port,
        password: url.userinfo
    };

    let tls_result = add_tls(url, url.query.security || "", true);
    if (!tls_result[1])
        return null;
    if (tls_result[0])
        outbound.tls = tls_result[0];

    let transport = add_transport(url);
    if (transport)
        outbound.transport = transport;
    return outbound;
}

const SOCKS_PLAIN_QUERY_VALUES = {
    security: ["none"],
    tls: ["0", "false", "no", "off"],
    type: ["tcp", "raw", "none"],
    transport: ["tcp", "raw", "none"],
    network: ["tcp", "raw", "none"],
    headertype: ["none"],
    detour: [],
    dialerproxy: [],
    "dialer-proxy": [],
    proxysettings: [],
    finalmask: []
};

function socks_plain_query(query) {
    for (let pair in split(query, "&")) {
        let equals = index(pair, "=");
        if (equals < 0)
            continue;
        let key = lc(urldecode(substr(pair, 0, equals)));
        let value = lc(trim(urldecode(substr(pair, equals + 1))));
        if (value != "" && exists(SOCKS_PLAIN_QUERY_VALUES, key) &&
            index(SOCKS_PLAIN_QUERY_VALUES[key], value) < 0)
            return false;
    }
    return true;
}

function process_socks(raw, url) {
    if (url.host == "" || !valid_port(url.port) ||
        (url.path != "" && url.path != "/") || !socks_plain_query(url.raw_query))
        return null;

    let username = "", password = "";
    if (url.raw_userinfo != "") {
        let colon = index(url.raw_userinfo, ":");
        username = core_url.decode(colon >= 0 ? substr(url.raw_userinfo, 0, colon) : url.raw_userinfo, true);
        if (colon >= 0)
            password = core_url.decode(substr(url.raw_userinfo, colon + 1), true);
    }
    if (url.has_userinfo && username == "" && password == "")
        return null;

    let outbound = {
        type: "socks",
        tag: url.fragment != "" ? url.fragment : (url.host + ":" + url.port),
        share_link: raw,
        server: url.host,
        server_port: url.port
    };
    let version = substr(url.scheme, 5);
    if (version != "")
        outbound.version = version;
    if (username != "")
        outbound.username = username;
    if (password != "")
        outbound.password = password;
    return outbound;
}

function unsupported_socks_options(outbound) {
    if (type(outbound) != "object" || lc(as_string(outbound.type)) != "socks")
        return "";
    if (outbound.__forkop_socks_transport_checked === false)
        return "has unverified SOCKS5 transport options; refresh its subscription";
    if (outbound.version != null && outbound.version !== "" && outbound.version !== "5")
        return "requires SOCKS version 5 in Xrust";
    if (type(outbound.server) != "string" || trim(outbound.server) == "" ||
        type(outbound.server_port) != "int" || !valid_port(outbound.server_port))
        return "requires a valid SOCKS5 server address and port";
    let username = outbound.username ?? "";
    let password = outbound.password ?? "";
    if (type(username) != "string" || type(password) != "string" ||
        (username == "") != (password == "") || length(username) > 255 || length(password) > 255)
        return "requires both a SOCKS5 username and password of 1–255 bytes each, or no credentials";
    if (as_string(outbound.detour) != "")
        return "requires a SOCKS5 detour, which Xrust does not support";
    if (outbound.network != null || outbound.tls != null ||
        outbound.transport != null || outbound.udp_over_tcp != null)
        return "requires SOCKS5 transport options that Xrust does not support";
    return "";
}

function is_shadowsocks_userinfo_format(value) {
    if (type(value) != "string")
        return false;
    let first = index(value, ":");
    if (first <= 0 || first >= length(value) - 1)
        return false;
    let rest = substr(value, first + 1);
    let second = index(rest, ":");
    return second < 0 || index(substr(rest, second + 1), ":") < 0;
}

function process_shadowsocks(raw) {
    if (!starts_with(raw, "ss://"))
        return null;

    let body = substr(raw, 5);
    let fragment = "";
    let hash_pos = index(body, "#");
    if (hash_pos >= 0) {
        fragment = urldecode(substr(body, hash_pos + 1));
        body = substr(body, 0, hash_pos);
    }

    let query = "";
    let question_pos = index(body, "?");
    if (question_pos >= 0) {
        query = substr(body, question_pos + 1);
        body = substr(body, 0, question_pos);
    }

    let userinfo, hostport;
    let at_pos = rindex(body, "@");
    if (at_pos >= 0) {
        userinfo = substr(body, 0, at_pos);
        hostport = substr(body, at_pos + 1);
    }
    else {
        let decoded = base64_decode(body);
        if (!decoded)
            return null;
        at_pos = rindex(decoded, "@");
        if (at_pos < 0)
            return null;
        userinfo = substr(decoded, 0, at_pos);
        hostport = substr(decoded, at_pos + 1);
    }

    userinfo = urldecode(userinfo);
    if (!is_shadowsocks_userinfo_format(userinfo)) {
        let decoded = base64_decode(userinfo);
        if (!decoded)
            return null;
        userinfo = decoded;
    }

    let cred_colon = index(userinfo, ":");
    let host_port = parse_host_port(hostport);
    if (cred_colon <= 0)
        return null;
    let method = substr(userinfo, 0, cred_colon);
    let password = substr(userinfo, cred_colon + 1);
    if (method == "" || method == "ss" || password == "" || host_port[0] == "" || !valid_port(host_port[1]))
        return null;

    let params = parse_query(query);
    let plugin = params.plugin || "";
    let plugin_opts = params["plugin-opts"] || "";
    if (plugin != "" && plugin_opts == "") {
        let parsed_plugin = match(plugin, /^([^;]+);(.*)$/);
        if (parsed_plugin) {
            plugin = parsed_plugin[1];
            plugin_opts = parsed_plugin[2];
        }
    }

    let outbound = {
        type: "shadowsocks",
        tag: fragment != "" ? fragment : (host_port[0] + ":" + host_port[1]),
        share_link: raw,
        server: host_port[0],
        server_port: host_port[1],
        method: method,
        password: password
    };
    if (plugin != "")
        outbound.plugin = plugin;
    if (plugin_opts != "")
        outbound.plugin_opts = plugin_opts;
    return outbound;
}

function process_hysteria2(raw, url) {
    let mport = trim(as_string(url.query.mport || ""));
    let port_value = mport != "" ? mport : url.port;
    let server_ports = parse_hysteria2_server_ports(port_value);
    let server_port = normalize_port_number(as_string(port_value));
    if (url.host == "" || (server_ports == null && server_port == "") || url.userinfo == "")
        return null;

    let password = url.userinfo;
    if (password == "")
        return null;

    let tls = { enabled: true };
    if ((url.query.sni || "") != "")
        tls.server_name = url.query.sni;
    if (is_true(url.query.allowInsecure || url.query.insecure))
        tls.insecure = true;
    if ((url.query.alpn || "") != "")
        tls.alpn = split_csv(url.query.alpn);
    add_certificate_pins(tls, url.query.pinSHA256);
    add_xray_tls_verification(tls, url.query.pcs, url.query.vcn);

    let outbound = {
        type: "hysteria2",
        tag: url.fragment != "" ? url.fragment : (url.host + ":" + as_string(port_value)),
        share_link: raw,
        server: url.host,
        password: password,
        tls: tls
    };
    if (server_ports != null)
        outbound.server_ports = server_ports;
    else
        outbound.server_port = int(server_port, 10);

    if ((url.query.network || "") != "")
        outbound.network = url.query.network;
    if (is_integer_string(url.query.upmbps || ""))
        outbound.up_mbps = int(url.query.upmbps);
    if (is_integer_string(url.query.downmbps || ""))
        outbound.down_mbps = int(url.query.downmbps);
    if ((url.query.obfs || "") != "" && url.query.obfs != "none") {
        outbound.obfs = { type: url.query.obfs };
        if ((url.query["obfs-password"] || "") != "")
            outbound.obfs.password = url.query["obfs-password"];
    }
    return outbound;
}

function string_value(value) {
    return value == null ? "" : as_string(value);
}

function process_vmess_json(raw, decoded) {
    let vmess = json_decode_text(decoded);
    if (type(vmess) != "object")
        return null;

    let server = string_value(vmess.add);
    let port = int(vmess.port || 0);
    let uuid = string_value(vmess.id);
    if (server == "" || !valid_port(port) || uuid == "")
        return null;

    let outbound = {
        type: "vmess",
        tag: string_value(vmess.ps) != "" ? string_value(vmess.ps) : (server + ":" + port),
        share_link: raw,
        server: server,
        server_port: port,
        uuid: uuid,
        security: string_value(vmess.scy) != "" ? string_value(vmess.scy) : "auto"
    };

    let alter_id = int(vmess.aid || 0);
    if (as_string(vmess.aid) != "")
        outbound.alter_id = alter_id;

    let network = string_value(vmess.net);
    if (vmess.tls === true || vmess.tls == "tls" || vmess.tls == "true") {
        let fingerprint = normalize_utls_fingerprint(string_value(vmess.fp));
        let tls = { enabled: true };
        if (string_value(vmess.sni) != "")
            tls.server_name = string_value(vmess.sni);
        let alpn = tls_alpn_for_transport(split_csv(string_value(vmess.alpn)), network);
        if (length(alpn) > 0)
            tls.alpn = alpn;
        if (fingerprint != "")
            tls.utls = { enabled: true, fingerprint: fingerprint };
        outbound.tls = tls;
    }

    if (network == "ws") {
        outbound.transport = {
            type: "ws",
            path: string_value(vmess.path) != "" ? string_value(vmess.path) : "/"
        };
        if (string_value(vmess.host) != "")
            outbound.transport.headers = { Host: string_value(vmess.host) };
    }
    else if (network == "grpc") {
        outbound.transport = { type: "grpc" };
        if (string_value(vmess.path) != "")
            outbound.transport.service_name = string_value(vmess.path);
    }
    else if (network == "http" || network == "h2") {
        outbound.transport = { type: "http" };
        if (string_value(vmess.path) != "")
            outbound.transport.path = string_value(vmess.path);
        if (string_value(vmess.host) != "")
            outbound.transport.host = split_csv(string_value(vmess.host));
    }

    return outbound;
}

function process_vmess(raw) {
    if (!starts_with(raw, "vmess://"))
        return null;

    let encoded = substr(raw, 8);
    let hash_pos = index(encoded, "#");
    if (hash_pos >= 0)
        encoded = substr(encoded, 0, hash_pos);
    let decoded = base64_decode(encoded);
    if (!decoded)
        return null;
    if (index(decoded, "\r") >= 0 || index(decoded, "\n") >= 0)
        decoded = replace(decoded, /[\r\n]/g, "");
    let trimmed = trim(decoded);
    if (substr(trimmed, 0, 1) != "{" || substr(trimmed, length(trimmed) - 1) != "}")
        return null;
    return process_vmess_json(raw, trimmed);
}

function parse_share_link(line, repairing_cache) {
    if (starts_with(line, "vmess://"))
        return process_vmess(line);
    if (starts_with(line, "ss://"))
        return process_shadowsocks(line);

    let url = parse_url(line);
    if (!url)
        return null;

    try {
        if (url.scheme == "vless" || url.scheme == "trojan") {
            let outbound = url.scheme == "vless" ? process_vless(line, url) : process_trojan(line, url);
            if (!repairing_cache && outbound?.transport?.type == "unsupported") {
                warn("Unsupported proxy link transport; skipping entry\n");
                return null;
            }
            return outbound;
        }
        if (url.scheme == "hysteria2" || url.scheme == "hy2")
            return process_hysteria2(line, url);
    } catch (e) {
        if (repairing_cache && starts_with(as_string(e), INCOMPATIBLE_XRAY_OPTION))
            return null;
        if (as_string(e) != INVALID_CERTIFICATE_PIN)
            die(e);
        warn(e, "\n");
        return null;
    }
    if (match(url.scheme, /^socks/))
        return process_socks(line, url);
    return null;
}

function share_link_outbound(raw, tag) {
    let outbound = parse_share_link(raw);
    if (type(outbound) != "object")
        return false;

    outbound.tag = as_string(tag);
    delete outbound.share_link;
    delete outbound.remark;
    write_json(outbound);
    return true;
}

function clean_scalar(value) {
    value = trim(value);
    let first = substr(value, 0, 1);
    let last = substr(value, length(value) - 1);
    if (length(value) >= 2 && ((first == "\"" && last == "\"") || (first == "'" && last == "'")))
        return substr(value, 1, length(value) - 2);
    return value;
}

function leading_indent(value) {
    let m = match(as_string(value), /^[ \t]*/);
    return m ? length(m[0]) : 0;
}

function find_top_level_colon(value) {
    let depth = 0, quote = "", escaped = false;
    for (let i = 0; i < length(value); i++) {
        let char = substr(value, i, 1);
        if (quote != "") {
            if (escaped)
                escaped = false;
            else if (char == "\\")
                escaped = true;
            else if (char == quote)
                quote = "";
        }
        else if (char == "\"" || char == "'")
            quote = char;
        else if (char == "{" || char == "[")
            depth++;
        else if (char == "}" || char == "]")
            depth--;
        else if (char == ":" && depth == 0)
            return i;
    }
    return null;
}

function split_top_level(value, separator) {
    let result = [], depth = 0, quote = "", escaped = false, start = 0;
    for (let i = 0; i < length(value); i++) {
        let char = substr(value, i, 1);
        if (quote != "") {
            if (escaped)
                escaped = false;
            else if (char == "\\")
                escaped = true;
            else if (char == quote)
                quote = "";
        }
        else if (char == "\"" || char == "'")
            quote = char;
        else if (char == "{" || char == "[")
            depth++;
        else if (char == "}" || char == "]")
            depth--;
        else if (char == separator && depth == 0) {
            push(result, substr(value, start, i - start));
            start = i + 1;
        }
    }
    push(result, substr(value, start));
    return result;
}

function set_record_field(record, key, value) {
    key = clean_scalar(key);
    value = clean_scalar(value);
    if (key == "")
        return;
    if (record.fields[key] == null)
        push(record.keys, key);
    record.fields[key] = value;
}

let parse_clash_map;

function parse_clash_pair(record, part, prefix) {
    part = trim(part);
    let colon = find_top_level_colon(part);
    if (colon == null)
        return;
    let key = clean_scalar(substr(part, 0, colon));
    let value = trim(substr(part, colon + 1));
    if (substr(value, 0, 1) == "{" && substr(value, length(value) - 1) == "}")
        parse_clash_map(record, value, prefix + key + ".");
    else
        set_record_field(record, prefix + key, value);
}

parse_clash_map = function(record, value, prefix) {
    value = trim(value);
    if (substr(value, 0, 1) == "{")
        value = substr(value, 1);
    if (substr(value, length(value) - 1) == "}")
        value = substr(value, 0, length(value) - 1);

    for (let part in split_top_level(value, ","))
        parse_clash_pair(record, part, prefix);
};

function empty_clash_record() {
    return {
        fields: {},
        keys: [],
        context: "",
        context_indent: -1
    };
}

function clash_record_has_fields(record) {
    return length(record.keys) > 0;
}

function emit_clash_record(records, record) {
    if (!clash_record_has_fields(record))
        return empty_clash_record();

    let item = {};
    for (let key in record.keys) {
        if (record.fields[key] != null)
            item[key] = record.fields[key];
    }
    push(records, item);
    return empty_clash_record();
}

let clash_nested_keys = {
    "ws-opts": true,
    "grpc-opts": true,
    "reality-opts": true,
    "obfs-opts": true,
    headers: true
};

function parse_clash_block_line(record, line) {
    let indent = leading_indent(line);
    let text = trim(line);
    if (text == "")
        return;

    let colon = index(text, ":");
    if (colon < 0)
        return;

    let key = clean_scalar(substr(text, 0, colon));
    let value = trim(substr(text, colon + 1));

    if (record.context != "" && indent <= record.context_indent) {
        record.context = "";
        record.context_indent = -1;
    }

    if (value == "") {
        if (clash_nested_keys[key]) {
            if (record.context != "" && indent > record.context_indent)
                record.context = record.context + "." + key;
            else
                record.context = key;
            record.context_indent = indent;
        }
        return;
    }

    let full_key = key;
    if (record.context != "" && indent > record.context_indent)
        full_key = record.context + "." + key;
    set_record_field(record, full_key, value);
}

function is_clash_proxies_header(line) {
    let text = trim(line);
    return text == "proxies:" || match(text, /^proxies:\s*#/);
}

function clash_yaml_records(input_file) {
    let data = read_file(input_file);
    if (data == null)
        return [];

    let records = [];
    let record = empty_clash_record();
    let in_proxies = false;

    for (let line in split(data, "\n")) {
        line = replace(line, /\r$/g, "");
        if (match(line, /^[ \t]*#/) != null)
            continue;
        let proxies_header = is_clash_proxies_header(line);

        if (in_proxies && match(line, /^[^ \t]/) && !proxies_header && !match(line, /^-[ \t]/)) {
            record = emit_clash_record(records, record);
            in_proxies = false;
        }

        if (proxies_header) {
            record = emit_clash_record(records, record);
            in_proxies = true;
        }
        else if (in_proxies) {
            if (match(line, /^[ \t]*-[ \t]*\{/)) {
                record = emit_clash_record(records, record);
                record = empty_clash_record();
                let map_value = replace(line, /^[ \t]*-[ \t]*/g, "");
                parse_clash_map(record, map_value, "");
                record = emit_clash_record(records, record);
            }
            else if (match(line, /^[ \t]*-[ \t]*/)) {
                record = emit_clash_record(records, record);
                record = empty_clash_record();
                let rest = replace(line, /^[ \t]*-[ \t]*/g, "");
                if (trim(rest) != "")
                    parse_clash_block_line(record, rest);
            }
            else if (clash_record_has_fields(record)) {
                parse_clash_block_line(record, line);
            }
        }
    }

    emit_clash_record(records, record);
    return records;
}

function normalize_packet_encoding(value) {
    value = as_string(value);
    return value == "xudp" || value == "packetaddr" ? value : "";
}

function normalized_clash_alpn(value) {
    return replace(replace(replace(as_string(value), /^\[/g, ""), /\]$/g, ""), /\s+/g, "");
}

function add_clash_tls(outbound, options) {
    let enabled = options.always || is_true(options.tls) || options.sni != "" ||
        length(tls_alpn_for_transport(split_csv(options.alpn), options.network)) > 0 ||
        options.fingerprint != "" || options.reality_public_key != "";
    if (!enabled)
        return;

    let tls = { enabled: true };
    if (options.sni != "")
        tls.server_name = options.sni;
    if (is_true(options.skip_verify))
        tls.insecure = true;
    let alpn = tls_alpn_for_transport(split_csv(options.alpn), options.network);
    if (length(alpn) > 0)
        tls.alpn = alpn;

    if (options.reality_public_key != "") {
        tls.utls = {
            enabled: true,
            fingerprint: options.fingerprint != "" ? options.fingerprint : "chrome"
        };
        tls.reality = { enabled: true, public_key: options.reality_public_key };
        if (options.reality_short_id != "")
            tls.reality.short_id = options.reality_short_id;
    }
    else if (options.fingerprint != "") {
        tls.utls = { enabled: true, fingerprint: options.fingerprint };
    }

    outbound.tls = tls;
}

function add_clash_transport(outbound, options) {
    if (options.network == "ws") {
        outbound.transport = {
            type: "ws",
            path: options.ws_path != "" ? options.ws_path : "/"
        };
        if (options.ws_host != "")
            outbound.transport.headers = { Host: options.ws_host };
    }
    else if (options.network == "grpc") {
        outbound.transport = { type: "grpc" };
        if (options.grpc_service_name != "")
            outbound.transport.service_name = options.grpc_service_name;
    }
}

function parse_clash_record(record) {
    let proxy_type = lc(as_string(record.type));
    let name = as_string(record.name);
    let server = as_string(record.server);
    let port = int(record.port || 0);
    let hy2_ports = (proxy_type == "hysteria2" || proxy_type == "hy2") ? trim(record.ports) : "";
    if (name == "")
        name = server + ":" + as_string(record.port);
    if (proxy_type == "" || server == "" || (hy2_ports == "" && !valid_port(port)))
        return null;

    let options = {
        tls: as_string(record.tls),
        skip_verify: as_string(record["skip-cert-verify"]),
        sni: as_string(record.sni || record.servername),
        network: lc(as_string(record.network)),
        ws_path: as_string(record["ws-opts.path"]),
        ws_host: as_string(record["ws-opts.headers.Host"]),
        grpc_service_name: as_string(record["grpc-opts.grpc-service-name"]),
        reality_public_key: as_string(record["reality-opts.public-key"]),
        reality_short_id: as_string(record["reality-opts.short-id"]),
        alpn: normalized_clash_alpn(record.alpn || ""),
        fingerprint: normalize_utls_fingerprint(as_string(record["client-fingerprint"] || record.fingerprint))
    };

    if (proxy_type == "ss" || proxy_type == "shadowsocks") {
        let method = as_string(record.cipher);
        let password = as_string(record.password);
        if (method == "" || method == "ss" || password == "")
            return null;
        return { type: "shadowsocks", tag: name, server: server, server_port: port, method: method, password: password };
    }
    if (proxy_type == "vmess") {
        let uuid = as_string(record.uuid);
        if (uuid == "")
            return null;
        let outbound = {
            type: "vmess",
            tag: name,
            server: server,
            server_port: port,
            uuid: uuid,
            security: as_string(record.cipher) != "" ? as_string(record.cipher) : "auto"
        };
        if (as_string(record.alterId || record["alter-id"]) != "")
            outbound.alter_id = int(record.alterId || record["alter-id"]);
        add_clash_tls(outbound, options);
        add_clash_transport(outbound, options);
        return outbound;
    }
    if (proxy_type == "vless") {
        let uuid = as_string(record.uuid);
        let flow = as_string(record.flow);
        let packet_encoding = normalize_packet_encoding(record["packet-encoding"] || record.packetEncoding || "");
        let encryption = normalize_vless_encryption(record.encryption || "");
        if (uuid == "" || !vless_flow.supported(flow))
            return null;
        let outbound = { type: "vless", tag: name, server: server, server_port: port, uuid: uuid };
        if (encryption != "")
            outbound.encryption = encryption;
        if (flow != "")
            outbound.flow = flow;
        if (packet_encoding != "")
            outbound.packet_encoding = packet_encoding;
        add_clash_tls(outbound, options);
        add_clash_transport(outbound, options);
        return outbound;
    }
    if (proxy_type == "trojan") {
        let password = as_string(record.password);
        if (password == "")
            return null;
        let outbound = { type: "trojan", tag: name, server: server, server_port: port, password: password };
        options.always = true;
        add_clash_tls(outbound, options);
        add_clash_transport(outbound, options);
        return outbound;
    }
    if (proxy_type == "hysteria2" || proxy_type == "hy2") {
        let password = as_string(record.password);
        if (password == "")
            return null;
        let outbound = { type: "hysteria2", tag: name, server: server, password: password, tls: { enabled: true } };
        if (hy2_ports == "") {
            outbound.server_port = port;
        }
        else {
            let ports = parse_hysteria2_server_ports(hy2_ports);
            let fixed = normalize_port_number(hy2_ports);
            if (ports != null)
                outbound.server_ports = ports;
            else if (fixed != "")
                outbound.server_port = int(fixed, 10);
            else
                return null;
            let interval = trim(record["hop-interval"]);
            if (interval != "") {
                let bounds = match(interval, /^([0-9]+)(-([0-9]+))?$/);
                if (!bounds || int(bounds[1], 10) <= 0 || (bounds[3] && int(bounds[3], 10) < int(bounds[1], 10)))
                    return null;
                outbound.hop_interval = bounds[1] + "s";
                if (bounds[3])
                    outbound.hop_interval_max = bounds[3] + "s";
            }
        }
        if (options.sni != "")
            outbound.tls.server_name = options.sni;
        let fingerprint = trim(record.fingerprint);
        if (fingerprint != "") {
            let hex = lc(replace(fingerprint, /:/g, ""));
            if (!match(hex, /^[0-9a-f]{64}$/))
                return null;
            // Mihomo authenticates the leaf or anchors the chain at the
            // pinned certificate, like Xray's certificate pin policy.
            add_xray_tls_verification(outbound.tls, hex, record["name-cert-verify"]);
        }
        else if (is_true(options.skip_verify))
            outbound.tls.insecure = true;
        if (options.alpn != "")
            outbound.tls.alpn = split_csv(options.alpn);
        let obfs = as_string(record.obfs);
        let obfs_password = as_string(record["obfs-password"] || record["obfs-opts.password"]);
        if (obfs != "" && obfs != "none") {
            outbound.obfs = { type: obfs };
            if (obfs_password != "")
                outbound.obfs.password = obfs_password;
        }
        return outbound;
    }
    if (proxy_type == "socks5" || proxy_type == "socks") {
        if (is_true(options.tls))
            return null;
        let outbound = { type: "socks", tag: name, server: server, server_port: port, version: "5",
            __forkop_socks_transport_checked: SOCKS_TRANSPORT_CHECK_VERSION };
        let detour = trim(record["dialer-proxy"]);
        if (detour != "")
            outbound.detour = detour;
        if (as_string(record.username) != "")
            outbound.username = as_string(record.username);
        if (as_string(record.password) != "")
            outbound.password = as_string(record.password);
        return outbound;
    }
    return null;
}

function normalize_clash_yaml(input_file, output_file) {
    let outbounds = [];
    let skipped = 0;

    for (let record in clash_yaml_records(input_file)) {
        let outbound = parse_clash_record(record);
        if (outbound)
            push(outbounds, outbound);
        else
            skipped++;
    }

    if (length(outbounds) == 0) {
        fs.unlink(output_file);
        return false;
    }

    return write_json_file(output_file, {
        version: 1,
        format: "clash-yaml",
        skipped: skipped,
        outbounds: outbounds
    });
}

function write_uri_list_data(data, output_file) {
    data = as_string(data);
    if (index(data, "\r") >= 0)
        data = replace(data, /\r/g, "");

    let output = common.open_private_file(output_file);
    if (!output)
        return false;

    let added = 0;
    let skipped = 0;
    output.write("{\"version\":1,\"format\":\"uri-list\",\"outbounds\":[");

    for (let line in split(data, "\n")) {
        if (index(line, "\r") >= 0)
            line = replace(line, /\r/g, "");
        line = trim(line);
        if (line != "" && !starts_with(line, "#")) {
            let outbound = parse_share_link(line);
            if (outbound) {
                if (added > 0)
                    output.write(",");
                output.write(sprintf("%J", outbound));
                added++;
            }
            else {
                skipped++;
            }
        }
    }

    output.write("],\"skipped\":" + skipped + "}\n");
    output.close();

    if (added == 0) {
        fs.unlink(output_file);
        return false;
    }
    return true;
}

let metadata_allowed_keys = {
    "profile-title": true,
    "subscription-userinfo": true,
    "profile-web-page-url": true,
    "support-url": true,
    "announce": true,
    "announce-url": true,
    "subscription-refill-date": true,
    "content-disposition": true
};

function metadata_new_store() {
    return {
        values: {},
        seen: {},
        order: []
    };
}

function write_metadata_compact_json(store) {
    print("{");
    for (let i = 0; i < length(store.order); i++) {
        let key = store.order[i];
        if (i > 0)
            print(",");
        print(sprintf("%J", key), ":", sprintf("%J", store.values[key]));
    }
    print("}\n");
}

function add_metadata_entry(store, key, value) {
    key = lc(trim(key));
    value = replace(trim(value), /\r/g, "");
    if (!metadata_allowed_keys[key] || value == "")
        return;

    if (!store.seen[key]) {
        push(store.order, key);
        store.seen[key] = true;
    }
    store.values[key] = value;
}

function parse_metadata_line(store, line) {
    line = trim(line);
    let colon = index(line, ":");
    if (colon <= 0)
        return;

    add_metadata_entry(store, substr(line, 0, colon), substr(line, colon + 1));
}

function metadata_headers_store(input_file) {
    let data = read_file(input_file);
    let store = metadata_new_store();

    if (data != null) {
        for (let line in split(data, "\n"))
            parse_metadata_line(store, line);
    }

    return store;
}

function metadata_headers_json(input_file) {
    write_metadata_compact_json(metadata_headers_store(input_file));
    return true;
}

function metadata_body_store_from_data(data) {
    let store = metadata_new_store();
    let line_no = 0;

    if (data != null) {
        for (let line in split(data, "\n")) {
            line_no++;
            if (line_no > 20)
                break;

            line = trim(line);
            if (starts_with(line, "#"))
                line = replace(line, /^#[ \t]*/g, "");
            else if (starts_with(line, "//"))
                line = replace(line, /^\/\/[ \t]*/g, "");
            else
                continue;

            parse_metadata_line(store, line);
        }
    }

    return store;
}

function metadata_body_store(input_file) {
    return metadata_body_store_from_data(read_file(input_file));
}

function metadata_body_store_with_base64_fallback(input_file) {
    let store = metadata_body_store(input_file);
    if (length(store.order) > 0)
        return store;

    let data = read_file(input_file);
    if (data == null)
        return store;

    let decoded = base64_decode(replace(as_string(data), /[\r\n\t ]/g, ""));
    if (decoded == null || decoded == "")
        return store;

    return metadata_body_store_from_data(decoded);
}

function metadata_body_json(input_file) {
    write_metadata_compact_json(metadata_body_store(input_file));
    return true;
}

function metadata_trim_text(value) {
    return trim(as_string(value));
}

function metadata_clean_text(value, max, decode_base64) {
    value = as_string(value);
    if (decode_base64 && lc(substr(value, 0, 7)) == "base64:") {
        let decoded = base64_decode(substr(value, 7));
        value = decoded == null ? "" : decoded;
    }

    let cleaned = "";
    let last_space = false;
    for (let i = 0; i < length(value); i++) {
        let char = substr(value, i, 1);
        let code = ord(char);
        if (code < 32 || code == 127)
            char = " ";

        if (char == " ") {
            if (!last_space)
                cleaned += " ";
            last_space = true;
        }
        else {
            cleaned += char;
            last_space = false;
        }
    }

    cleaned = trim(cleaned);
    if (cleaned == "")
        return null;
    return length(cleaned) > max ? substr(cleaned, 0, max) : cleaned;
}

function metadata_has_control_or_space(value) {
    value = as_string(value);
    for (let i = 0; i < length(value); i++) {
        let code = ord(substr(value, i, 1));
        if (code <= 32 || code == 127)
            return true;
    }
    return false;
}

function metadata_clean_url(value) {
    let cleaned = metadata_trim_text(value);
    if (cleaned == "" || length(cleaned) > 2048)
        return null;
    if (!starts_with(cleaned, "http://") && !starts_with(cleaned, "https://"))
        return null;
    return metadata_has_control_or_space(cleaned) ? null : cleaned;
}

function metadata_clean_number(value) {
    value = metadata_trim_text(value);
    if (value == "")
        return null;
    for (let i = 0; i < length(value); i++) {
        let code = ord(substr(value, i, 1));
        if (code < 48 || code > 57)
            return null;
    }
    return value;
}

function metadata_replace_path_separators(value) {
    let result = "";
    for (let i = 0; i < length(value); i++) {
        let char = substr(value, i, 1);
        result += (char == "/" || char == "\\") ? "_" : char;
    }
    return result;
}

function metadata_content_disposition_filename(value) {
    value = as_string(value);
    let filename = null;
    let quoted_marker = "filename=\"";
    let quoted_pos = index(value, quoted_marker);
    if (quoted_pos >= 0) {
        let rest = substr(value, quoted_pos + length(quoted_marker));
        let quote_end = index(rest, "\"");
        filename = quote_end >= 0 ? substr(rest, 0, quote_end) : rest;
    }
    else {
        let marker = "filename=";
        let pos = index(value, marker);
        if (pos < 0)
            return null;

        let rest = substr(value, pos + length(marker));
        let semicolon = index(rest, ";");
        filename = semicolon >= 0 ? substr(rest, 0, semicolon) : rest;
        if (length(filename) > 0 && substr(filename, 0, 1) == "\"")
            filename = substr(filename, 1);
        if (length(filename) > 0 && substr(filename, length(filename) - 1) == "\"")
            filename = substr(filename, 0, length(filename) - 1);
    }

    filename = metadata_clean_text(filename, 120, false);
    if (filename == null)
        return null;

    filename = metadata_replace_path_separators(filename);
    return filename == "" ? null : filename;
}

function metadata_number_value(value) {
    return value == null ? 0 : int(value, 10);
}

function metadata_parse_userinfo(value) {
    let result = {};

    for (let item in split(as_string(value), ";")) {
        item = trim(item);
        let equals = index(item, "=");
        if (equals < 0)
            continue;

        let key = lc(trim(substr(item, 0, equals)));
        let number = metadata_clean_number(substr(item, equals + 1));
        if (number == null)
            continue;

        if (key == "upload" || key == "download" || key == "total" || key == "expire")
            result[key] = number;
    }

    return result;
}

function metadata_ui_object(raw) {
    raw = object_or_empty(raw);

    let title = metadata_clean_text(raw["profile-title"], 120, true);
    let web_page_url = metadata_clean_url(raw["profile-web-page-url"]);
    let support_url = metadata_clean_url(raw["support-url"]);
    let announce = metadata_clean_text(raw["announce"], 500, true);
    let announce_url = metadata_clean_url(raw["announce-url"]);
    let refill_date = metadata_clean_number(raw["subscription-refill-date"]);
    let file_name = metadata_content_disposition_filename(raw["content-disposition"]);
    let server_description = metadata_clean_text(
        object_or_empty(raw.meta).serverDescription || raw["server-description"],
        160,
        false
    );
    let userinfo = metadata_parse_userinfo(raw["subscription-userinfo"]);

    let upload = userinfo.upload;
    let download = userinfo.download;
    let total = userinfo.total;
    let expire = userinfo.expire;
    let has_traffic = upload != null || download != null || total != null || expire != null;
    let used = metadata_number_value(upload) + metadata_number_value(download);
    let total_value = metadata_number_value(total);

    let result = { version: 1 };
    if (title != null)
        result.title = title;
    if (has_traffic) {
        let traffic = {
            used: used,
            isUnlimited: !(total != null && total_value > 0)
        };
        if (upload != null)
            traffic.upload = metadata_number_value(upload);
        if (download != null)
            traffic.download = metadata_number_value(download);
        if (total != null && total_value > 0) {
            traffic.total = total_value;
            let remaining = total_value - used;
            traffic.remaining = remaining < 0 ? 0 : remaining;
        }
        result.traffic = traffic;
    }
    if (expire != null && metadata_number_value(expire) > 0)
        result.expire = metadata_number_value(expire);
    if (refill_date != null && metadata_number_value(refill_date) > 0)
        result.refillDate = metadata_number_value(refill_date);
    if (web_page_url != null)
        result.webPageUrl = web_page_url;
    if (support_url != null)
        result.supportUrl = support_url;
    if (announce != null)
        result.announce = announce;
    if (announce_url != null)
        result.announceUrl = announce_url;
    if (file_name != null)
        result.fileName = file_name;
    if (server_description != null)
        result.serverDescription = server_description;

    return result;
}

function metadata_ui_json(raw_path) {
    let result = metadata_ui_object(read_json_file(raw_path));
    if (length(keys(result)) > 1)
        write_json(result);
    return true;
}

function metadata_extract_ui_json(headers_file, body_file) {
    let raw = metadata_body_store_with_base64_fallback(body_file).values;
    let headers = metadata_headers_store(headers_file).values;
    for (let key, value in headers)
        raw[key] = value;
    let body = read_json_file(body_file);
    if (type(body) == "object" && type(body.meta) == "object")
        raw.meta = body.meta;

    let result = metadata_ui_object(raw);
    if (length(keys(result)) > 1)
        write_json(result);
    return true;
}

function is_metadata_preamble_line(line) {
    let trimmed = trim(line);
    let m = match(trimmed, /^(#|\/\/)[ \t]*([A-Za-z0-9][A-Za-z0-9_-]*)[ \t]*:/);
    return m && metadata_allowed_keys[lc(m[2])];
}

function normalize_uri_list_stream(input, output_file, strip_metadata) {
    let output = common.open_private_file(output_file);
    if (!output)
        return false;

    let added = 0;
    let skipped = 0;
    let line_no = 0;
    output.write("{\"version\":1,\"format\":\"uri-list\",\"outbounds\":[");

    while (true) {
        let line = input.read("line");
        if (line == null)
            break;
        line_no++;
        line = trim(line);
        if (strip_metadata && line_no <= 20 && is_metadata_preamble_line(line))
            continue;
        if (line != "" && !starts_with(line, "#")) {
            let outbound = parse_share_link(line);
            if (outbound) {
                if (added > 0)
                    output.write(",");
                output.write(sprintf("%J", outbound));
                added++;
            }
            else {
                skipped++;
            }
        }
    }

    output.write("],\"skipped\":" + skipped + "}\n");
    output.close();

    if (added == 0) {
        fs.unlink(output_file);
        return false;
    }
    return true;
}

function file_looks_like_uri_list(input_file) {
    let input = fs.open(input_file, "r");
    if (!input)
        return false;

    let line_no = 0;
    while (line_no < 200) {
        let line = input.read("line");
        if (line == null)
            break;
        line_no++;
        line = trim(line);
        if (line == "" || starts_with(line, "#") || is_metadata_preamble_line(line))
            continue;
        if (is_supported_share_link(line)) {
            input.close();
            return true;
        }
        if (substr(line, 0, 1) == "{" || substr(line, 0, 1) == "[" || index(line, "proxies:") >= 0) {
            input.close();
            return false;
        }
    }

    input.close();
    return false;
}

function write_uri_list_file(input_file, output_file, strip_metadata) {
    let input = fs.open(input_file, "r");
    if (!input)
        return false;
    let ok = normalize_uri_list_stream(input, output_file, strip_metadata);
    input.close();
    return ok;
}

function publish_uri_list(output_file, writer) {
    let temporary = fs.popen("mktemp " + shell_quote(output_file + ".forkop.XXXXXX"), "r");
    if (temporary == null)
        return false;
    let stage = trim(temporary.read("line") || "");
    if (temporary.close() != 0 || stage == "")
        return false;
    try {
        if (writer(stage) && fs.rename(stage, output_file))
            return true;
    } catch (e) {
        fs.unlink(stage);
        die(e);
    }
    fs.unlink(stage);
    return false;
}

function normalize_uri_list_data(data, output_file) {
    return publish_uri_list(output_file, stage => write_uri_list_data(data, stage));
}

function normalize_uri_list_file(input_file, output_file, strip_metadata) {
    return publish_uri_list(output_file, stage => write_uri_list_file(input_file, stage, strip_metadata));
}

function normalize_uri_list(input_file, output_file) {
    return normalize_uri_list_file(input_file, output_file, false);
}

function strip_metadata_preamble_data(data) {
    data = as_string(data);
    let offset = 0;
    let changed = false;

    for (let line_no = 1; line_no <= 20 && offset <= length(data); line_no++) {
        let rest = substr(data, offset);
        let newline_pos = index(rest, "\n");
        let line = newline_pos >= 0 ? substr(rest, 0, newline_pos) : rest;
        if (is_metadata_preamble_line(line)) {
            changed = true;
            break;
        }
        if (newline_pos < 0)
            break;
        offset += newline_pos + 1;
    }

    if (!changed)
        return data;

    let result = [];
    let line_no = 0;

    for (let line in split(data, "\n")) {
        line_no++;
        let text = replace(line, /\r$/g, "");
        if (line_no <= 20) {
            if (is_metadata_preamble_line(text))
                continue;
        }
        push(result, text);
    }

    return join("\n", result);
}

function content_is_clash_yaml(data) {
    for (let line in split(data, "\n")) {
        if (match(line, /^[ \t]*proxies:[ \t]*(#.*)?$/))
            return true;
    }
    return false;
}

function xray_first_array_object(value) {
    value = array_or_empty(value);
    return length(value) > 0 && type(value[0]) == "object" ? value[0] : {};
}

function xray_first_string(values) {
    for (let value in values) {
        value = as_string(value);
        if (value != "")
            return value;
    }
    return "";
}

function xray_valid_port_value(value) {
    let value_type = type(value);
    if (value_type == "int" || value_type == "double")
        return valid_port(value) ? int(value) : null;

    value = as_string(value);
    if (!is_integer_string(value))
        return null;

    let port = int(value, 10);
    return valid_port(port) ? port : null;
}

function xray_alpn(value) {
    if (type(value) == "array")
        return value;

    let text = as_string(value);
    return text != "" ? split_csv(text) : [];
}

function xray_add_utls(tls, fingerprint) {
    fingerprint = normalize_utls_fingerprint(fingerprint);
    if (fingerprint != "")
        tls.utls = { enabled: true, fingerprint: fingerprint };
}

function xray_config_fields(value, names, preserve_unknown) {
    // Xray's JSON decoder matches fields case-insensitively. Keep the values
    // as provided, including case-sensitive outbound tags and selectors.
    let canonical = {}, fields = {};
    for (let name in names)
        canonical[lc(name)] = name;
    for (let key, item in object_or_empty(value)) {
        let name = canonical[lc(key)];
        if (name != null || preserve_unknown)
            fields[name ?? key] = item;
    }
    return fields;
}

function xray_stream_fields(value) {
    let stream = xray_config_fields(value, ["security", "method", "network", "tlsSettings", "realitySettings",
        "rawSettings", "tcpSettings", "wsSettings", "grpcSettings", "httpSettings", "httpupgradeSettings",
        "xhttpSettings", "splithttpSettings", "hysteriaSettings", "sockopt", "finalmask"]);
    if (type(stream.finalmask) == "object") {
        stream.finalmask = xray_config_fields(stream.finalmask, ["tcp", "udp", "quicParams"], true);
        if (type(stream.finalmask.tcp) == "array") {
            stream.finalmask.tcp = map(stream.finalmask.tcp, mask => {
                if (type(mask) != "object")
                    return mask;
                let fields = xray_config_fields(mask, ["type", "settings"], true);
                if (fields.type == "fragment" && type(fields.settings) == "object")
                    fields.settings = xray_config_fields(fields.settings,
                        ["packets", "length", "lengths", "delay", "delays", "maxSplit"], true);
                // Preserve unknown options so the existing compatibility check
                // can reject a mask it cannot reproduce.
                return fields;
            });
        }
    }
    return stream;
}

function xray_tls_fields(value) {
    return xray_config_fields(value, ["pinnedPeerCertSha256", "verifyPeerCertByName", "pinSHA256",
        "serverName", "server_name", "sni", "alpn", "allowInsecure", "insecure", "fingerprint", "fp",
        "password", "publicKey", "public_key", "shortId", "short_id", "supportX25519MLKEM768", "mldsa65Verify",
        "curvePreferences", "minVersion", "maxVersion", "cipherSuites"]);
}

function xray_stream_domain_strategy(stream, outbound_sockopt, supported) {
    let legacy = xray_options.normalize_domain_strategy(xray_config_fields(outbound_sockopt, ["domainStrategy"]).domainStrategy);
    let native = xray_options.normalize_domain_strategy(xray_config_fields(stream.sockopt, ["domainStrategy"]).domainStrategy);
    if (legacy.error || legacy.strategy != "" || native.error || (!supported && native.strategy != ""))
        die(INCOMPATIBLE_XRAY_OPTION + "sockopt.domainStrategy is unsupported");
    return native.strategy;
}

function xray_simple_sockopt(value) {
    if (value == null)
        return true;
    if (type(value) != "object")
        return false;
    for (let key, option in value) {
        let name = lc(key);
        if (name != "domainstrategy" && (name != "penetrate" || (option != null && type(option) != "bool")))
            return false;
    }
    return true;
}

function xray_stream_network(stream) {
    let network = lc(as_string(stream.method || stream.network));
    return network == "websocket" ? "ws" : network;
}

function xray_stream_error(stream) {
    let security = lc(as_string(stream.security));
    if (security != "" && security != "none" && security != "tls" && security != "xtls" && security != "reality")
        return "unsupported stream security";
    for (let settings in [stream.tlsSettings, stream.realitySettings]) {
        if (settings != null && type(settings) != "object")
            return "invalid stream security settings";
    }

    let network = xray_stream_network(stream);
    let settings;
    switch (network) {
    case "":
    case "raw":
    case "tcp":
        settings = stream.rawSettings ?? stream.tcpSettings;
        let header = xray_config_fields(settings, ["header"]).header;
        let header_type = lc(as_string(xray_config_fields(header, ["type"]).type));
        if (header != null && (type(header) != "object" || (header_type != "" && header_type != "none")))
            return "unsupported stream transport header";
        break;
    case "ws": settings = stream.wsSettings; break;
    case "grpc": settings = stream.grpcSettings; break;
    case "http":
    case "h2": settings = stream.httpSettings; break;
    case "httpupgrade": settings = stream.httpupgradeSettings; break;
    case "xhttp":
    case "splithttp": settings = stream.xhttpSettings ?? stream.splithttpSettings; break;
    default: return "unsupported stream transport";
    }
    if (settings != null && type(settings) != "object")
        return "invalid stream transport settings";
    let headers = xray_config_fields(settings, ["headers"]).headers;
    if (headers != null && type(headers) != "object")
        return "invalid stream transport settings";
    return "";
}

function xray_tls_from_stream(stream, network) {
    let security = lc(as_string(stream.security));
    if (security == "") {
        if (length(keys(object_or_empty(stream.realitySettings))) > 0)
            security = "reality";
        else if (length(keys(object_or_empty(stream.tlsSettings))) > 0)
            security = "tls";
    }

    if (security == "" || security == "none")
        return null;

    let settings = xray_tls_fields(security == "reality" ? stream.realitySettings : stream.tlsSettings);
    let tls = { enabled: true };
    let curves = xray_options.normalize_go_curves(settings.curvePreferences);
    if (curves.error)
        die(INCOMPATIBLE_XRAY_OPTION + curves.error);
    let ordinary_tls = security == "tls" && lc(as_string(settings.fingerprint)) == "unsafe";
    if (length(curves.curves)) {
        if (!ordinary_tls)
            die(INCOMPATIBLE_XRAY_OPTION + "tlsSettings.curvePreferences requires fingerprint=unsafe on TLS");
        if (as_string(settings.cipherSuites) != "" ||
            (settings.minVersion != null && index(["", "1.2", "1.3"], settings.minVersion) < 0) ||
            (settings.maxVersion != null && index(["", "1.2", "1.3"], settings.maxVersion) < 0) ||
            (settings.maxVersion == "1.2" &&
                (settings.minVersion == "1.3" ||
                    (length(curves.curves) == 1 && curves.curves[0] == "x25519mlkem768"))))
            die(INCOMPATIBLE_XRAY_OPTION + "unsupported TLS version or cipher settings with curvePreferences");
        tls.curve_preferences = curves.curves;
        if (settings.minVersion)
            tls.min_version = settings.minVersion;
        if (settings.maxVersion)
            tls.max_version = settings.maxVersion;
    }
    add_xray_tls_verification(tls, settings.pinnedPeerCertSha256, settings.verifyPeerCertByName);
    add_certificate_pins(tls, settings.pinSHA256);
    let server_name = xray_first_string([settings.serverName, settings.server_name, settings.sni]);
    let alpn = tls_alpn_for_transport(xray_alpn(settings.alpn), network);
    if (server_name != "")
        tls.server_name = server_name;
    if (is_true(settings.allowInsecure) || is_true(settings.insecure))
        tls.insecure = true;
    if (length(alpn) > 0)
        tls.alpn = alpn;

    if (!ordinary_tls)
        xray_add_utls(tls, settings.fingerprint || settings.fp || "");

    if (security == "reality") {
        tls.reality = { enabled: true };
        let public_key = xray_first_string([settings.password, settings.publicKey, settings.public_key]);
        let short_id = xray_first_string([settings.shortId, settings.short_id]);
        if (public_key != "")
            tls.reality.public_key = public_key;
        if (short_id != "")
            tls.reality.short_id = short_id;
        if (settings.supportX25519MLKEM768 != null)
            tls.reality.support_x25519mlkem768 = is_true(settings.supportX25519MLKEM768);
        let mldsa65_verify = as_string(settings.mldsa65Verify);
        if (mldsa65_verify != "")
            tls.reality.__forkop_mldsa65_verify = mldsa65_verify;
        if (!tls.utls)
            tls.utls = { enabled: true, fingerprint: "chrome" };
    }

    return tls;
}

function xray_xhttp_fields(value, depth) {
    let settings = xray_config_fields(xhttp_object_arg(value), [...XHTTP_OPTION_KEYS,
        "host", "path", "mode", "extra", "xhttpSettings", "downloadSettings"]);
    if (settings.xmux != null) {
        settings.xmux = xray_config_fields(xhttp_object_arg(settings.xmux), [
            "maxConcurrency", "max_concurrency", "maxConnections", "max_connections",
            "cMaxReuseTimes", "c_max_reuse_times", "hMaxRequestTimes", "h_max_request_times",
            "hMaxReusableSecs", "h_max_reusable_secs", "hKeepAlivePeriod", "h_keep_alive_period"
        ]);
        for (let key, value in settings.xmux)
            if (type(value) == "object")
                settings.xmux[key] = xray_config_fields(value, ["from", "to"]);
    }
    for (let key, value in settings) {
        if (type(value) == "object" && (key == "xmux" || key == "headers" ||
            key == "downloadSettings" || key == "h2Params"))
            continue;
        if (key == "extra" || key == "xhttpSettings") {
            if (depth < 3)
                settings[key] = xray_xhttp_fields(value, depth + 1);
        } else if (type(value) == "object") {
            settings[key] = xray_config_fields(value, ["from", "to"]);
        }
    }
    if (type(settings.downloadSettings) == "object" && length(keys(settings.downloadSettings)) == 1) {
        // The older envelope contains settings only and has no second endpoint.
        let envelope = xray_config_fields(settings.downloadSettings, ["xhttpSettings"]);
        if (type(envelope.xhttpSettings) == "object" && depth < 3)
            settings.downloadSettings = { xhttpSettings: xray_xhttp_fields(envelope.xhttpSettings, depth + 1) };
    }
    return settings;
}

function xray_transport_from_stream(stream, legacy_download_headers) {
    let network = xray_stream_network(stream);
    if (network == "" || network == "tcp" || network == "raw")
        return null;

    if (network == "ws") {
        let settings = xray_config_fields(stream.wsSettings, ["path", "headers", "host"]);
        let headers = object_or_empty(settings.headers);
        let host = as_string(settings.host);
        if (host != "") {
            headers = { ...headers };
            for (let name in keys(headers))
                if (lc(name) == "host")
                    delete headers[name];
            headers.Host = host;
        }
        let result = { type: "ws", path: as_string(settings.path || "/") };
        if (length(keys(headers)) > 0)
            result.headers = headers;
        return result;
    }

    if (network == "grpc") {
        let settings = xray_config_fields(stream.grpcSettings, ["serviceName", "service_name", "multiMode", "multi_mode"]);
        let result = { type: "grpc" };
        if (as_string(settings.serviceName || settings.service_name || "") != "")
            result.service_name = as_string(settings.serviceName || settings.service_name);
        if (is_true(settings.multiMode || settings.multi_mode))
            result.multi_mode = true;
        return result;
    }

    if (network == "http" || network == "h2") {
        let settings = xray_config_fields(stream.httpSettings, ["path", "host"]);
        let result = { type: "http" };
        if (type(settings.path) == "array" && length(settings.path) > 0)
            result.path = as_string(settings.path[0]);
        else if (as_string(settings.path || "") != "")
            result.path = as_string(settings.path);
        if (type(settings.host) == "array")
            result.host = settings.host;
        else if (as_string(settings.host || "") != "")
            result.host = split_csv(settings.host);
        return result;
    }

    if (network == "httpupgrade") {
        let settings = xray_config_fields(stream.httpupgradeSettings, ["path", "host", "headers"]);
        let result = { type: "httpupgrade" };
        if (as_string(settings.path || "") != "")
            result.path = as_string(settings.path);
        if (as_string(settings.host || "") != "")
            result.host = as_string(settings.host);
        if (type(settings.headers) == "object")
            result.headers = settings.headers;
        return result;
    }

    if (network == "xhttp" || network == "splithttp") {
        let settings = xray_xhttp_fields(stream.xhttpSettings || stream.splithttpSettings, 0);
        let result = {
            type: "xhttp",
            mode: as_string(settings.mode || "auto"),
            path: as_string(settings.path || "/"),
            x_padding_bytes: "100-1000",
            no_grpc_header: false,
            sc_max_each_post_bytes: 1000000,
            sc_min_posts_interval_ms: 30
        };
        if (result.mode != "auto" && result.mode != "packet-up" && result.mode != "stream-up" && result.mode != "stream-one")
            result.mode = "auto";
        if (as_string(settings.host || "") != "")
            result.host = as_string(settings.host);
        // Old Forkop share links put download headers beside extra.
        if (legacy_download_headers && type(settings.headers) == "object")
            result.headers = settings.headers;
        // Xray uses extra for every option except the outer host, path and mode.
        let penetrate = xray_config_fields(stream.sockopt, ["penetrate"]).penetrate;
        if (penetrate != null && type(penetrate) != "bool")
            die(INCOMPATIBLE_XRAY_OPTION + "sockopt.penetrate must be a boolean");
        if (penetrate === true && !xray_simple_sockopt(stream.sockopt))
            die(INCOMPATIBLE_XRAY_OPTION + "unsupported XHTTP sockopt.penetrate options");
        xhttp_apply_query_settings(result, settings.extra == null ? settings : { extra: settings.extra }, true,
            penetrate === true ? stream.sockopt : null);
        xhttp_apply_quic_params(result, stream.security, xray_tls_fields(stream.tlsSettings).alpn, stream.finalmask);
        return result;
    }

    return null;
}

xray_xhttp_download = function(download, legacy_download_headers, penetrated_sockopt) {
    if (type(download) != "object")
        die(INCOMPATIBLE_XRAY_OPTION + "invalid XHTTP downloadSettings");
    let destination = xray_config_fields(download, ["address", "port"]);
    let server = as_string(destination.address);
    let port = xray_valid_port_value(destination.port);
    download = xray_stream_fields(download);
    let settings = xray_xhttp_fields(download.xhttpSettings || download.splithttpSettings, 0);
    let extra = xhttp_object_arg(settings.extra);
    let security = lc(as_string(download.security || "none"));
    let network = lc(as_string(download.method || download.network || "xhttp"));
    let download_strategy = xray_stream_domain_strategy(download, null, true);
    if (!xray_simple_sockopt(download.sockopt))
        die(INCOMPATIBLE_XRAY_OPTION + "unsupported XHTTP downloadSettings.sockopt");
    if (penetrated_sockopt != null)
        download_strategy = xray_stream_domain_strategy({ sockopt: penetrated_sockopt }, null, true);
    if (download_strategy != "" && download.finalmask != null)
        die(INCOMPATIBLE_XRAY_OPTION + "sockopt.domainStrategy is unsupported with download FinalMask");
    if (server == "" || port == null || (network != "xhttp" && network != "splithttp") ||
        (security != "none" && security != "tls" && security != "reality") ||
        xray_stream_error({ ...download, network }) != "" ||
        settings.downloadSettings != null || extra.downloadSettings != null ||
        xhttp_object_arg(xhttp_object_arg(extra.xhttpSettings).extra).downloadSettings != null)
        die(INCOMPATIBLE_XRAY_OPTION + "unsupported XHTTP downloadSettings");
    let result = {
        server: server,
        server_port: port,
        transport: xray_transport_from_stream({
            ...download, network: "xhttp", xhttpSettings: settings
        }, legacy_download_headers)
    };
    delete result.transport.mode;
    if (security != "none")
        result.tls = xray_tls_from_stream(download, "xhttp");
    if (download_strategy != "")
        result.xray_domain_strategy = download_strategy;
    apply_xray_tcp_finalmask(result, download.finalmask);
    return result;
};

function xray_display_name(original_tag) {
    original_tag = as_string(original_tag);
    return original_tag;
}

function xray_plain_ipv6_literal(server) {
    if (!core_ip.valid_ipv6(server))
        return false;
    if (index(server, ".") >= 0) {
        let last_colon = rindex(server, ":");
        if (!core_ip.valid_ipv4(substr(server, last_colon + 1), false, true))
            return false;
        // The dotted quad occupies the last two groups, outside the prefix.
        server = substr(server, 0, last_colon + 1) + "0:0";
    }

    let parts = split(lc(server), "::");
    let groups = parts[0] == "" ? [] : split(parts[0], ":");
    if (length(parts) == 2) {
        let right = parts[1] == "" ? [] : split(parts[1], ":");
        while (length(groups) + length(right) < 8)
            push(groups, "0");
        push(groups, ...right);
    }
    // IPv4-mapped IPv6 has exactly five zero groups before ffff.
    return groups[5] != "ffff" || length(filter(slice(groups, 0, 5), group => match(group, /^0+$/))) != 5;
}

function xray_vless_literal_domain_strategy(outbound, stream, server) {
    if (index(["", "raw", "tcp"], xray_stream_network(stream)) < 0 ||
        index(["", "none", "tls", "xtls"], lc(as_string(stream.security))) < 0 ||
        stream.finalmask != null || outbound.sockopt != null || outbound.proxySettings != null ||
        as_string(outbound.sendThrough) != "" || as_string(outbound.targetStrategy) != "" ||
        length(keys(object_or_empty(stream.sockopt))) != 1)
        return "";

    // Both dialers bypass name resolution for a literal server. A hostname
    // would instead use a different DNS resolver and address retry policy.
    let strategy = lc(as_string(xray_config_fields(stream.sockopt, ["domainStrategy"]).domainStrategy));
    if (strategy == "forceipv4" && core_ip.valid_ipv4(server, false, true))
        return "ipv4_only";
    // Xray converts IPv4-mapped IPv6 to IPv4. Allow ordinary unscoped IPv6.
    if (strategy == "forceipv6" && xray_plain_ipv6_literal(server))
        return "ipv6_only";
    return "";
}

function xray_named_domain_strategy(outbound, stream, server, strategy) {
    if (strategy == "")
        return "";
    if (!match(server, /^[A-Za-z0-9._-]+$/) || core_ip.valid_ip(server) ||
        stream.finalmask != null || outbound.sockopt != null || outbound.proxySettings != null ||
        as_string(outbound.sendThrough) != "" || as_string(outbound.targetStrategy) != "" ||
        !xray_simple_sockopt(stream.sockopt))
        die(INCOMPATIBLE_XRAY_OPTION + "sockopt.domainStrategy is unsupported with this endpoint or dialer");
    return strategy;
}

function xray_config_display_name(config, fallback) {
    config = xray_config_fields(config, ["remarks", "remark", "name", "ps"]);
    let name = xray_first_string([config.remarks, config.remark, config.name, config.ps]);
    return name != "" ? name : fallback;
}

function xray_source_tag(outbound, fallback) {
    let tag = as_string(outbound.tag || "");
    return tag != "" ? tag : fallback;
}

function xray_tag_base(original_tag, config_index, config_count) {
    original_tag = as_string(original_tag);
    if (original_tag == "")
        original_tag = "server";
    return original_tag;
}

function convert_xray_vless(outbound, tag, stream, outbound_index) {
    let flat_fields = ["address", "port", "id", "flow", "encryption"];
    let settings = xray_config_fields(outbound.settings, ["vnext", ...flat_fields, "multiplex", "reverse"]);
    let mux = xray_options.normalize_multiplex(settings.multiplex, true);
    if (mux.error)
        die(INCOMPATIBLE_XRAY_OPTION + mux.error);
    if (settings.reverse != null && mux.params != null)
        die(INCOMPATIBLE_XRAY_OPTION + "VLESS settings.reverse is unsupported");
    let endpoint = settings;
    let user = settings;
    if (exists(settings, "vnext")) {
        // A mixed object must not silently select a different endpoint or account.
        for (let field in flat_fields)
            if (exists(settings, field))
                return null;
        if (mux.params != null)
            die(INCOMPATIBLE_XRAY_OPTION + "VLESS settings.multiplex requires flat settings");
        endpoint = xray_config_fields(xray_first_array_object(settings.vnext), ["address", "port", "users"]);
        user = xray_config_fields(xray_first_array_object(endpoint.users), ["id", "flow", "encryption"]);
    } else {
        if (settings.reverse != null ||
            type(settings.address) != "string" || trim(settings.address) == "" ||
            type(settings.id) != "string" || trim(settings.id) == "" ||
            (settings.flow != null && type(settings.flow) != "string") ||
            (settings.encryption != null && type(settings.encryption) != "string"))
            return null;
    }

    let server = as_string(endpoint.address || "");
    let port = xray_valid_port_value(endpoint.port);
    let uuid = as_string(user.id || "");
    if (server == "" || port == null || uuid == "")
        return null;
    let domain_strategy = xray_vless_literal_domain_strategy(outbound, stream, server);
    let xray_strategy = xray_stream_domain_strategy(stream, outbound.sockopt, true);

    let result = {
        type: "vless",
        tag: tag,
        server: server,
        server_port: port,
        uuid: uuid
    };
    if (domain_strategy != "")
        result.domain_strategy = domain_strategy;
    else if (xray_strategy != "")
        result.xray_domain_strategy = xray_named_domain_strategy(outbound, stream, server, xray_strategy);

    let flow = as_string(user.flow || "");
    if (!vless_flow.supported(flow))
        return null;
    if (flow != "")
        result.flow = flow;
    if (mux.params != null) {
        if (flow != "" && mux.params.maxInnerConns)
            die(INCOMPATIBLE_XRAY_OPTION + "VLESS settings.multiplex TCP pool is incompatible with Vision");
        if (mux.params.maxInnerConns && index(["xhttp", "splithttp"], xray_stream_network(stream)) >= 0)
            warn("Xray outbound #", outbound_index, ": settings.multiplex adds a second layer over XHTTP\n");
        result.xray_multiplex = mux.params;
    }
    let encryption = normalize_vless_encryption(user.encryption || "");
    if (encryption != "")
        result.encryption = encryption;

    let transport = xray_transport_from_stream(stream);
    let tls = xray_tls_from_stream(stream, xray_stream_network(stream));
    if (tls)
        result.tls = tls;
    if (transport)
        result.transport = transport;
    apply_xray_tcp_finalmask(result, stream.finalmask, stream.method || stream.network);

    return result;
}

function xray_outbound_detour(outbound) {
    let stream = xray_config_fields(outbound.streamSettings, ["sockopt"]);
    let detour = as_string(xray_config_fields(stream.sockopt, ["dialerProxy"]).dialerProxy);
    if (detour != "")
        return detour;

    detour = as_string(xray_config_fields(outbound.sockopt, ["dialerProxy"]).dialerProxy);
    if (detour == "")
        return trim(xray_config_fields(outbound.proxySettings, ["tag"]).tag);
    return detour;
}

function convert_xray_socks(outbound, tag) {
    let stream = xray_stream_fields(outbound.streamSettings);
    let security = lc(as_string(stream.security));
    let network = lc(as_string(stream.method || stream.network));
    let raw = xray_config_fields(stream.rawSettings || stream.tcpSettings, ["header"]);
    let header = lc(as_string(xray_config_fields(raw.header, ["type"]).type));
    let masks = object_or_empty(stream.finalmask);
    if ((security != "" && security != "none") ||
        (network != "" && network != "raw" && network != "tcp") ||
        (header != "" && header != "none") ||
        length(array_or_empty(masks.tcp)) || length(array_or_empty(masks.udp)))
        return null;
    let settings = xray_config_fields(outbound.settings, ["address", "port", "user", "pass", "password", "servers"]);
    let flat = settings.address != null;
    let servers = array_or_empty(settings.servers);
    if (!flat && length(servers) != 1)
        return null;
    let server_config = flat ? settings : xray_config_fields(servers[0], ["address", "port", "users"]);
    if (!flat && length(array_or_empty(server_config.users)) > 1)
        return null;
    let server = as_string(server_config.address || "");
    let port = xray_valid_port_value(server_config.port);
    if (server == "" || port == null)
        return null;
    let strategy = xray_stream_domain_strategy(stream, outbound.sockopt, true);

    let result = {
        type: "socks",
        tag: tag,
        server: server,
        server_port: port,
        version: "5",
        __forkop_socks_transport_checked: SOCKS_TRANSPORT_CHECK_VERSION
    };
    if (strategy != "")
        result.xray_domain_strategy = xray_named_domain_strategy(outbound, stream, server, strategy);

    // Keep an unresolved SOCKS detour for the compatibility filter, too.
    let detour = xray_outbound_detour(outbound);
    if (detour != "")
        result.detour = detour;
    let user = flat ? settings : xray_config_fields(xray_first_array_object(server_config.users), ["user", "pass", "password"]);
    if (as_string(user.user || "") != "")
        result.username = as_string(user.user);
    if (as_string(user.pass || user.password || "") != "")
        result.password = as_string(user.pass || user.password);

    return result;
}

function convert_xray_hysteria2(outbound, tag) {
    let settings = xray_config_fields(outbound.settings, ["version", "address", "server", "port", "auth", "password"]);
    let stream = xray_stream_fields(outbound.streamSettings);
    let hysteria_settings = xray_config_fields(stream.hysteriaSettings, ["version", "auth"]);
    let version = int(settings.version || hysteria_settings.version || 0);
    if (version != 2)
        return null;

    let server = as_string(settings.address || settings.server || "");
    let port = xray_valid_port_value(settings.port);
    let password = as_string(hysteria_settings.auth || settings.auth || settings.password || "");
    if (server == "" || port == null || password == "")
        return null;
    xray_stream_domain_strategy(stream, outbound.sockopt);
    let curves = xray_options.normalize_go_curves(xray_tls_fields(stream.tlsSettings).curvePreferences);
    if (curves.error || length(curves.curves))
        die(INCOMPATIBLE_XRAY_OPTION + "tlsSettings.curvePreferences is unsupported for Hysteria");

    let result = {
        type: "hysteria2",
        tag: tag,
        server: server,
        server_port: port,
        password: password,
        tls: { enabled: true }
    };

    let tls_settings = xray_tls_fields(stream.tlsSettings);
    let server_name = xray_first_string([tls_settings.serverName, tls_settings.server_name, tls_settings.sni]);
    if (server_name != "")
        result.tls.server_name = server_name;
    if (is_true(tls_settings.allowInsecure) || is_true(tls_settings.insecure))
        result.tls.insecure = true;
    add_xray_tls_verification(result.tls, tls_settings.pinnedPeerCertSha256, tls_settings.verifyPeerCertByName);
    let alpn = xray_alpn(tls_settings.alpn);
    if (length(alpn) > 0)
        result.tls.alpn = alpn;

    let udp_masks = object_or_empty(stream.finalmask).udp;
    if (type(udp_masks) == "array" && length(udp_masks) > 0) {
        let mask = xray_config_fields(udp_masks[0], ["type", "settings"]);
        let mask_settings = xray_config_fields(mask.settings, ["password", "packetSize"]);
        if (length(udp_masks) != 1 || mask.type != "salamander" || as_string(mask_settings.password) == "")
            return null;
        result.obfs = { type: "salamander", password: as_string(mask_settings.password) };
        let packet_size = trim(mask_settings.packetSize);
        if (packet_size != "") {
            let bounds = match(packet_size, /^([0-9]+)(-([0-9]+))?$/);
            if (!bounds)
                return null;
            result.obfs.type = "gecko";
            result.obfs.min_packet_size = int(bounds[1], 10);
            result.obfs.max_packet_size = int(bounds[3] || bounds[1], 10);
        }
    }

    return result;
}

function convert_xray_outbound(outbound, tag, index) {
    let protocol = lc(as_string(outbound.protocol || ""));
    if (protocol == "vless") {
        let stream = xray_stream_fields(outbound.streamSettings);
        let error = outbound.streamSettings != null && type(outbound.streamSettings) != "object" ?
            "invalid stream settings" : xray_stream_error(stream);
        if (error == "") {
            try {
                let result = convert_xray_vless(outbound, tag, stream, index);
                if (!result)
                    return null;
                if (subscription_reality_valid(result, true)) {
                    if (xray_config_fields(outbound.mux, ["enabled"]).enabled === true)
                        warn("Xray outbound #", index, ": legacy mux ignored for VLESS\n");
                    return result;
                }
                error = "invalid REALITY settings";
            } catch (e) {
                let message = as_string(e);
                if (starts_with(message, INCOMPATIBLE_XRAY_OPTION))
                    die(message + " (outbound #" + index + ")");
                error = as_string(e) == INVALID_CERTIFICATE_PIN ? INVALID_CERTIFICATE_PIN : "invalid stream transport settings";
            }
        }
        warn("Skipping Xray outbound #", index, ": ", error, "\n");
        return null;
    }
    if (protocol == "socks")
        return convert_xray_socks(outbound, tag);
    if (protocol == "hysteria") {
        try {
            return convert_xray_hysteria2(outbound, tag);
        } catch (e) {
            if (as_string(e) != INVALID_CERTIFICATE_PIN)
                die(e);
            warn("Skipping Xray outbound #", index, ": ", e, "\n");
        }
    }
    return null;
}

function xray_primary_source_tag(routing, planned) {
    let supported_tags = {};
    for (let item in planned)
        if (item.builtin == "")
            supported_tags[item.original_tag] = true;

    for (let rule in array_or_empty(routing.rules)) {
        let outbound_tag = as_string(xray_config_fields(rule, ["outboundTag"]).outboundTag || "");
        if (supported_tags[outbound_tag])
            return outbound_tag;
    }

    if (supported_tags["proxy"])
        return "proxy";

    for (let item in planned)
        if (item.builtin == "" && item.detour == "")
            return item.original_tag;

    for (let tag in keys(supported_tags))
        return tag;

    return "";
}

function xray_selected_tags(selectors, tagged_outbounds) {
    let result = [];
    for (let tag in sort(keys(tagged_outbounds))) {
        for (let selector in selectors) {
            if (type(selector) == "string" && starts_with(tag, selector)) {
                push(result, tag);
                break;
            }
        }
    }
    return result;
}

function xray_urltest_option_string(value) {
    value = as_string(value);
    return value != "" ? value : "";
}

function xray_observatory_fields(config) {
    let simple = config.observatory;
    let burst = config.burstObservatory || config.burst_observatory;
    let ping = xray_config_fields(burst, ["pingConfig", "ping_config"]);
    return {
        simple: type(simple) == "object" ? xray_config_fields(simple,
            ["subjectSelector", "probeURL", "probe_url", "probeInterval", "probe_interval", "enableConcurrency"]) : null,
        burst: type(burst) == "object" ? xray_config_fields(burst, ["subjectSelector"]) : null,
        ping: xray_config_fields(ping.pingConfig || ping.ping_config, [
            "destination", "url", "connectivity", "interval", "sampling", "timeout", "httpMethod"
        ])
    };
}

function xray_config_urltest_options(observers) {
    let observatory = object_or_empty(observers.simple);
    let ping_config = observers.ping;
    // Xray's leastLoad tolerance is a probe failure ratio, while Xrust URLTest
    // tolerance is a latency delta in milliseconds. Keep the Xrust defaults
    // explicit instead of copying a value with incompatible semantics.
    let result = {
        tolerance: 175,
        interrupt_exist_connections: true
    };

    let url = xray_first_string([
        ping_config.destination,
        ping_config.url,
        observatory.probeURL,
        observatory.probe_url
    ]);
    if (url != "")
        result.url = url;

    let interval = xray_first_string([
        ping_config.interval,
        observatory.probeInterval,
        observatory.probe_interval
    ]);
    if (interval != "")
        result.interval = interval;

    return result;
}

function xray_apply_urltest_options(group, options) {
    options = object_or_empty(options);
    for (let key in [ "url", "interval" ]) {
        let value = xray_urltest_option_string(options[key]);
        if (value != "")
            group[key] = value;
    }

    if (type(options.tolerance) == "int" || type(options.tolerance) == "double")
        group.tolerance = options.tolerance;
    if (options.interrupt_exist_connections === true || options.interrupt_exist_connections === false)
        group.interrupt_exist_connections = options.interrupt_exist_connections;
}

function xray_config_observatory(observers, tagged_outbounds, observer_id) {
    let observer = observers.simple ?? observers.burst;
    if (observer == null)
        return null;

    // Both Xray observers register the same feature. The simple observer is
    // registered first when a profile defines both types.
    let result = {
        id: observer_id,
        type: observers.simple != null ? "simple" : "burst",
        outbounds: map(xray_selected_tags(array_or_empty(observer.subjectSelector), tagged_outbounds),
            tag => tagged_outbounds[tag])
    };
    if (result.type == "simple") {
        let url = xray_first_string([observer.probeURL, observer.probe_url]);
        let interval = xray_first_string([observer.probeInterval, observer.probe_interval]);
        if (url != "")
            result.probeURL = url;
        if (interval != "")
            result.probeInterval = interval;
        if (observer.enableConcurrency != null)
            result.enableConcurrency = observer.enableConcurrency;
    }
    else {
        let ping = observers.ping;
        result.pingConfig = {};
        for (let key in [ "destination", "connectivity", "interval", "sampling", "timeout", "httpMethod" ])
            if (ping[key] != null)
                result.pingConfig[key] = ping[key];
        if (result.pingConfig.destination == null && type(ping.url) == "string")
            result.pingConfig.destination = ping.url;
    }
    return result;
}

function xray_balancer_plans(routing) {
    let result = [];
    for (let entry in array_or_empty(routing.balancers)) {
        let balancer = xray_config_fields(entry, ["tag", "selector", "strategy", "fallbackTag"]);
        let selectors = type(balancer.selector) == "string"
            ? split(balancer.selector, ",") : array_or_empty(balancer.selector);
        let tag = as_string(balancer.tag || "");
        if (tag == "" || length(selectors) == 0)
            continue;

        let options = xray_config_fields(balancer.strategy, ["type", "settings"]);
        let strategy_type = lc(as_string(options.type || "random"));
        let strategy = { type: ({
            random: "random", roundrobin: "roundRobin", leastping: "leastPing", leastload: "leastLoad"
        })[strategy_type] };
        if (strategy.type == null)
            continue;
        if (strategy.type == "leastLoad") {
            strategy.settings = xray_config_fields(options.settings, ["expected", "baselines", "maxRTT", "tolerance", "costs"]);
            if (type(strategy.settings.costs) == "array") {
                strategy.settings.costs = map(strategy.settings.costs,
                    cost => type(cost) == "object" ? xray_config_fields(cost, ["match", "regexp", "value"]) : cost);
            }
        }
        push(result, {
            tag,
            selectors,
            fallback: as_string(balancer.fallbackTag || ""),
            strategy
        });
    }

    return result;
}

function xray_balancer_builtin(outbound) {
    if (as_string(outbound.sendThrough) != "" || length(object_or_empty(outbound.streamSettings)) > 0 ||
        length(object_or_empty(outbound.proxySettings)) > 0 ||
        xray_config_fields(outbound.mux, ["enabled"]).enabled === true || xray_outbound_detour(outbound) != "")
        return "";

    let settings = object_or_empty(outbound.settings);
    let protocol = lc(as_string(outbound.protocol));
    if (protocol == "freedom") {
        let target_strategy = lc(as_string(outbound.targetStrategy));
        if (target_strategy != "" && target_strategy != "asis")
            return "";
        for (let key in keys(settings))
            if (lc(key) != "targetstrategy" && lc(key) != "domainstrategy" && lc(key) != "userlevel")
                return "";
        settings = xray_config_fields(settings, ["targetStrategy", "domainStrategy", "userLevel"]);
        let strategy = lc(as_string(settings.targetStrategy || settings.domainStrategy));
        if ((strategy == "" || strategy == "asis") && int(settings.userLevel || 0) == 0)
            return "direct";
    }
    if (protocol == "blackhole") {
        for (let key in keys(settings))
            if (lc(key) != "response")
                return "";
        let response = xray_config_fields(settings, ["response"]).response;
        response = lc(as_string(xray_config_fields(response, ["type"]).type));
        if (response == "" || response == "none")
            return "block";
    }
    return "";
}

function xray_convertible_outbounds(source_outbounds, has_balancers) {
    let referenced = {};
    for (let outbound in source_outbounds) {
        let detour = type(outbound) == "object" ? xray_outbound_detour(outbound) : "";
        if (detour != "")
            referenced[detour] = true;
    }
    let entries = [];
    for (let i = 0; i < length(source_outbounds); i++) {
        let outbound = source_outbounds[i];
        if (type(outbound) != "object")
            continue;
        let protocol = lc(as_string(outbound.protocol || ""));
        let source_tag = as_string(outbound.tag);
        let builtin = has_balancers || referenced[source_tag] ? xray_balancer_builtin(outbound) : "";
        let original_tag = xray_source_tag(outbound, (protocol || "server") + "-" + (i + 1));
        let converted = builtin == "" ? convert_xray_outbound(outbound, original_tag, i + 1) : { type: builtin };
        if (!converted)
            continue;
        push(entries, {
            original_tag, source_tag, converted, builtin, first: i == 0,
            detour: xray_outbound_detour(outbound)
        });
    }
    return entries;
}

function xray_plan_config_outbounds(source_outbounds, config_index, config_count, taken, has_balancers) {
    let entries = xray_convertible_outbounds(source_outbounds, has_balancers);
    let blocked = {}, dependents = {}, pending = [];
    for (let entry in entries) {
        if (entry.builtin == "block" && entry.source_tag != "")
            push(pending, entry.source_tag);
        else if (entry.detour != "" && entry.converted.type != "socks") {
            dependents[entry.detour] ||= [];
            push(dependents[entry.detour], entry.source_tag);
        }
    }
    for (let i = 0; i < length(pending); i++) {
        let tag = pending[i];
        if (tag != "" && !blocked[tag]) {
            blocked[tag] = true;
            push(pending, ...array_or_empty(dependents[tag]));
        }
    }
    let planned = [];
    let tagged_outbounds = {};
    let default_outbound = null;
    for (let item in entries) {
        // Xrust accepts a detour field for VLESS and Hysteria2 but does not
        // perform the nested dial. A plain blackhole can be represented as a
        // block at the provider tag. Other such chains cannot be imported.
        // SOCKS retains its detour for the existing compatibility diagnostic.
        if (item.detour != "" && item.converted.type != "socks") {
            if (!blocked[item.detour])
                continue;
            item.builtin = "block";
            item.converted = { type: "block" };
            item.detour = "";
        }
        let tag = common.allocate_tag(xray_tag_base(item.original_tag, config_index, config_count), taken);
        item.tag = tag;
        if (item.source_tag != "")
            tagged_outbounds[item.source_tag] = tag;
        if (item.first)
            default_outbound = item;
        push(planned, item);
    }

    return { planned, tagged_outbounds, default_outbound };
}

function xray_retag_planned_outbound(planned, tagged_outbounds, source_tag, new_base, taken) {
    source_tag = as_string(source_tag);
    new_base = as_string(new_base);
    if (source_tag == "" || new_base == "")
        return;

    for (let item in planned) {
        if (item.original_tag != source_tag)
            continue;

        let old_tag = as_string(item.tag || "");
        let new_tag = common.allocate_tag(new_base, taken);
        if (new_tag == old_tag)
            return;

        if (old_tag != "")
            common.release_tag(old_tag, taken);
        item.tag = new_tag;
        if (item.source_tag != "")
            tagged_outbounds[item.source_tag] = new_tag;
        return;
    }
}

function xray_server_description(config) {
    let meta = object_or_empty(object_or_empty(config).meta);
    return as_string(meta.serverDescription || meta.server_description || object_or_empty(config)["server-description"] || "");
}

function xray_add_converted_outbound(result, item, tagged_outbounds, visible, display_name, server_description) {
    let converted = item.converted;
    converted.tag = item.tag;
    if (visible && display_name != "")
        converted.remark = display_name;
    if (visible && as_string(server_description) != "")
        converted.__forkop_description = as_string(server_description);
    if (!visible)
        converted.__forkop_hidden = true;

    if (item.detour != "" && tagged_outbounds[item.detour])
        converted.detour = tagged_outbounds[item.detour];

    push(result, converted);
}

function xray_config_outbounds(config, config_index, config_count, taken) {
    let fields = xray_config_fields(config, ["outbounds", "routing", "observatory", "burstObservatory", "burst_observatory"]);
    let routing = xray_config_fields(fields.routing, ["rules", "balancers"]);
    let observers = xray_observatory_fields(fields);
    let balancers = xray_balancer_plans(routing);
    let source_outbounds = map(array_or_empty(fields.outbounds),
        outbound => type(outbound) == "object" ? xray_config_fields(outbound, [
            "protocol", "tag", "settings", "streamSettings", "sendThrough", "proxySettings", "mux", "sockopt", "targetStrategy"
        ]) : outbound);
    let plan = xray_plan_config_outbounds(source_outbounds, config_index, config_count, taken, length(balancers) > 0);
    let planned = plan.planned;
    let display_name = xray_config_display_name(config, "");
    let server_description = xray_server_description(config);
    let legacy_options = xray_config_urltest_options(observers);
    let visible_source_tags = {};
    let dependency_tags = {};
    let balancer_dependencies = {};
    let result = [];

    let legacy_tags = {};
    for (let item in planned)
        if (item.builtin == "" && item.source_tag != "")
            legacy_tags[item.source_tag] = true;
    let legacy_group = false;
    for (let balancer in balancers) {
        balancer.source_tags = xray_selected_tags(balancer.selectors, plan.tagged_outbounds);
        if (length(filter(balancer.source_tags, source => legacy_tags[source])) > 0)
            legacy_group = true;
    }
    if (!legacy_group) {
        let primary_tag = xray_primary_source_tag(routing, planned);
        if (primary_tag != "") {
            xray_retag_planned_outbound(planned, plan.tagged_outbounds, primary_tag, display_name, taken);
            visible_source_tags[primary_tag] = true;
        }
    }

    let observer = xray_config_observatory(observers, plan.tagged_outbounds, "xray-" + (config_index + 1));
    for (let balancer in balancers) {
        let fallback = plan.tagged_outbounds[balancer.fallback] || "";
        let default_tag = balancer.fallback == "" ? plan.default_outbound?.tag : null;
        let group_base = length(balancers) == 1 && display_name != "" ? display_name : balancer.tag;
        let group_tag = common.allocate_tag(group_base || "server", taken);
        let native = { strategy: balancer.strategy, source_names: {} };
        for (let source_tag in balancer.source_tags) {
            visible_source_tags[source_tag] = false;
            native.source_names[plan.tagged_outbounds[source_tag]] = source_tag;
        }
        if (fallback != "") {
            native.fallback = fallback;
            balancer_dependencies[native.fallback] = true;
        }
        if (balancer.fallback != "") {
            native.explicit_fallback = true;
            native.block_direct_fallback = balancer.fallback == "direct";
        }
        if (default_tag) {
            native.default = default_tag;
            balancer_dependencies[native.default] = true;
        }
        if (observer && (length(balancer.source_tags) > 0 || fallback != "" || default_tag) &&
            (balancer.strategy.type == "leastPing" || balancer.strategy.type == "leastLoad" || balancer.fallback != "")) {
            native.observatory = observer;
            for (let tag in observer.outbounds)
                balancer_dependencies[tag] = true;
        }
        // The native generator can close a group even when the provider's
        // members and fallback could not be converted.
        let group = {
            type: "urltest",
            tag: group_tag,
            outbounds: map(balancer.source_tags, source_tag => plan.tagged_outbounds[source_tag]),
            remark: group_base,
            __forkop_allow_group: true,
            __forkop_xray_balancer: native
        };
        if (server_description != "")
            group.__forkop_description = server_description;
        xray_apply_urltest_options(group, legacy_options);
        push(result, group);
    }

    for (let item in planned) {
        let detour = plan.tagged_outbounds[item.detour];
        if (detour)
            dependency_tags[detour] = true;
    }

    for (let item in planned) {
        let visible = visible_source_tags[item.original_tag] === true;
        let is_member = visible_source_tags[item.original_tag] === false;
        if (visible || dependency_tags[item.tag] || is_member || balancer_dependencies[item.tag]) {
            let item_display_name = visible && display_name != ""
                ? display_name
                : xray_display_name(item.original_tag);
            xray_add_converted_outbound(result, item, plan.tagged_outbounds, visible, item_display_name, server_description);
            if (item.builtin != "" || (!visible && !is_member && balancer_dependencies[item.tag] && !dependency_tags[item.tag]))
                item.converted.__forkop_xray_dependency = true;
            if (length(balancers) > 0 && !legacy_group) {
                if (!is_member && !balancer_dependencies[item.tag])
                    item.converted.__forkop_xray_legacy_only = true;
                else if (visible)
                    item.converted.__forkop_xray_legacy_primary = true;
            }
        }
    }

    return result;
}

function is_xray_config(value) {
    let outbounds = xray_config_fields(value, ["outbounds"]).outbounds;
    if (type(outbounds) != "array")
        return false;

    for (let outbound in outbounds) {
        if (type(xray_config_fields(outbound, ["protocol"]).protocol) == "string")
            return true;
    }

    return false;
}

function normalize_xray_configs(configs) {
    configs = array_or_empty(configs);
    let taken = {};
    let outbounds = [];

    for (let i = 0; i < length(configs); i++) {
        let config = configs[i];
        if (!is_xray_config(config))
            continue;

        for (let outbound in xray_config_outbounds(config, i, length(configs), taken))
            push(outbounds, outbound);
    }

    return outbounds;
}

function normalize_sing_box_xhttp_transport(outbound, preserve_h2_fields) {
    if (type(outbound) != "object" || type(outbound.transport) != "object")
        return outbound;
    if (outbound.transport.type != "xhttp")
        return outbound;

    if (!preserve_h2_fields)
        outbound.transport = xhttp_h2.canonicalize_transport(outbound.transport);
    let source = {};
    xhttp_copy_known_settings(source, outbound.transport);
    for (let key in ["uplinkHttpMethod", "uplinkHTTPMethod", "uplink_http_method",
        "sessionPlacement", "SessionIDPlacement", "sessionIDPlacement", "session_placement",
        "sessionKey", "SessionIDKey", "sessionIDKey", "session_key",
        "scMaxBufferedPosts", "sc_max_buffered_posts",
        "sessionIDTable", "SessionIDTable", "sessionIDLength", "SessionIDLength",
        "seqPlacement", "seqKey", "uplinkDataPlacement", "uplinkDataKey", "uplinkChunkSize",
        "xPaddingObfsMode", "xPaddingKey", "xPaddingHeader", "xPaddingPlacement", "xPaddingMethod"])
        delete outbound.transport[key];
    xhttp_apply_remnawave_settings(outbound.transport, source, {});

    outbound.transport.x_padding_bytes = xhttp_positive_range_or_default(outbound.transport.x_padding_bytes, "100-1000");
    let sc_max_each_post_bytes = xhttp_present_positive_range_or_default(outbound.transport.sc_max_each_post_bytes, 1000000);
    if (sc_max_each_post_bytes != null)
        outbound.transport.sc_max_each_post_bytes = sc_max_each_post_bytes;
    if (type(outbound.transport.sc_min_posts_interval_ms) == "object")
        outbound.transport.sc_min_posts_interval_ms = xhttp_post_interval_value(outbound.transport.sc_min_posts_interval_ms);
    let xmux = outbound.transport.xmux;
    if (type(xmux) == "object") {
        for (let field in ["max_concurrency", "max_connections", "c_max_reuse_times",
            "h_max_request_times", "h_max_reusable_secs"]) {
            if (type(xmux[field]) == "object")
                xmux[field] = xhttp_range_value(xmux[field], false);
        }
    }
    return outbound;
}

function same_link_endpoint(parsed, outbound) {
    return type(parsed) == "object" && parsed.type == outbound.type &&
        parsed.server == outbound.server && parsed.server_port == outbound.server_port &&
        parsed.uuid == outbound.uuid;
}

function legacy_uri_password(outbound, parsed) {
    if ((outbound.type != "hysteria2" && outbound.type != "trojan") ||
        index(as_string(outbound.password), "+") < 0)
        return null;
    let link = as_string(outbound.share_link);
    let old_password = core_url.userinfo(link);
    if (old_password == "" || old_password == outbound.password)
        return null;
    if (parsed == null)
        parsed = parse_share_link(link);
    if (!same_link_endpoint(parsed, outbound) || parsed.password != outbound.password ||
        sprintf("%J", parsed.server_ports) != sprintf("%J", outbound.server_ports))
        return null;
    return old_password;
}

// Before case normalization and the splithttp alias, these URI transports
// were silently imported as TCP. A normal lowercase URI never needs migration.
function legacy_transport_spelling(link) {
    let original = parse_url(as_string(link))?.query?.type;
    return original && index(["ws", "grpc", "http", "h2", "httpupgrade", "xhttp"], original) < 0;
}

function legacy_uri_transport(outbound) {
    if (outbound.__forkop_repaired_transport !== true ||
        (outbound.type != "vless" && outbound.type != "trojan") ||
        !outbound.transport || !outbound.share_link || !legacy_transport_spelling(outbound.share_link))
        return false;
    let parsed = parse_share_link(outbound.share_link);
    return same_link_endpoint(parsed, outbound) && parsed.password == outbound.password &&
        parsed.transport && parsed.transport.type != "kcp" &&
        sprintf("%J", canonical_runtime_value(parsed.transport)) ==
            sprintf("%J", canonical_runtime_value(outbound.transport));
}

function repair_cached_xhttp_settings(transport, parsed, tls, parsed_tls, repair_h2) {
    if (type(transport) != "object" || type(parsed) != "object" || transport.type != "xhttp" ||
        parsed.type != "xhttp" || transport.path != parsed.path || transport.host != parsed.host ||
        transport.mode != parsed.mode)
        return;
    if (!exists(transport, "headers") && exists(parsed, "headers"))
        transport.headers = parsed.headers;
    if (repair_h2 && !exists(transport, "h2_params") && exists(parsed, "h2_params"))
        transport.h2_params = parsed.h2_params;
    if (xhttp_quic.uses_h3(tls) && xhttp_quic.uses_h3(parsed_tls)) {
        if (!exists(transport, "quic_params") && exists(parsed, "quic_params"))
            transport.quic_params = parsed.quic_params;
        if (exists(parsed, "__forkop_xhttp_finalmask_error"))
            transport.__forkop_xhttp_finalmask_error = parsed.__forkop_xhttp_finalmask_error;
    }
    if (!exists(transport, "xmux") && exists(parsed, "xmux"))
        transport.xmux = parsed.xmux;
    else if (type(transport.xmux) == "object" && type(parsed.xmux) == "object" &&
        !exists(transport.xmux, "h_keep_alive_period") && exists(parsed.xmux, "h_keep_alive_period"))
        transport.xmux.h_keep_alive_period = parsed.xmux.h_keep_alive_period;
}

function repair_cached_outbounds(outbounds, format) {
    let from_uri_list = format == "uri-list";
    for (let outbound in outbounds || []) {
        if (type(outbound) != "object")
            continue;
        // Only the local URI cache can attest to a missing transport.
        // Structured feeds may contain provider-supplied share links and fields.
        if (!from_uri_list)
            delete outbound.__forkop_repaired_transport;
        // Keep explicit defaults in the URI cache until config generation so
        // repeated reads cannot restore values the cached profile overrides.
        normalize_sing_box_xhttp_transport(outbound, from_uri_list);
        // Old URI imports kept the original link. Use it to repair the same endpoint.
        let link = as_string(outbound.share_link);
        let parsed = parse_share_link(link, true);
        if (!same_link_endpoint(parsed, outbound))
            continue;
        if (parsed.password != outbound.password) {
            // Repair only the value produced by the old form-style decoder.
            if ((outbound.type != "hysteria2" && outbound.type != "trojan") ||
                core_url.userinfo(link) != outbound.password ||
                sprintf("%J", parsed.server_ports) != sprintf("%J", outbound.server_ports))
                continue;
            outbound.password = parsed.password;
        }
        if (!from_uri_list && parsed.transport?.type == "xhttp") {
            delete parsed.transport.h2_params;
            if (parsed.transport.download_settings?.transport?.type == "xhttp")
                delete parsed.transport.download_settings.transport.h2_params;
        }
        if (parsed.transport?.type == "kcp")
            outbound.transport = parsed.transport;
        else if ((format == null || format == "uri-list") &&
            (outbound.type == "vless" || outbound.type == "trojan") && !outbound.transport &&
            parsed.transport && legacy_transport_spelling(link)) {
            outbound.transport = parsed.transport;
            if (format == "uri-list" && parsed.transport.type != "unsupported")
                outbound.__forkop_repaired_transport = true;
        }
        if (outbound.type == "vless" && outbound.finalmask == null && parsed.finalmask != null &&
            outbound.transport?.type == parsed.transport?.type) {
            outbound.finalmask = parsed.finalmask;
            if (parsed.__forkop_tcp_finalmask_error != null)
                outbound.__forkop_tcp_finalmask_error = parsed.__forkop_tcp_finalmask_error;
        }
        if (type(outbound.transport) == "object" && outbound.transport.type == "xhttp" &&
            type(parsed.transport) == "object" && parsed.transport.type == "xhttp") {
            repair_cached_xhttp_settings(outbound.transport, parsed.transport, outbound.tls, parsed.tls, from_uri_list);
            let down = outbound.transport.download_settings;
            let source_down = parsed.transport.download_settings;
            if (type(down) == "object" && type(source_down) == "object" &&
                down.server == source_down.server && down.server_port == source_down.server_port) {
                repair_cached_xhttp_settings(down.transport, source_down.transport, down.tls, source_down.tls, from_uri_list);
                if (down.finalmask == null && source_down.finalmask != null)
                    down.finalmask = source_down.finalmask;
            }
            for (let key in ["uplink_http_method", "session_placement", "session_key", "sc_max_buffered_posts",
                "seq_placement", "seq_key", "uplink_data_placement", "uplink_data_key", "uplink_chunk_size",
                "x_padding_obfs_mode", "x_padding_key", "x_padding_header", "x_padding_placement",
                "x_padding_method", "session_id_table", "session_id_length"])
                if (!exists(outbound.transport, key) && exists(parsed.transport, key))
                    outbound.transport[key] = parsed.transport[key];
        }
        if (type(outbound.tls) == "object" && type(outbound.tls.reality) == "object" &&
            type(parsed.tls) == "object" && type(parsed.tls.reality) == "object" &&
            !exists(outbound.tls.reality, "support_x25519mlkem768") &&
            exists(parsed.tls.reality, "support_x25519mlkem768"))
            outbound.tls.reality.support_x25519mlkem768 = parsed.tls.reality.support_x25519mlkem768;
        if (type(parsed.tls) == "object" && parsed.tls.certificate_sha256 != null) {
            if (type(outbound.tls) != "object")
                outbound.tls = { enabled: true };
            if (outbound.tls.certificate_sha256 == null)
                outbound.tls.certificate_sha256 = parsed.tls.certificate_sha256;
        }
        if (type(parsed.tls) == "object" && type(outbound.tls) == "object" &&
            parsed.tls.server_name == outbound.tls.server_name) {
            let pins = parsed.tls.xray_pinned_peer_cert_sha256;
            if (pins != null && outbound.tls.xray_pinned_peer_cert_sha256 == null &&
                (outbound.tls.certificate_sha256 == null ||
                    sprintf("%J", outbound.tls.certificate_sha256) == sprintf("%J", pins))) {
                outbound.tls.xray_pinned_peer_cert_sha256 = pins;
                delete outbound.tls.certificate_sha256;
            }
            if (parsed.tls.verify_server_name != null && outbound.tls.verify_server_name == null)
                outbound.tls.verify_server_name = parsed.tls.verify_server_name;
        }
        if (type(outbound.transport) == "object" && type(parsed.transport) == "object") {
            if (outbound.transport.type == "grpc" && parsed.transport.type == "grpc" &&
                outbound.transport.service_name == parsed.transport.service_name &&
                outbound.transport.multi_mode == null && parsed.transport.multi_mode === true)
                outbound.transport.multi_mode = true;
            if (outbound.transport.type == "xhttp" && parsed.transport.type == "xhttp" &&
                outbound.transport.path == parsed.transport.path && outbound.transport.host == parsed.transport.host &&
                outbound.transport.mode == parsed.transport.mode && outbound.transport.download_settings == null &&
                parsed.transport.download_settings != null)
                outbound.transport.download_settings = parsed.transport.download_settings;
        }
    }
    return outbounds;
}

function check_cached_socks_transport(outbounds, format) {
    for (let outbound in outbounds) {
        if (lc(as_string(outbound?.type)) != "socks" ||
            outbound.__forkop_socks_transport_checked === SOCKS_TRANSPORT_CHECK_VERSION)
            continue;
        // The real URI retains the provider's options. Older structured
        // imports may have discarded them before creating a share link.
        let parsed = format == "uri-list" ? parse_share_link(as_string(outbound.share_link)) : null;
        if (!same_link_endpoint(parsed, outbound))
            outbound.__forkop_socks_transport_checked = false;
    }
}

function repair_cached_subscription_file(path, subscription) {
    if (subscription == null)
        subscription = read_json_file(path);
    if (type(subscription) != "object" || type(subscription.outbounds) != "array")
        return false;
    let changed = false;
    for (let outbound in subscription.outbounds) {
        let before = changed ? null : sprintf("%J", outbound);
        repair_cached_outbounds([outbound], subscription.format);
        if (!changed && before != sprintf("%J", outbound))
            changed = true;
    }
    if (!changed)
        return !!fs.chmod(path, 0600);
    let stamp = clock();
    let temporary = sprintf("%s.%d.%d.repair", path, stamp[0], stamp[1]);
    if (common.write_private_json_file(temporary, subscription) == null || !fs.rename(temporary, path)) {
        fs.unlink(temporary);
        return false;
    }
    return true;
}

function normalize_sing_box_hysteria2_outbound(outbound) {
    if (type(outbound) == "object" && lc(as_string(outbound.type || "")) == "hysteria2") {
        if (type(outbound.tls) != "object")
            outbound.tls = { enabled: true };
        else
            outbound.tls.enabled = true;
        if (outbound.tls.utls != null)
            delete outbound.tls.utls;
    }
    return outbound;
}

function sing_box_urltest_group(outbound) {
    return type(outbound) == "object" && lc(as_string(outbound.type || "")) == "urltest";
}

function sing_box_outbound_tag(outbound) {
    return type(outbound) == "object" ? as_string(outbound.tag || "") : "";
}

function normalize_sing_box_json_outbounds(candidates) {
    let outbounds = [];
    let urltest_refs = {};
    let detour_refs = {};

    for (let outbound in candidates) {
        if (type(outbound) != "object")
            continue;
        delete outbound.__forkop_repaired_transport;
        delete outbound.__forkop_xray_balancer;
        delete outbound.__forkop_xray_dependency;
        delete outbound.__forkop_xray_legacy_only;
        delete outbound.__forkop_xray_legacy_primary;
        if (outbound.type == "socks")
            outbound.__forkop_socks_transport_checked = SOCKS_TRANSPORT_CHECK_VERSION;
        outbound = xray_options.canonicalize_outbound(normalize_sing_box_hysteria2_outbound(outbound));
        push(outbounds, normalize_sing_box_xhttp_transport(outbound));
    }

    for (let outbound in outbounds) {
        if (sing_box_urltest_group(outbound)) {
            for (let tag_name in array_or_empty(outbound.outbounds)) {
                tag_name = as_string(tag_name);
                if (tag_name != "")
                    urltest_refs[tag_name] = true;
            }
        }

        let detour = as_string(outbound.detour || "");
        if (detour != "")
            detour_refs[detour] = true;
    }

    for (let outbound in outbounds) {
        let tag_name = sing_box_outbound_tag(outbound);
        if (sing_box_urltest_group(outbound)) {
            outbound.__forkop_allow_group = true;
            continue;
        }
        if (tag_name != "" && (urltest_refs[tag_name] || detour_refs[tag_name]))
            outbound.__forkop_hidden = true;
    }

    return outbounds;
}

function normalize_sing_box_json_value(value, output_file) {
    let candidates = [];
    let outbounds = [];

    if (is_xray_config(value))
        outbounds = normalize_xray_configs([value]);
    else if (type(value) == "array" && length(value) > 0 && is_xray_config(value[0]))
        outbounds = normalize_xray_configs(value);

    if (length(outbounds) > 0) {
        return write_json_file(output_file, {
            version: 1,
            format: "sing-box-json",
            outbounds: outbounds
        });
    }

    if (type(value) == "object" && type(value.outbounds) == "array")
        candidates = value.outbounds;
    else if (type(value) == "array")
        candidates = value;
    else if (type(value) == "object" && type(value.type) == "string")
        candidates = [value];

    outbounds = normalize_sing_box_json_outbounds(candidates);

    if (length(outbounds) == 0) {
        fs.unlink(output_file);
        return false;
    }

    return write_json_file(output_file, {
        version: 1,
        format: "sing-box-json",
        outbounds: outbounds
    });
}

function temp_path(prefix) {
    let stamp = clock();
    return sprintf("/tmp/%s.%d.%d", prefix, stamp[0], stamp[1]);
}

function gzip_decode_file(input_file, output_file) {
    if (as_string(input_file) == "" || as_string(output_file) == "")
        return false;

    let source = fs.open(input_file, "r");
    if (source == null)
        return false;
    let header = source.read(2);
    source.close();
    if (header != chr(31) + chr(139))
        return false;

    for (let command in [ "gzip -dc", "gunzip -c", "zcat" ]) {
        // Keep decompression streaming and bound its output before any parser
        // reads the expanded response. OpenWrt sh uses 512-byte blocks.
        let status = system("umask 077; ulimit -f " + int(DECODED_SUBSCRIPTION_MAX_BYTES / 512) +
            " && " + command + " " + shell_quote(input_file) + " >" + shell_quote(output_file) + " 2>/dev/null");
        if (status == 0 && fs.stat(output_file)?.size > 0)
            return true;
        fs.unlink(output_file);
    }

    return false;
}

function try_decode_gzip_content_file(input_file) {
    let tmp = temp_path("forkop-subscription-gzip");
    if (!gzip_decode_file(input_file, tmp)) {
        fs.unlink(tmp);
        return false;
    }

    if (!fs.rename(tmp, input_file)) {
        fs.unlink(tmp);
        return false;
    }

    return true;
}

function normalized_skipped_message(path) {
    let value = read_json_file(path);
    if (type(value) != "object")
        return "";

    let skipped = as_string(value.skipped != null ? value.skipped : "0");
    if (match(skipped, /^[0-9]+$/) == null || int(skipped) <= 0)
        return "";

    if (as_string(value.format != null ? value.format : "") == "clash-yaml")
        return "Skipped " + skipped + " invalid or unsupported Clash proxy entries";

    return "Skipped " + skipped + " invalid or unsupported subscription links";
}

function extract_ui_metadata(headers_file, body_file) {
    let raw = metadata_body_store_with_base64_fallback(body_file).values;
    let headers = metadata_headers_store(headers_file).values;
    for (let key, value in headers)
        raw[key] = value;
    let body = read_json_file(body_file);
    if (type(body) == "object" && type(body.meta) == "object")
        raw.meta = body.meta;

    return metadata_ui_object(raw);
}

function extract_ui_metadata_file(headers_file, body_file, output_file) {
    let result = extract_ui_metadata(headers_file, body_file);
    if (length(keys(result)) <= 1) {
        fs.unlink(output_file);
        return false;
    }

    let tmp = temp_path("forkop-subscription-metadata");
    if (!common.write_private_json_file(tmp, result)) {
        fs.unlink(tmp);
        return false;
    }
    if (!fs.rename(tmp, output_file)) {
        fs.unlink(tmp);
        return false;
    }
    return true;
}

function normalize_content_data(data, output_file, depth) {
    data = as_string(data);
    if (index(data, "\r") >= 0)
        data = replace(data, /\r/g, "");
    data = strip_metadata_preamble_data(data);

    let first = first_non_ws_char(data);
    if (first == "{" || first == "[") {
        let decoded_json = json_decode_text(data);
        if (decoded_json != null)
            return normalize_sing_box_json_value(decoded_json, output_file);
    }

    if (index(data, "proxies:") >= 0 && content_is_clash_yaml(data)) {
        let tmp = temp_path("forkop-subscription-clash");
        if (!common.write_private_file(tmp, data))
            return false;
        let ok = normalize_clash_yaml(tmp, output_file);
        fs.unlink(tmp);
        return ok;
    }

    if (index(data, "://") >= 0) {
        if (normalize_uri_list_data(data, output_file))
            return true;
    }

    if (depth < 1) {
        let compact = replace(data, /[\r\n\t ]/g, "");
        let decoded = base64_decode(compact);
        if (decoded != null && decoded != "")
            return normalize_content_data(decoded, output_file, depth + 1);
    }

    return false;
}

function normalize_content_file(input_file, output_file, report_error) {
    try {
        if (file_looks_like_uri_list(input_file))
            return normalize_uri_list_file(input_file, output_file, true);
        let data = read_file(input_file);
        return data != null && normalize_content_data(data, output_file, 0);
    } catch (e) {
        let message = as_string(e);
        if (!starts_with(message, INCOMPATIBLE_XRAY_OPTION))
            die(e);
        if (report_error)
            report_error(message);
        else
            warn(message, "\n");
        return false;
    }
}

function discard_invalid_reality_outbounds(outbounds) {
    let available = {}, detours = {}, groups = {}, members = [];
    let removed = {}, queue = [];
    for (let i = 0; i < length(outbounds); i++) {
        let outbound = outbounds[i], tag = sing_box_outbound_tag(outbound);
        if (tag != "")
            available[tag] = (available[tag] || 0) + 1;
        if (!subscription_reality_valid(outbound, true))
            push(queue, i);
        if (outbound.detour) {
            detours[outbound.detour] ||= [];
            push(detours[outbound.detour], i);
        }
        if ((outbound.type == "selector" || outbound.type == "urltest") && type(outbound.outbounds) == "array") {
            let alternatives = {};
            for (let member in outbound.outbounds) {
                alternatives[member] = true;
            }
            let native = outbound.__forkop_xray_balancer;
            if (native?.fallback)
                alternatives[native.fallback] = true;
            if (native?.default)
                alternatives[native.default] = true;
            members[i] = length(alternatives);
            for (let member in keys(alternatives)) {
                groups[member] ||= [];
                push(groups[member], i);
            }
        }
    }

    // Losing a mandatory detour invalidates its dependent. A selector or
    // URLTest survives until its last member disappears.
    for (let j = 0; j < length(queue); j++) {
        let i = queue[j];
        if (removed[i]) continue;
        removed[i] = true;
        let tag = sing_box_outbound_tag(outbounds[i]);
        if (tag == "" || --available[tag] > 0) continue;
        for (let dependent in detours[tag] || [])
            push(queue, dependent);
        for (let group in groups[tag] || [])
            if (--members[group] == 0 && !outbounds[group].__forkop_xray_balancer)
                push(queue, group);
    }

    let result = [];
    for (let i = 0; i < length(outbounds); i++) {
        if (removed[i]) continue;
        let outbound = outbounds[i];
        if (members[i] != null) {
            outbound.outbounds = filter(outbound.outbounds, tag => available[tag] !== 0);
            if (available[outbound.default] === 0)
                delete outbound.default;
        }
        push(result, outbound);
    }
    // A broken visible chain may leave a valid, hidden relay behind. Keep
    // it only if another surviving entry still uses it.
    let hidden = {};
    for (let outbound in result)
        if (outbound.__forkop_hidden && outbound.tag)
            hidden[outbound.tag] = true;
    if (length(hidden)) {
        let catalog = { outbounds: result };
        require("xrust.outbound_reachability").prune(catalog, hidden);
        return catalog.outbounds;
    }
    return result;
}

function normalize_content_value(input_file, output_file, report_error) {
    let normalize_input = input_file;
    let decoded_tmp = temp_path("forkop-subscription-gzip");
    let decoded = gzip_decode_file(input_file, decoded_tmp);
    if (decoded)
        normalize_input = decoded_tmp;
    else
        fs.unlink(decoded_tmp);

    let ok = normalize_content_file(normalize_input, output_file, report_error);
    if (decoded)
        fs.unlink(decoded_tmp);
    if (!ok)
        return null;

    let value = read_json_file(output_file);
    // Filter new downloads without invalidating existing last-working caches.
    if (validate_subscription_value(value, true)) return value;
    if (type(value?.outbounds) != "array") return null;
    let valid = discard_invalid_reality_outbounds(value.outbounds);
    if (!length(valid)) {
        fs.unlink(output_file);
        return null;
    }
    value.skipped = int(value.skipped || 0) + length(value.outbounds) - length(valid);
    value.outbounds = valid;
    return write_json_file(output_file, value) ? value : null;
}

function normalize_content_validated(input_file, output_file) {
    return normalize_content_value(input_file, output_file) != null;
}

function normalized_skipped_warning(path) {
    let message = normalized_skipped_message(path);
    if (message != "")
        print(message, "\n");

    return true;
}

function subscription_source_entry_result(valid, url, user_agent, error) {
    return {
        valid,
        url: as_string(url),
        user_agent: as_string(user_agent),
        error: as_string(error)
    };
}

function write_subscription_source_entry_tsv_result(result) {
    result = type(result) == "object" ? result : subscription_source_entry_result(false, "", "", "Subscription URL cannot be empty");

    if (!result.valid) {
        print(result.error, "\n");
        return false;
    }

    print(result.url, "\t", result.user_agent, "\n");
    return true;
}

function parse_subscription_source_entry(entry) {
    entry = trim(entry);
    if (entry == "")
        return subscription_source_entry_result(false, "", "", "Subscription URL cannot be empty");

    if (index(entry, "|") >= 0)
        return subscription_source_entry_result(false, "", "", "Configure User-Agent in the subscription item settings");

    if (core_url.scheme(entry) != "https")
        return subscription_source_entry_result(false, "", "", "Subscription URL must use HTTPS");

    return subscription_source_entry_result(true, entry, "", "");
}

function parse_subscription_source_entry_tsv(entry) {
    return write_subscription_source_entry_tsv_result(parse_subscription_source_entry(entry));
}

function module_exports() {
    return {
        parse_subscription_source_entry,
        parse_share_link,
        unsupported_socks_options,
        check_cached_socks_transport,
        add_certificate_pins,
        add_xray_tls_verification,
        parse_hysteria2_server_ports,
        validate_subscription,
        validate_subscription_value,
        normalize_content_validated,
        normalize_content_value,
        normalized_skipped_message,
        try_decode_gzip_content_file,
        extract_ui_metadata_file,
        extract_ui_metadata,
        runtime_outbounds_equal,
        runtime_outbounds_values_equal,
        apply_xray_tcp_finalmask,
        xhttp_apply_query_settings,
        repair_cached_outbounds,
        legacy_uri_password,
        legacy_uri_transport,
        repair_cached_subscription_file
    };
}

if (sourcepath(1) != null && sourcepath(1) != "")
    return module_exports();

let mode = ARGV[0];
let ok = false;

if (mode == "validate-subscription")
    ok = validate_subscription(ARGV[1]);
else if (mode == "url-fragment")
    ok = subscription_url_fragment(ARGV[1]);
else if (mode == "share-link-outbound")
    ok = share_link_outbound(ARGV[1], ARGV[2]);
else if (mode == "normalize-uri-list")
    ok = normalize_uri_list(ARGV[1], ARGV[2]);
else if (mode == "normalize-clash-yaml")
    ok = normalize_clash_yaml(ARGV[1], ARGV[2]);
else if (mode == "normalize-content")
    ok = normalize_content_file(ARGV[1], ARGV[2]);
else if (mode == "normalize-content-validated")
    ok = normalize_content_validated(ARGV[1], ARGV[2]);
else if (mode == "try-decode-gzip-content")
    ok = try_decode_gzip_content_file(ARGV[1]);
else if (mode == "runtime-outbounds-equal")
    ok = runtime_outbounds_equal(ARGV[1], ARGV[2]);
else if (mode == "normalized-skipped-warning")
    ok = normalized_skipped_warning(ARGV[1]);
else if (mode == "metadata-headers-json")
    ok = metadata_headers_json(ARGV[1]);
else if (mode == "metadata-body-json")
    ok = metadata_body_json(ARGV[1]);
else if (mode == "metadata-ui-json")
    ok = metadata_ui_json(ARGV[1]);
else if (mode == "metadata-extract-ui-json")
    ok = metadata_extract_ui_json(ARGV[1], ARGV[2]);
else if (mode == "metadata-extract-ui-file")
    ok = extract_ui_metadata_file(ARGV[1], ARGV[2], ARGV[3]);
else if (mode == "parse-source-entry-tsv")
    ok = parse_subscription_source_entry_tsv(ARGV[1]);
else if (ARGV[0] && ARGV[1])
    ok = normalize_uri_list(ARGV[0], ARGV[1]);
else {
    warn("Usage: subscription/parser.uc validate-subscription <normalized-json>\n");
    warn("       subscription/parser.uc url-fragment <url>\n");
    warn("       subscription/parser.uc share-link-outbound <url> <tag>\n");
    warn("       subscription/parser.uc normalize-uri-list <input> <output>\n");
    warn("       subscription/parser.uc normalize-clash-yaml <input> <output>\n");
    warn("       subscription/parser.uc normalize-content <input> <output>\n");
    warn("       subscription/parser.uc normalize-content-validated <input> <output>\n");
    warn("       subscription/parser.uc try-decode-gzip-content <input>\n");
    warn("       subscription/parser.uc runtime-outbounds-equal <left> <right>\n");
    warn("       subscription/parser.uc normalized-skipped-warning <normalized-json>\n");
    warn("       subscription/parser.uc metadata-headers-json <input>\n");
    warn("       subscription/parser.uc metadata-body-json <input>\n");
    warn("       subscription/parser.uc metadata-ui-json <raw-json>\n");
    warn("       subscription/parser.uc metadata-extract-ui-json <headers> <body>\n");
    warn("       subscription/parser.uc metadata-extract-ui-file <headers> <body> <output>\n");
    warn("       subscription/parser.uc parse-source-entry-tsv <entry>\n");
    exit(2);
}

if (!ok)
    exit(1);
