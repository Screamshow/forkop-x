"use strict";
"require form";
"require fs";
"require uci";
"require baseclass";
"require tools.widgets as widgets";
"require view.forkop.main as main";
const _ = main.translateForkop;

const UCI_PACKAGE = main.FORKOP_UCI_PACKAGE;

function isXrustDuration(value) {
  return /^(?=.*[1-9])([0-9]+(?:\.[0-9]+)?(?:ns|us|ms|s|m|h|d))+$/.test(value);
}

function scheduledUpdateSeconds(value) {
  if (!isXrustDuration(value)) return null;
  const units = { ns: 1e-9, us: 1e-6, ms: 1e-3, s: 1, m: 60, h: 3600, d: 86400 };
  let seconds = 0;
  for (const [, amount, unit] of value.matchAll(/([0-9]+(?:\.[0-9]+)?)(ns|us|ms|s|m|h|d)/g)) {
    seconds += Number(amount) * units[unit];
  }
  return Number.isSafeInteger(Math.round(seconds)) ? seconds : null;
}

function configureScheduledUpdateInterval(option) {
  option.placeholder = "1d";
  option.default = "1d";
  option.rmempty = false;
  option.cfgvalue = function (sectionId) {
    const saved = uci.get(UCI_PACKAGE, sectionId, this.option) || "1d";
    const seconds = scheduledUpdateSeconds(saved);
    // Show the effective interval for settings saved by older versions.
    return seconds !== null && seconds < 60 ? "1m" : saved;
  };
  option.write = function (sectionId, value) {
    uci.set(UCI_PACKAGE, sectionId, this.option, `${value || ""}`.trim() || "1d");
  };
  option.validate = function (_sectionId, value) {
    const seconds = scheduledUpdateSeconds(`${value || ""}`.trim());
    return seconds !== null && seconds >= 60
      ? true
      : _("Enter an interval of at least 1 minute, for example 45m, 12h or 1d");
  };
}

function latencyTestUrlChoices() {
  return Array.isArray(main.LATENCY_TEST_URL_OPTIONS)
    ? main.LATENCY_TEST_URL_OPTIONS
    : [main.DEFAULT_LATENCY_TEST_URL || "https://www.gstatic.com/generate_204"];
}

function validateLatencyTestUrl(value) {
  const validation = main.validateUrl(`${value || ""}`.trim());
  return validation.valid ? true : validation.message;
}

function validateRegex(_sectionId, value) {
  if (!value || !value.length) {
    return true;
  }

  try {
    new RegExp(value);
    return true;
  } catch (_error) {
    return _("Invalid regular expression");
  }
}

function isDownloadSectionAction(action) {
  return ["connection", "proxy", "outbound", "vpn"].includes(action);
}

function refreshDownloadSectionChoices(option) {
  const sections = option.map?.data?.state?.values?.[UCI_PACKAGE] ?? {};

  option.keylist = [];
  option.vallist = [];

  for (const secName in sections) {
    const sec = sections[secName];
    if (
      sec[".type"] === "section" &&
      sec.enabled !== "0" &&
      isDownloadSectionAction(sec.action)
    ) {
      option.value(secName, sec.label || secName);
    }
  }
}

function configureDownloadSectionOption(option, sectionOption) {
  option.default = "";
  option.rmempty = false;
  option.cfgvalue = function (section_id) {
    return uci.get(UCI_PACKAGE, section_id, sectionOption) || "";
  };
  option.load = function (section_id) {
    refreshDownloadSectionChoices(this);
    return this.cfgvalue(section_id);
  };
  const renderDownloadWidget = option.renderWidget;
  option.renderWidget = function (section_id) {
    const node = renderDownloadWidget.apply(this, arguments);
    let choiceSignature = JSON.stringify([this.keylist, this.vallist]);
    // Refresh on opening, including after a background capability probe.
    // Reuse the widget so pending form edits are preserved.
    const refreshChoices = () => {
      const widget = this.getUIElement(section_id);
      if (!widget || typeof widget.clearChoices !== "function") return;
      refreshDownloadSectionChoices(this);
      const nextSignature = JSON.stringify([this.keylist, this.vallist]);
      if (nextSignature === choiceSignature) return;
      choiceSignature = nextSignature;
      const labels = {};
      this.keylist.forEach((key, index) => {
        labels[key] = this.vallist[index];
      });
      widget.choices = labels;
      widget.clearChoices();
      widget.addChoices(this.keylist, labels);
    };
    node.addEventListener("mousedown", refreshChoices, true);
    node.addEventListener("focusin", refreshChoices, true);
    return node;
  };
  option.write = function (section_id, value) {
    const normalized = value ? `${value}`.trim() : "";

    if (normalized) {
      uci.set(UCI_PACKAGE, section_id, sectionOption, normalized);
    } else {
      uci.unset(UCI_PACKAGE, section_id, sectionOption);
    }
  };
  option.remove = function (section_id) {
    uci.unset(UCI_PACKAGE, section_id, sectionOption);
  };
  option.validate = function (_section_id, value) {
    return value ? true : _("Select a section");
  };
}

