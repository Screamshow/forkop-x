"use strict";
"require view";
"require form";
"require baseclass";
"require uci";
"require ui";
"require view.forkop.main as main";

// Global settings
"require view.forkop.settings as settings";
"require view.forkop.whatsapp as whatsapp";

// Sections
"require view.forkop.section as section";

// Dashboard
"require view.forkop.dashboard as dashboard";

// Monitoring
"require view.forkop.monitoring as monitoring";

// Diagnostic
"require view.forkop.diagnostic as diagnostic";

// Updates
"require view.forkop.updates as updates";
const _ = main.translateForkop;

// Keep LuCI's apply/confirm/rollback protocol, but skip its network settling
// delay when the complete set of staged changes belongs to Forkop alone.
function configureForkopApplyHoldoff() {
  const changes = ui.changes;
  if (changes.forkopHoldoffConfigured) return;
  changes.forkopHoldoffConfigured = true;

  const originalApply = changes.apply;
  const originalConfirm = changes.confirm;
  let forkopOnly = false;
  let confirmingForkop = false;

  document.addEventListener("uci-applied", () => {
    if (!confirmingForkop) return;
    confirmingForkop = false;

    // Keep LuCI's confirmation visible until its native page refresh.
    const displayStatus = changes.displayStatus;
    const displayCommitted = function (status, content) {
      if (status !== "notice") return displayStatus.call(this, status, content);
      changes.displayStatus = displayStatus;
      return displayStatus.call(
        this,
        status,
        E("p", {}, _("Settings saved. Refreshing the page…")),
      );
    };
    changes.displayStatus = displayCommitted;
    Promise.resolve().then(() => {
      if (changes.displayStatus === displayCommitted) changes.displayStatus = displayStatus;
    });
  });

  changes.apply = function () {
    const context = this;
    const args = arguments;
    forkopOnly = false;
    confirmingForkop = false;
    return uci
      .changes()
      .catch(() => null)
      .then((pending) => {
        const packages = Object.keys(pending || {});
        forkopOnly =
          packages.every((name) => Array.isArray(pending[name])) &&
          packages.filter((name) => pending[name].length > 0).length === 1 &&
          Array.isArray(pending?.[main.FORKOP_UCI_PACKAGE]) &&
          pending[main.FORKOP_UCI_PACKAGE].length > 0;
        return originalApply.apply(context, args);
      });
  };

  changes.confirm = function () {
    const skipHoldoff = forkopOnly;
    forkopOnly = false;
    confirmingForkop = skipHoldoff;
    const holdoff = L.env.apply_holdoff;
    try {
      // Native confirm schedules its first request synchronously. Restore the
      // shared setting immediately, including when native confirm throws.
      if (skipHoldoff) L.env.apply_holdoff = 0;
      return originalConfirm.apply(this, arguments);
    } catch (error) {
      confirmingForkop = false;
      throw error;
    } finally {
      L.env.apply_holdoff = holdoff;
    }
  };
}

const UCI_PACKAGE = main.FORKOP_UCI_PACKAGE;

function configureMultiSelectScrolling() {
  const dropdown = ui.Dropdown?.prototype;
  if (!dropdown?.setFocus || dropdown.forkopMultiSelectScrollingConfigured) return;
  dropdown.forkopMultiSelectScrollingConfigured = true;
  const setFocus = dropdown.setFocus;
  const getScrollParent = dropdown.getScrollParent;
  const prefix = `cbid.${UCI_PACKAGE}.`;
  const isForkopMultiSelect = (instance, widget) =>
    instance.options.multiple && widget.id.startsWith(prefix);

  if (getScrollParent) {
    dropdown.getScrollParent = function (widget) {
      const parent = getScrollParent.call(this, widget);
      if (!isForkopMultiSelect(this, widget) || "ontouchstart" in window) return parent;

      // On desktop LuCI positions the menu using the scroll parent's bounds.
      // The document body can extend well beyond the visible viewport.
      return {
        getBoundingClientRect() {
          const bounds = parent.getBoundingClientRect();
          return {
            top: Math.max(0, bounds.top),
            bottom: Math.min(window.innerHeight, bounds.bottom),
          };
        },
      };
    };
  }

  dropdown.setFocus = function (widget, item, scroll) {
    if (!isForkopMultiSelect(this, widget)) {
      return setFocus.apply(this, arguments);
    }

    if (!item || widget.hasAttribute("locked-in")) return;
    widget.querySelectorAll(".focus").forEach((current) => current.classList.remove("focus"));
    item.classList.add("focus");
    const list = item.parentElement;
    if (list?.classList.contains("dropdown")) {
      const top = list.getBoundingClientRect().top + list.clientTop;
      const bottom = top + list.clientHeight;
      const row = item.getBoundingClientRect();
      if (scroll || row.top < top) list.scrollTop += row.top - top;
      else if (row.bottom > bottom) list.scrollTop += row.bottom - bottom;
    }
    // Keep focus and keyboard navigation without scrolling the page or modal.
    item.focus({ preventScroll: true });
  };
}

