// Keep these limits and the feature name aligned with Xrust's outbound XHTTP.
const FEATURE = "transport.xhttp.h2_params";
const RANGES = {
    MaxReceiveBufferPerConnection: [65535, 268435456],
    MaxReceiveBufferPerStream: [1, 67108864],
    MaxReadFrameSize: [16384, 16777215],
    MaxDecoderHeaderTableSize: [1, 1048576],
    MaxEncoderHeaderTableSize: [1, 1048576],
    MaxConcurrentStreams: [-2147483648, 2147483647],
    SendPingTimeout: [1, 9223372036854775807],
    PingTimeout: [1, 9223372036854775807],
    WriteByteTimeout: [1, 9223372036854775807]
};
const FLAGS = ["StrictMaxConcurrentRequests", "PermitProhibitedCipherSuites"];

function normalize(value) {
    if (value == null)
        return { params: {} };
    if (type(value) != "object")
        return { error: "XHTTP h2Params must be an object" };
    let names = {}, seen = {}, params = {};
    for (let name in [...keys(RANGES), ...FLAGS])
        names[lc(name)] = name;
    for (let key, item in value) {
        let name = names[lc(key)];
        if (name == null)
            return { error: "XHTTP h2Params has an unsupported field" };
        if (seen[name])
            return { error: "XHTTP h2Params has duplicate " + name };
        seen[name] = true;
        if (item == null)
            continue;
        let range = RANGES[name];
        if (index(FLAGS, name) >= 0) {
            if (type(item) != "bool")
                return { error: "XHTTP h2Params." + name + " must be a boolean" };
            if (item === true)
                params[name] = true;
            continue;
        }
        if (type(item) != "int")
            return { error: "XHTTP h2Params." + name + " must be an integer" };
        if (item == 0)
            continue;
        if (item < range[0] || item > range[1])
            return { error: "XHTTP h2Params." + name + " is out of range" };
        params[name] = item;
    }
    return { params };
}

function outbound_error(outbound, available) {
    let transport = outbound?.transport;
    for (let params in [transport?.h2_params, transport?.download_settings?.transport?.h2_params]) {
        if (params == null)
            continue;
        let result = normalize(params);
        if (result.error)
            return result.error;
        if (length(keys(result.params)) && !available)
            return "XHTTP h2Params requires an updated Xrust core";
    }
    return "";
}

function canonicalize_params(transport) {
    let result = normalize(transport.h2_params);
    // Keep an invalid field for the compatibility check and its diagnostic.
    if (result.error)
        return transport;
    let copy = { ...transport };
    if (length(keys(result.params)))
        copy.h2_params = result.params;
    else
        delete copy.h2_params;
    return copy;
}

function canonicalize_transport(transport) {
    if (transport?.type != "xhttp")
        return transport;
    let download = transport.download_settings;
    if (download?.transport?.type == "xhttp" && exists(download.transport, "h2_params"))
        transport = { ...transport, download_settings: {
            ...download, transport: canonicalize_params(download.transport)
        } };
    return exists(transport, "h2_params") ? canonicalize_params(transport) : transport;
}

return { FEATURE, normalize, outbound_error, canonicalize_transport };