function configureDownloadViaProxyFlag(option, sectionOption) {
  option.default = "0";
  option.rmempty = false;
  option.write = function (section_id, value) {
    const enabled = value === "1" || value === true;
    uci.set(UCI_PACKAGE, section_id, this.option, enabled ? "1" : "0");
    if (!enabled) {
      uci.unset(UCI_PACKAGE, section_id, sectionOption);
    }
  };
}

function optionListValues(option, section_id) {
  const formValue = option.formvalue(section_id);
  const value = formValue != null ? formValue : option.cfgvalue(section_id);
  return L.toArray(value)
    .map((item) => `${item || ""}`.trim())
    .filter(Boolean);
}

function configureDnsList(
  option,
  choices,
  defaultValue,
  validator = main.validateDNS,
) {
  Object.entries(choices).forEach(([key, label]) => {
    option.value(key, _(label));
  });
  option.default = [defaultValue];
  option.placeholder = _("-- Select --");
  option.rmempty = false;
  option.validate = function (_section_id, value) {
    const normalized = `${value || ""}`.trim();
    if (!normalized) {
      return optionListValues(option, _section_id).length > 0
        ? true
        : _("Add at least one DNS server");
    }
    const validation = validator(normalized, _section_id);
    return validation.valid ? true : validation.message;
  };
}

function isEncryptedDnsProtocol(protocol) {
  return protocol === "doh" || protocol === "dot";
}

function configureDnsProtocol(option, bootstrapOption) {
  const choices = {
    doh: _("DNS over HTTPS (DoH)"),
    dot: _("DNS over TLS (DoT)"),
    udp: _("UDP (Unprotected DNS)"),
  };
  const legacyChoices = {
    doh: _("DoH for main DNS, UDP for Bootstrap DNS"),
    dot: _("DoT for main DNS, UDP for Bootstrap DNS"),
  };
  option.default = "udp";
  option.rmempty = false;
  option.depends("dns_use_provider", "0");
  option.retain = true;
  option.load = function (sectionId) {
    this.keylist = [];
    this.vallist = [];
    for (const [value, label] of Object.entries(choices)) {
      this.value(value, label);
    }
    for (const [value, label] of Object.entries(legacyChoices)) {
      this.value(`legacy-${value}`, label);
    }
    const selected = uci.get(UCI_PACKAGE, sectionId, "dns_type");
    const legacy = uci.get(UCI_PACKAGE, sectionId, "bootstrap_dns_legacy_type");
    if (selected === legacy && isEncryptedDnsProtocol(selected)) {
      return `legacy-${selected}`;
    }
    return selected;
  };
  const parse = option.parse;
  option.parse = function (sectionId) {
    if (
      this.isActive(sectionId) &&
      isEncryptedDnsProtocol(this.formvalue(sectionId))
    ) {
      for (const address of optionListValues(bootstrapOption, sectionId)) {
        const validation = main.validateBootstrapDNS(address);
        if (!validation.valid) {
          return Promise.reject(new TypeError(validation.message));
        }
      }
    }
    return parse.call(this, sectionId);
  };
  const write = option.write;
  option.write = function (sectionId, value) {
    if (value === "legacy-doh" || value === "legacy-dot") {
      const protocol = value.slice("legacy-".length);
      const result = write.call(this, sectionId, protocol);
      uci.set(UCI_PACKAGE, sectionId, "bootstrap_dns_legacy_type", protocol);
      return result;
    }
    if (value !== "udp" && !isEncryptedDnsProtocol(value)) return;
    const result = write.call(this, sectionId, value);
    uci.unset(UCI_PACKAGE, sectionId, "bootstrap_dns_legacy_type");
    return result;
  };
}