function renderSectionAdd(sectionRef, extra_class) {
  const el = form.GridSection.prototype.renderSectionAdd.apply(sectionRef, [
    extra_class,
  ]);
  const nameEl = el.querySelector(".cbi-section-create-name");

  ui.addValidator(
    nameEl,
    "uciname",
    true,
    (value) => {
      const button = el.querySelector(".cbi-section-create > .cbi-button-add");
      const uciconfig = sectionRef.uciconfig || sectionRef.map.config;

      if (!value) {
        button.disabled = true;
        return true;
      }

      if (uci.get(uciconfig, value)) {
        button.disabled = true;
        return _("Expecting: %s").format(_("unique UCI identifier"));
      }

      button.disabled = null;
      return true;
    },
    "blur",
    "keyup",
  );

  return el;
}

function getRuleEditButtonText() {
  const label = _("Edit rule action");

  return label === "Edit rule action" ? "Edit" : label;
}

function configureGridSection(sectionRef, type, title, addTitle) {
  sectionRef.anonymous = false;
  sectionRef.addremove = true;
  sectionRef.sortable = true;
  sectionRef.rowcolors = true;
  sectionRef.nodescriptions = true;
  sectionRef.modaltitle = function (section_id) {
    const label = uci.get(UCI_PACKAGE, section_id, "label");
    return section_id ? `${title}: ${label || section_id}` : addTitle;
  };
  sectionRef.sectiontitle = function (section_id) {
    return uci.get(UCI_PACKAGE, section_id, "label") || section_id;
  };
  sectionRef.renderSectionAdd = function (extra_class) {
    return renderSectionAdd(sectionRef, extra_class);
  };

  if (type === "section") {
    sectionRef.renderRowActions = function (section_id) {
      return form.TableSection.prototype.renderRowActions.call(
        this,
        section_id,
        getRuleEditButtonText(),
      );
    };
  }
}

function configuredRegexPatterns(sections) {
  const byId = new Map(sections.map((section) => [section[".name"], section]));
  const patterns = new Map();
  const values = (value) => Array.isArray(value) ? value : String(value || "").split(" ");
  const add = (section, entries) => {
    for (const pattern of entries)
      if (pattern) patterns.set(pattern, section.label || section.name || section[".name"]);
  };
  for (const section of sections) {
    if (section.enabled === "0") continue;
    const type = section[".type"];
    if (type === "settings") {
      add(section, values(section.subscription_exclude_regex));
      continue;
    }
    if (type === "section") {
      add(section, values(section.domain_regex));
      add(section, values(section.domain).filter(value => value.startsWith("regex:"))
        .map(value => value.slice("regex:".length)));
      continue;
    }
    const owner = type === "priority_level"
      ? byId.get(byId.get(section.group)?.section)
      : byId.get(section.section);
    if (!owner || owner.enabled === "0") continue;
    if (type === "subscription_url") {
      add(section, values(section.exclude_regex));
    } else if (type === "urltest" || (type === "priority_level" && section.direct !== "1")) {
      const mode = section.filter_mode || section.urltest_filter_mode ||
        (type === "priority_level" ? "include" : "disabled");
      if (mode === "include" || mode === "mixed")
        add(section, values(section.include_regex ?? section.regex));
      if (mode === "exclude" || mode === "mixed")
        add(section, values(section.exclude_regex));
    }
  }
  return [...patterns];
}

