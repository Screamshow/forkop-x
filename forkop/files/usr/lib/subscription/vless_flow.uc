const VISION_UDP443 = "xtls-rprx-vision-udp443";
const FEATURE = "vless.vision.udp443";

function supported(flow) {
    return flow == null || flow == "" || flow == "xtls-rprx-vision" || flow == VISION_UDP443;
}

function outbound_error(outbound, available) {
    if (outbound?.type == "vless" && outbound.flow == VISION_UDP443 && !available)
        return "VLESS Vision UDP/443 requires an updated Xrust core";
    return "";
}

return { FEATURE, supported, outbound_error };