function configureDnsFailoverVisibility(option, dnsOption, bootstrapOption) {
  option.depends("dns_server", "__forkop_multiple_dns__");
  option.depends("bootstrap_dns_server", "__forkop_multiple_dns__");
  option.retain = true;
  option.checkDepends = function (section_id) {
    return (
      optionListValues(dnsOption, section_id).length > 1 ||
      optionListValues(bootstrapOption, section_id).length > 1
    );
  };
}

function configureDnsDuration(
  option,
  defaultValue,
  dnsOption,
  bootstrapOption,
) {
  option.default = defaultValue;
  option.rmempty = false;
  option.validate = function (_section_id, value) {
    const normalized = `${value || ""}`.trim();
    if (!normalized || !isXrustDuration(normalized)) {
      return _("Use Xrust duration format like 10s, 1m or 2m30s");
    }
    return true;
  };
  configureDnsFailoverVisibility(option, dnsOption, bootstrapOption);
}

function configureBitTorrentDirect(option) {
  const { write, remove, renderWidget } = option;
  let supported;
  let refreshWidget;
  option.default = "0";
  option.rmempty = false;
  option.readonly = true;

  // Saving another setting while the capability is unknown must preserve UCI.
  option.write = function (sectionId, value) {
    if (!this.readonly) return write.call(this, sectionId, value);
  };
  option.remove = function (sectionId) {
    if (!this.readonly) return remove.call(this, sectionId);
  };
  option.renderWidget = function (...args) {
    const field = E("div");
    refreshWidget = () => {
      const description = supported === false
        ? _("Update Forkop X to enable this setting")
        : _("Recognized torrent connections bypass proxy and VPN.");
      field.replaceChildren(
        renderWidget.apply(this, args),
        E("div", { class: "cbi-value-description" }, description),
      );
    };
    refreshWidget();
    return field;
  };

  return (available) => {
    supported = available;
    option.readonly = !available || option.map.readonly;
    option.default = available ? "1" : "0";
    refreshWidget?.();
  };
}