async function validateConfiguredRegexPatterns() {
  const patterns = configuredRegexPatterns(uci.sections(UCI_PACKAGE));
  if (!patterns.length) return;
  let batch = [];
  let size = 0;
  const validate = async () => {
    if (!batch.length) return;
    const result = await main.writeForkopUi("validate_regex", JSON.stringify(batch.map(([pattern]) => pattern)));
    if (result.code !== 0) throw new TypeError(result.stderr);
    const { invalid } = JSON.parse(result.stdout);
    if (Number.isInteger(invalid))
      throw new TypeError(`${_("Invalid regular expression")}: ${batch[invalid]?.[1] || ""}`);
    batch = [];
    size = 0;
  };
  for (const entry of patterns) {
    // LuCI bounds a URL-encoded form body at 100 KiB.
    const encoded = new URLSearchParams({ value: JSON.stringify(entry[0]) });
    const bytes = encoded.toString().length - "value=".length + 3;
    if (bytes >= 96000) throw new TypeError(_("Invalid regular expression"));
    if (size + bytes >= 96000) await validate();
    batch.push(entry);
    size += bytes;
  }
  await validate();
}

function configureRegexValidation(map) {
  const save = map.save;
  map.save = function (callback, silent) {
    return save.call(this, async function (...args) {
      if (callback) await callback.apply(this, args);
      await validateConfiguredRegexPatterns();
    }, silent);
  };
}

