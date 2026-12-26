// ucode -L forkop/files/usr/lib scripts/tests/download_proxy.uc
let cfg = require("config.connections");
let host = getenv("SB_SERVICE_MIXED_INBOUND_ADDRESS") || "127.0.0.1";
let port = int(getenv("SB_SERVICE_MIXED_INBOUND_PORT") || "4534");
let settings = {download_lists_via_proxy_section: "saved"};
for (let purpose in ["lists", "components", "unknown"]) {
    assert(!cfg.download_via_proxy_enabled(settings, purpose));
    assert(cfg.service_proxy_address(settings, purpose) == "");
}
settings.download_components_via_proxy = "yes";
assert(cfg.download_via_proxy_section(settings, "components") == "saved");
assert(cfg.download_via_proxy_section(settings, "lists") == "");
settings.download_components_via_proxy_section = "other";
settings.download_lists_via_proxy = "on";
assert(cfg.download_via_proxy_section(settings, "components") == "other");
assert(cfg.download_via_proxy_section(settings) == "saved");
assert(cfg.service_proxy_address(settings, "components") == host + ":" + (port + 1));
assert(cfg.service_proxy_address(settings) == host + ":" + port);
assert(cfg.service_proxy_address(settings, "unknown") == "");
settings.download_lists_via_proxy = "TRUE";
assert(!cfg.download_via_proxy_enabled(settings, "lists"));
assert(cfg.service_proxy_address(settings, "lists") == host + ":" + port);
delete settings.download_lists_via_proxy_section;
assert(cfg.service_proxy_address(settings, "lists") == "");
print("Download settings, legacy fallback and runtime port selection passed\n");