function createSettingsContent(section) {
  const renderSettings = section.render;
  section.render = function () {
    return Promise.resolve(renderSettings.apply(this, arguments)).then(
      (node) => {
        const first = node.querySelector('[id$="-dns_query_mode"]');
        if (!first) return node;

        const details = E(
          "details",
          {
            class: "forkop-advanced-settings",
            style:
              "border: 1px solid var(--border-color, #555); border-radius: 4px; margin: 1em 0; padding: 0.75em;",
          },
          [
            E(
              "summary",
              {
                style: "cursor: pointer; font-weight: bold; padding: 0.25em;",
              },
              _("Advanced settings"),
            ),
          ],
        );
        first.parentNode.insertBefore(details, first);
        while (details.nextElementSibling) {
          details.appendChild(details.nextElementSibling);
        }
        // Keep invalid fields reachable even when the group was collapsed.
        details.addEventListener("validation-failure", () => {
          details.open = true;
        });
        details.addEventListener(
          "invalid",
          () => {
            details.open = true;
          },
          true,
        );
        return node;
      },
    );
  };
  const providerOption = section.option(
    form.Flag,
    "dns_use_provider",
    _("Use provider DNS"),
    _("Use DNS supplied by online WAN interfaces for main and Bootstrap DNS over UDP. With mwan3, each DNS uses its own WAN."),
  );
  providerOption.default = "0";
  providerOption.rmempty = false;
  const providerFields = [];
  const providerEdits = new Map();
  const providerEnabled = (sectionId) => {
    const value = providerEdits.has(sectionId)
      ? providerEdits.get(sectionId)
      : uci.get(UCI_PACKAGE, sectionId, "dns_use_provider");
    return value === "1" || value === true;
  };
  let providerDisplay;
  let providerRequest;
  const setProviderVisibility = (field, active) => {
    // LuCI/theme styles can override the browser's default [hidden] rule.
    field.manual.hidden = active;
    field.provider.hidden = !active;
    field.manual.style.setProperty("display", active ? "none" : "", "important");
    field.provider.style.setProperty("display", active ? "" : "none", "important");
  };
  const refreshProviderFields = (sectionId) => {
    const active = providerEnabled(sectionId);
    for (const field of providerFields.filter((item) => item.sectionId === sectionId)) {
      setProviderVisibility(field, active);
      field.provider.value = providerDisplay ?? _("Checking status…");
    }
    if (!active || providerDisplay !== undefined || providerRequest) return;
    const request = main.isReadOnlyForkopView?.()
      ? main.readForkopStatus("provider_dns")
      : fs.exec("/usr/bin/forkop", ["provider_dns"]);
    providerRequest = request.then((result) => {
      if (result.code) throw new Error("provider_dns");
      const candidates = JSON.parse(result.stdout || "{}").candidates || [];
      providerDisplay = candidates.length
        ? candidates.map((entry) => `${entry.server} (${entry.interface})`).join(", ")
        : _("No online WAN supplies usable DNS");
    }).catch(() => {
      providerDisplay = _("Unable to read provider DNS");
    }).finally(() => {
      providerRequest = undefined;
      for (const field of providerFields) field.provider.value = providerDisplay;
    });
  };
  providerOption.onchange = function (_event, sectionId, value) {
    providerEdits.set(sectionId, value);
    if (providerEnabled(sectionId)) providerDisplay = undefined;
    refreshProviderFields(sectionId);
  };
  const renderProviderList = (option) => {
    const render = option.renderWidget;
    option.renderWidget = function (sectionId, ...args) {
      return Promise.resolve(render.call(this, sectionId, ...args)).then((node) => {
        const manual = E("div", {}, [node]);
        const provider = E("input", { type: "text", readonly: true, class: "cbi-input-text" });
        providerFields.push({ sectionId, manual, provider });
        refreshProviderFields(sectionId);
        return E("div", {}, [manual, provider]);
      });
    };
  };
  const dnsProtocol = section.option(
    form.ListValue,
    "dns_type",
    _("DNS Protocol Type"),
    _("Select the protocol for both main and Bootstrap DNS. The compatibility option keeps Bootstrap DNS on UDP."),
  );

  const dnsOption = section.option(
    form.DynamicList,
    "dns_server",
    _("DNS Servers"),
    _(
      "Servers used for main DNS queries.",
    ),
  );
  configureDnsList(dnsOption, main.DNS_SERVER_OPTIONS, "77.88.8.8");
  renderProviderList(dnsOption);

  const bootstrapOption = section.option(
    form.DynamicList,
    "bootstrap_dns_server",
    _("Bootstrap DNS Servers"),
    _(
      "DNS server used to resolve upstream DNS and proxy hostnames directly through WAN. Enter an IPv4 or IPv6 address of a server that supports the selected protocol.",
    ),
  );
  configureDnsList(
    bootstrapOption,
    main.BOOTSTRAP_DNS_SERVER_OPTIONS,
    "77.88.8.8",
    (value, sectionId) => {
      const selected =
        dnsProtocol.formvalue(sectionId) ?? dnsProtocol.cfgvalue(sectionId);
      const saved = uci.get(UCI_PACKAGE, sectionId, "bootstrap_dns_server");
      // Leave previously configured names usable in the unencrypted mode.
      if (
        (providerEnabled(sectionId) || !isEncryptedDnsProtocol(selected)) &&
        L.toArray(saved).some((address) => `${address}`.trim() === value)
      ) {
        return { valid: true };
      }
      return main.validateBootstrapDNS(value);
    },
  );
  configureDnsProtocol(dnsProtocol, bootstrapOption);
  renderProviderList(bootstrapOption);

  let o = section.option(
    form.Value,
    "dns_check_interval",
    _("DNS Check Interval"),
    _("How often to check the active DNS servers."),
  );
  configureDnsDuration(o, "10s", dnsOption, bootstrapOption);

  o = section.option(
    form.Value,
    "dns_recovery_check_interval",
    _("Higher-priority DNS Check"),
    _("How often to check whether a higher-priority DNS server has recovered."),
  );
  configureDnsDuration(o, "60s", dnsOption, bootstrapOption);
  const dnsRecoveryInterval = o;

  o = section.option(
    form.Value,
    "dns_check_timeout",
    _("DNS Unavailability Timeout"),
    _(
      "Maximum time to wait for example.com to resolve during a DNS health check.",
    ),
  );
  configureDnsDuration(o, "2s", dnsOption, bootstrapOption);

  o = section.option(
    form.ListValue,
    "dns_query_mode",
    _("DNS query mode"),
    _("Applies to main and Bootstrap DNS. Parallel sends the query to multiple servers at once and uses the first usable answer."),
  );
  o.value("sequential", _("Sequential"));
  o.value("parallel", _("Parallel"));
  o.default = "sequential";
  o.rmempty = false;
  const dnsQueryMode = o;
  const recoveryVisibility = dnsRecoveryInterval.checkDepends;
  dnsRecoveryInterval.depends("dns_query_mode", "sequential");
  dnsRecoveryInterval.checkDepends = function (sectionId) {
    const mode = dnsQueryMode.formvalue(sectionId) ?? dnsQueryMode.cfgvalue(sectionId);
    return mode === "sequential" && recoveryVisibility.call(this, sectionId);
  };

  o = section.option(
    form.Value,
    "dns_rewrite_ttl",
    _("DNS Rewrite TTL"),
    _("Time in seconds for DNS record caching (default: 60)"),
  );
  o.default = "60";
  o.rmempty = false;
  o.validate = function (_section_id, value) {
    return /^\d+$/.test(value) && Number(value) <= 4294967295
      ? true
      : _("TTL must be an integer from 0 to 4294967295");
  };

  o = section.option(form.ListValue, "dns_strategy", _("DNS Strategy"));
  o.value("prefer_ipv4", _("Prefer IPv4"));
  o.value("ipv4_only", _("IPv4 only"));
  o.value("prefer_ipv6", _("Prefer IPv6"));
  o.value("ipv6_only", _("IPv6 only"));
  o.default = "prefer_ipv4";
  o.rmempty = false;

  o = section.option(
    form.Flag,
    "dns_detour_enabled",
    _("DNS through proxy"),
    _("Route main DNS requests through the selected section."),
  );
  configureDownloadViaProxyFlag(o, "dns_detour_section");
  o.depends("dns_use_provider", "0");
  o.retain = true;

  o = section.option(
    form.ListValue,
    "dns_detour_section",
    _("DNS requests through section"),
  );
  o.depends({ dns_detour_enabled: "1", dns_use_provider: "0" });
  o.retain = true;
  configureDownloadSectionOption(o, "dns_detour_section");

  o = section.option(
    widgets.DeviceSelect,
    "source_network_interfaces",
    _("Source Network Interface"),
    _("Select the network interface from which the traffic will originate"),
  );
  o.default = "br-lan";
  o.noaliases = true;
  o.nobridges = false;
  o.noinactive = false;
  o.multiple = true;
  o.filter = function (section_id, value) {
    // Block specific interface names from being selectable
    const blocked = ["wan", "phy0-ap0", "phy1-ap0", "pppoe-wan"];
    if (blocked.includes(value)) {
      return false;
    }

    // Try to find the device object by its name
    const device = this.devices.find((dev) => dev.getName() === value);

    // If no device is found, allow the value
    if (!device) {
      return true;
    }

    // Check the type of the device
    const type = device.getType();

    // Consider any Wi-Fi / wireless / wlan device as invalid
    const isWireless =
      type === "wifi" || type === "wireless" || type.includes("wlan");

    // Allow only non-wireless devices
    return !isWireless;
  };

  o = section.option(
    form.Flag,
    "enable_output_network_interface",
    _("Enable Output Network Interface"),
    _("You can select Output Network Interface, by default autodetect"),
  );
  o.default = "0";
  o.rmempty = false;

  o = section.option(
    widgets.DeviceSelect,
    "output_network_interface",
    _("Output Network Interface"),
    _("Select the network interface to which the traffic will originate"),
  );
  o.noaliases = true;
  o.multiple = false;
  o.depends("enable_output_network_interface", "1");
  o.filter = function (section_id, value) {
    // Blocked interface names that should never be selectable
    const blockedInterfaces = ["br-lan"];

    // Reject immediately if the value matches any blocked interface
    if (blockedInterfaces.includes(value)) {
      return false;
    }

    // Reject lan*
    if (value.startsWith("lan")) {
      return false;
    }

    // Reject tun*, wg*, vpn*, awg*, oc*
    if (
      value.startsWith("tun") ||
      value.startsWith("wg") ||
      value.startsWith("vpn") ||
      value.startsWith("awg") ||
      value.startsWith("oc")
    ) {
      return false;
    }

    // Try to find the device object with the given name
    const device = this.devices.find((dev) => dev.getName() === value);

    // If no device is found, allow the value
    if (!device) {
      return true;
    }

    // Get the device type (e.g., "wifi", "ethernet", etc.)
    const type = device.getType();

    // Reject wireless-related devices
    const isWireless =
      type === "wifi" || type === "wireless" || type.includes("wlan");

    return !isWireless;
  };

  o = section.option(
    form.Flag,
    "enable_badwan_interface_monitoring",
    _("Interface Monitoring"),
    _("Interface monitoring for Bad WAN"),
  );
  o.default = "0";
  o.rmempty = false;

  o = section.option(
    widgets.NetworkSelect,
    "badwan_monitored_interfaces",
    _("Monitored Interfaces"),
    _("Select the WAN interfaces to be monitored"),
  );
  o.depends("enable_badwan_interface_monitoring", "1");
  o.multiple = true;
  o.filter = function (section_id, value) {
    // Reject if the value is in the blocked list ['lan', 'loopback']
    if (["lan", "loopback"].includes(value)) {
      return false;
    }

    // Reject if the value starts with '@' (means it's an alias/reference)
    if (value.startsWith("@")) {
      return false;
    }

    // Otherwise allow it
    return true;
  };

  o = section.option(
    form.Value,
    "badwan_reload_delay",
    _("Interface Monitoring Delay"),
    _("Delay in milliseconds before reloading Forkop after interface UP"),
  );
  o.depends("enable_badwan_interface_monitoring", "1");
  o.default = "2000";
  o.rmempty = false;
  o.validate = function (section_id, value) {
    if (!value) {
      return _("Delay value cannot be empty");
    }
    return true;
  };

  if (!main.IS_FORKOP_LITE) {
    o = section.option(
      form.Flag,
      "enable_yacd",
      _("Enable YACD"),
      `<a href="${main.getClashUIUrl()}" target="_blank">${main.getClashUIUrl()}</a>`,
    );
    o.default = "0";
    o.rmempty = false;
  }

  const setBitTorrentDirectSupported = configureBitTorrentDirect(
    section.option(
      form.Flag,
      "bittorrent_direct",
      _("Route detected BitTorrent directly"),
    ),
  );

  o = section.option(
    form.Flag,
    "disable_quic",
    _("Disable QUIC globally"),
    _(
      "Block QUIC in intercepted traffic and UDP/443 in direct Internet traffic from client interfaces. Local services and port forwards are excluded. Overrides the VPN-only setting while enabled.",
    ),
  );
  o.default = "1";
  o.rmempty = false;

  o = section.option(
    form.Flag,
    "disable_quic_vpn",
    _("Disable QUIC for VPN traffic"),
    _(
      "Block QUIC only when a routing rule sends traffic through a proxy or VPN. Earlier DIRECT rules and source exclusions are preserved. This setting remains selected when global blocking is toggled.",
    ),
  );
  o.default = "0";
  o.rmempty = false;

  o = section.option(
    form.Flag,
    "whatsapp_real_dns",
    _("Use real IP addresses for WhatsApp"),
    _(
      "Requires downloaded Meta subnet lists in an enabled routing section without source or port filters. Keeps existing routes and explicit DNS rules. Devices must use the router DNS. Custom DNS rules may override this setting.",
    ),
  );
  o.default = "0";
  o.rmempty = false;

  o = section.option(
    form.Flag,
    "list_update_enabled",
    _("Enable list updates"),
    _("Enable automatic updates for remote lists and rule sets"),
  );
  o.default = "1";
  o.rmempty = false;

  o = section.option(
    form.Value,
    "update_interval",
    _("List Update Frequency"),
    _("Enter an interval of at least 1 minute, for example 45m, 12h or 1d"),
  );
  o.depends("list_update_enabled", "1");
  configureScheduledUpdateInterval(o);

  o = section.option(
    form.Flag,
    "component_update_check_enabled",
    _("Automatic component update checks"),
    _("Automatically check installed components for new versions"),
  );
  o.default = "0";
  o.rmempty = false;

  o = section.option(
    form.Value,
    "component_update_check_interval",
    _("Component update check interval"),
    _("Enter an interval of at least 1 minute, for example 45m, 12h or 1d"),
  );
  o.depends("component_update_check_enabled", "1");
  configureScheduledUpdateInterval(o);

  o = section.option(
    form.Value,
    "latency_test_url",
    _("Latency test URL"),
    _(
      "Default address for checking server availability and latency. URLTest uses its own address.",
    ),
  );
  latencyTestUrlChoices().forEach((value) => o.value(value));
  o.default =
    main.DEFAULT_LATENCY_TEST_URL || "https://www.gstatic.com/generate_204";
  o.rmempty = false;
  o.validate = function (_section_id, value) {
    return validateLatencyTestUrl(value);
  };

  o = section.option(
    form.DynamicList,
    "subscription_exclude_regex",
    _("Globally exclude subscription nodes by regular expression"),
    _(
      "Remove matching nodes from every current and future subscription before Xrust, URLTest, Priority, and the dashboard are generated.",
    ),
  );
  o.rmempty = true;
  o.validate = validateRegex;

  o = section.option(
    form.Flag,
    "download_lists_via_proxy",
    _("Download lists through a section"),
    _("Download remote lists and rule sets via the selected section"),
  );
  configureDownloadViaProxyFlag(o, "download_lists_via_proxy_section");

  o = section.option(
    form.ListValue,
    "download_lists_via_proxy_section",
    _("Download lists through"),
  );
  o.depends("download_lists_via_proxy", "1");
  configureDownloadSectionOption(o, "download_lists_via_proxy_section");

  o = section.option(
    form.Flag,
    "download_components_via_proxy",
    _("Download components through a section"),
    _("Download component packages via the selected section"),
  );
  configureDownloadViaProxyFlag(o, "download_components_via_proxy_section");

  o = section.option(
    form.ListValue,
    "download_components_via_proxy_section",
    _("Download components through"),
  );
  o.depends("download_components_via_proxy", "1");
  configureDownloadSectionOption(o, "download_components_via_proxy_section");

  o = section.option(
    form.Flag,
    "dont_touch_dhcp",
    _("Dont Touch My DHCP!"),
    _("Forkop X will not modify your DHCP configuration"),
  );
  o.default = "0";
  o.rmempty = false;

  o = section.option(
    form.ListValue,
    "config_path",
    _("Config File Path"),
    _(
      "Select path for Xrust config file. Change this ONLY if you know what you are doing",
    ),
  );
  o.value("/etc/xrust/config.json", "Flash (/etc/xrust/config.json)");
  o.value("/tmp/xrust/config.json", "RAM (/tmp/xrust/config.json)");
  o.default = "/etc/xrust/config.json";
  o.rmempty = false;

  const loadConfigPath = o.load;
  o.load = function (section_id) {
    const path = this.cfgvalue(section_id);
    if (path && !this.keylist.includes(path)) {
      this.value(path, path);
    }
    return loadConfigPath.call(this, section_id);
  };

  o = section.option(
    form.Value,
    "cache_path",
    _("Cache File Path"),
    _(
      "Select or enter path for Xrust cache file. Change this ONLY if you know what you are doing",
    ),
  );
  o.value("/tmp/xrust/cache.db", "RAM (/tmp/xrust/cache.db)");
  o.value(
    "/usr/share/xrust/cache.db",
    "Flash (/usr/share/xrust/cache.db)",
  );
  o.default = "/tmp/xrust/cache.db";
  o.rmempty = false;
  o.validate = function (section_id, value) {
    if (!value) {
      return _("Cache file path cannot be empty");
    }

    if (!value.startsWith("/")) {
      return _("Path must be absolute (start with /)");
    }

    if (!value.endsWith("cache.db")) {
      return _("Path must end with cache.db");
    }

    const parts = value.split("/").filter(Boolean);
    if (parts.length < 2) {
      return _("Path must contain at least one directory (like /tmp/cache.db)");
    }

    return true;
  };

  o = section.option(
    form.ListValue,
    "log_level",
    _("Log Level"),
    _("Select the log level for Xrust"),
  );
  o.value("trace", "Trace");
  o.value("debug", "Debug");
  o.value("info", "Info");
  o.value("warn", "Warn");
  o.value("error", "Error");
  o.value("fatal", "Fatal");
  o.value("panic", "Panic");
  o.default = "warn";
  o.rmempty = false;

  o = section.option(
    form.MultiValue,
    "bypass_services",
    _("Services outside interception"),
    _("The exclusion applies only to IP addresses. Connections by domain name follow the general routing rules."),
  );
  o.rmempty = true;
  const loadBypassServices = o.load;
  const renderBypassServices = o.renderWidget;
  const pendingBypassLabel = _("Waiting for the rule to apply");
  let bypassSupport;
  o.load = async function (sectionId) {
    const saved = await loadBypassServices.call(this, sectionId);
    this.keylist = [];
    this.vallist = [];
    bypassSupport = undefined;
    let services = [];
    try {
      const result = await (main.isReadOnlyForkopView?.()
        ? main.readForkopStatus("service_bypass_status")
        : fs.exec("/usr/bin/forkop", ["service_bypass_status"]));
      if (result.code !== 0) throw new Error("service_bypass_status");
      const state = JSON.parse(result.stdout);
      if (!Array.isArray(state?.services)) throw new Error("service_bypass_status");
      services = state.services;
      bypassSupport = state.support;
    } catch (_error) {
      bypassSupport = "unknown";
    }
    const labels = {
      active: _("Active"),
      missing: _("Service unavailable"),
      pending: pendingBypassLabel,
      shared: _("No dedicated cgroup"),
      stopped: _("Stopped"),
    };
    for (const { name, state } of services) {
      if (bypassSupport === "missing" && (state === "ready" || state === "pending")) {
        this.value(name, E("span", {}, [name, E("span", { "data-bypass-module": state },
          " (%s)".format(_("Kernel module required")))]));
      } else {
        this.value(name, labels[state] ? "%s (%s)".format(name, labels[state]) : name);
      }
    }
    for (const name of L.toArray(saved)) {
      if (!this.keylist.includes(name)) this.value(name);
    }
    return saved;
  };
  o.renderWidget = function (...args) {
    const messages = {
      unavailable: _("This firmware does not expose dedicated service cgroups."),
      unknown: _("Unable to read the OpenWrt service list."),
    };
    const hasChoices = this.keylist.length > 0;
    const field = hasChoices ? renderBypassServices.apply(this, args)
      : E("div", { class: "cbi-value-description" }, messages[bypassSupport] || _("No OpenWrt services available."));
    if (bypassSupport === "ready" || (!hasChoices && bypassSupport !== "missing")) return field;
    if (bypassSupport !== "missing") {
      return E("div", {}, [field, E("div", { class: "cbi-value-description" }, messages[bypassSupport])]);
    }
    if (this.map.readonly || main.isReadOnlyForkopView?.()) return field;

    const notice = E("div", { class: "cbi-value-description", hidden: true });
    const install = E("button", { type: "button", class: "btn cbi-button" },
      _("Install kernel module"));
    install.addEventListener("click", async () => {
      install.disabled = true;
      notice.hidden = false;
      notice.textContent = _("Installing kernel support for service exclusions…");
      try {
        const start = await main.ForkopShellMethods.componentActionStart("service_bypass", "install");
        if (!start.success) throw new Error();
        const result = await main.ForkopShellMethods.waitComponentActionJob(start.data.job_id);
        if (!result.success || !result.data.success) {
          const message = result.data?.message === "Could not refresh the OpenWrt package indexes"
            ? _("Could not refresh the OpenWrt package indexes.")
            : "";
          throw new Error(message);
        }
        bypassSupport = "ready";
        const updateLabels = (root) => {
          for (const label of root.querySelectorAll("[data-bypass-module]")) {
            label.textContent = label.getAttribute("data-bypass-module") === "pending"
              ? " (%s)".format(pendingBypassLabel) : "";
            label.removeAttribute("data-bypass-module");
          }
        };
        updateLabels(field);
        for (const label of this.vallist) {
          if (typeof label !== "string") updateLabels(label);
        }
        install.remove();
        notice.textContent = _("Kernel support for service exclusions is ready.");
      } catch (error) {
        notice.textContent = error?.message || _("Failed to install kernel support for service exclusions.");
        install.disabled = false;
      }
    });
    return E("div", {}, [field, notice, install]);
  };

  o = section.option(
    form.Flag,
    "exclude_ntp",
    _("Exclude NTP"),
    _(
      "Exclude NTP protocol traffic from the tunnel to prevent it from being routed through the proxy or VPN",
    ),
  );
  o.default = "0";
  o.rmempty = false;

  return setBitTorrentDirectSupported;
}

const EntryPoint = {
  createSettingsContent,
};

return baseclass.extend(EntryPoint);