const EntryPoint = {
  // LuCI dispatches Save & Apply to the view, not the form.Map.
  handleSaveApply(ev, mode) {
    const refreshUiState = function () {
      main.ForkopShellMethods.getUiState()
        .then((response) => {
          if (
            response?.success &&
            typeof main.applyUiStateToStore === "function"
          ) {
            main.applyUiStateToStore(response.data);
          }
        })
        .catch(() => null);
    };

    return Promise.resolve()
      .then(() => view.prototype.handleSaveApply.call(this, ev, mode))
      .then((result) => {
        window.setTimeout(refreshUiState, 250);

        return result;
      })
      .catch((error) => {
        refreshUiState();

        throw error;
      });
  },

  async render() {
    configureForkopApplyHoldoff();
    configureMultiSelectScrolling();
    main.injectGlobalStyles();
    const uiCapabilities = {
      loaded: false,
      xrustTailscale: false,
      xrustSocks5: false,
    };
    let uiCapabilitiesPromise = null;

    const applyUiCapabilities = function () {
      if (main.store && typeof main.store.set === "function") {
        const currentSystemInfo = main.store.get().diagnosticsSystemInfo;
        main.store.set({
          diagnosticsSystemInfo: {
            ...currentSystemInfo,
            providerInfoLoaded: true,
            xrust_tailscale: uiCapabilities.xrustTailscale ? 1 : 0,
          },
        });
      }
    };

    const updateUiCapabilities = function (data) {
      uiCapabilities.loaded = true;
      uiCapabilities.xrustTailscale = Number(data?.xrust_tailscale) === 1;
      uiCapabilities.xrustSocks5 = Number(data?.xrust_socks5) === 1;
      setBitTorrentDirectSupported(data?.xrust_bittorrent_direct === 1);
      applyUiCapabilities();

      return uiCapabilities;
    };

    const applyUiState = function (data) {
      const result = updateUiCapabilities(data?.capabilities || data || {});

      if (typeof main.applyUiStateToStore === "function" && data?.service) {
        main.applyUiStateToStore(data);
      } else if (
        main.store &&
        typeof main.store.set === "function" &&
        data?.service
      ) {
        main.store.set({
          servicesInfoWidget: {
            loading: false,
            failed: false,
            data: {
              xrust: Number(data.service.xrust?.running) || 0,
              forkopRunning: Number(data.service.forkop?.running) || 0,
              forkopEnabled: Number(data.service.forkop?.enabled) || 0,
              forkopStatus: data.service.forkop?.status || "",
            },
          },
        });
      }

      return result;
    };

    const loadUiCapabilities = function () {
      if (uiCapabilities.loaded) {
        return Promise.resolve(uiCapabilities);
      }

      if (uiCapabilitiesPromise) {
        return uiCapabilitiesPromise;
      }

      uiCapabilitiesPromise = main.ForkopShellMethods.getUiCapabilities()
        .then((response) => {
          if (!response?.success) {
            throw new Error("UI capabilities request failed");
          }

          return updateUiCapabilities(response.data);
        })
        .catch((error) => {
          console.warn("Failed to load Forkop UI capabilities", error);
          return main.ForkopShellMethods.getUiState()
            .then((response) => {
              if (!response?.success) {
                throw new Error("UI state request failed");
              }

              return applyUiState(response.data);
            })
            .catch((fallbackError) => {
              console.warn("Failed to load Forkop UI state", fallbackError);
              return uiCapabilities;
            });
        })
        .finally(() => {
          uiCapabilitiesPromise = null;
        });

      return uiCapabilitiesPromise;
    };
    const forkopMap = new form.Map(
      UCI_PACKAGE,
      main.IS_FORKOP_LITE ? main.FORKOP_NAME : _("Forkop X Settings"),
      null,
    );
    whatsapp.configureMap(forkopMap);
    configureRegexValidation(forkopMap);
    forkopMap.tabbed = true;

    const rulesSection = forkopMap.section(
      form.GridSection,
      "section",
      _("Sections"),
      _("Drag rows to change priority. The rule at the top is checked first."),
    );
    configureGridSection(
      rulesSection,
      "section",
      _("Section"),
      _("Add a section"),
    );
    section.configureSectionSection(rulesSection);
    section.createSectionContent(rulesSection, loadUiCapabilities);

    const settingsSection = forkopMap.section(
      form.TypedSection,
      "settings",
      _("Settings"),
    );
    settingsSection.anonymous = true;
    settingsSection.addremove = false;
    settingsSection.cfgsections = function () {
      return ["settings"];
    };
    const setBitTorrentDirectSupported =
      settings.createSettingsContent(settingsSection);

    const diagnosticSection = forkopMap.section(
      form.TypedSection,
      "diagnostic",
      _("Diagnostics"),
    );
    diagnosticSection.anonymous = true;
    diagnosticSection.addremove = false;
    diagnosticSection.cfgsections = function () {
      return ["diagnostic"];
    };
    diagnostic.createDiagnosticContent(diagnosticSection);

    const dashboardSection = forkopMap.section(
      form.TypedSection,
      "dashboard",
      _("Dashboard"),
    );
    dashboardSection.anonymous = true;
    dashboardSection.addremove = false;
    dashboardSection.cfgsections = function () {
      return ["dashboard"];
    };
    dashboard.createDashboardContent(dashboardSection);

    const monitoringSection = forkopMap.section(
      form.TypedSection,
      "monitoring",
      _("Monitoring"),
    );
    monitoringSection.anonymous = true;
    monitoringSection.addremove = false;
    monitoringSection.cfgsections = function () {
      return ["monitoring"];
    };
    monitoring.createMonitoringContent(monitoringSection);

    const updatesSection = forkopMap.section(
      form.TypedSection,
      "updates",
      _("Components"),
    );
    updatesSection.anonymous = true;
    updatesSection.addremove = false;
    updatesSection.cfgsections = function () {
      return ["updates"];
    };
    updates.createUpdatesContent(updatesSection);

    if (!main.IS_FORKOP_LITE) {
      const tailscale = await L.require("view.forkop.tailscale");
      const tailscaleSection = forkopMap.section(
        form.TypedSection,
        "tailscale_native",
        "Tailscale",
      );
      tailscaleSection.anonymous = true;
      tailscaleSection.addremove = false;
      tailscaleSection.cfgsections = () => ["tailscale_native"];
      tailscale.createTailscaleContent(tailscaleSection);
    }

    const rendered = await forkopMap.render();
    // Render the page before checking the core's capabilities.
    window.setTimeout(() => {
      void loadUiCapabilities().catch(() => null);
    }, 0);
    main.coreService({
      waitForLogWatcherStart: loadUiCapabilities,
      logWatcherStartDelayMs: 5000,
    });

    return rendered;
  },
};

return view.extend(EntryPoint);
