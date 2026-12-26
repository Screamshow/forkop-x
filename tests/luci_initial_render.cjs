const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const dir = 'luci-app-forkop/htdocs/luci-static/resources/view/forkop/';

function loadLuciEntry(assetDir, name, context) {
  const source = fs.readFileSync(assetDir + name + '.js', 'utf8');
  return vm.runInContext(`(function () { ${source}\n})()`, context);
}

async function checkInitialRender(assetDir, { saved, supported, readonly = false, lite = false }) {
  let calls = 0;
  let resolveCapabilities;
  let coreOptions;
  let bitTorrent;
  let loadSectionCapabilities;
  const modules = [];
  const writes = [];
  const scheduled = [];
  const pending = new Promise(resolve => { resolveCapabilities = resolve; });
  const probe = () => { calls++; return pending; };
  const tab = new Proxy({}, { get: () => () => {} });
  const nativeScrollParent = { getBoundingClientRect: () => ({ top: -300, bottom: 1600 }) };
  class Dropdown {
    getScrollParent() { return nativeScrollParent; }
    setFocus() { return 'native focus'; }
  }
  const map = {
    readonly,
    section: () => ({
      option(_type, name) {
        const option = {
          map,
          value() {},
          depends() {},
          cfgvalue: () => saved,
          load: () => saved,
          write(_id, value) { writes.push(value); },
          remove() { writes.push(null); },
          renderWidget(_id, _index, value) {
            return { value: value ?? this.default, readonly: this.readonly };
          },
        };
        if (name === 'bittorrent_direct') bitTorrent = option;
        return option;
      },
    }),
    async render() {
      const value = await bitTorrent.load('settings');
      return bitTorrent.renderWidget('settings', 0, value);
    },
  };
  const context = vm.createContext({
    main: { FORKOP_UCI_PACKAGE: 'forkop', IS_FORKOP_LITE: lite, FORKOP_NAME: 'Forkop X Lite',
      translateForkop: value => value, injectGlobalStyles() {},
      DNS_SERVER_OPTIONS: {}, BOOTSTRAP_DNS_SERVER_OPTIONS: {}, getClashUIUrl: () => '',
      ForkopShellMethods: { getUiCapabilities: probe }, coreService: options => { coreOptions = options; } },
    L: { require: async name => { modules.push(name); return { createTailscaleContent() {} }; } },
    fs: { exec: probe },
    form: { Map: function () { return map; } },
    ui: { changes: { forkopHoldoffConfigured: true }, Dropdown },
    uci: {}, view: { extend: value => value }, baseclass: { extend: value => value },
    widgets: {}, E: (_tag, _attrs, text) => ({ text, replaceChildren(...children) { this.children = children; } }),
    window: { setTimeout: fn => scheduled.push(fn), innerHeight: 700 },
    section: {
      configureSectionSection() {},
      createSectionContent(_section, load) { loadSectionCapabilities = load; },
    },
    dashboard: tab, monitoring: tab, whatsapp: tab,
    diagnostic: tab, updates: tab,
    console,
  });
  context.settings = loadLuciEntry(assetDir, 'settings', context);
  const entry = loadLuciEntry(assetDir, 'forkop', context);
  let timeout;
  const widget = await Promise.race([
    entry.render(),
    new Promise((_, reject) => { timeout = setTimeout(() => reject(Error('initial render waited for RPC')), 200); }),
  ]).finally(() => clearTimeout(timeout));
  assert.equal(calls, 0, 'no capability probe before rendering');
  assert.deepEqual(modules, lite ? [] : ['view.forkop.tailscale']);
  assert.deepEqual(widget.children[0], { value: saved ?? '0', readonly: true });
  if (saved === undefined && !lite && !readonly) {
    checkMultiSelectScrolling(Dropdown, nativeScrollParent);
  }
  scheduled[0]();
  const capabilities = coreOptions.waitForLogWatcherStart();
  assert.equal(loadSectionCapabilities(), capabilities, 'the section modal reuses the pending capability request');
  assert.equal(calls, 1, 'capability probe starts in background');
  bitTorrent.write('settings', '0');
  bitTorrent.remove('settings');
  assert.deepEqual(writes, [], 'saving during capability detection preserves UCI');

  resolveCapabilities({ success: true, data: {
    xrust_tailscale: 1, xrust_bittorrent_direct: supported ? 1 : 0, xrust_socks5: supported ? 1 : 0,
  } });
  assert.equal((await capabilities).xrustTailscale, true);
  assert.equal((await capabilities).xrustSocks5, supported);
  assert.deepEqual(widget.children[0], { value: saved ?? (supported ? '1' : '0'), readonly: !supported || readonly });
  bitTorrent.write('settings', '0');
  assert.deepEqual(writes, supported && !readonly ? ['0'] : []);
}

function checkMultiSelectScrolling(Dropdown, nativeScrollParent) {
  const dropdown = new Dropdown();
  dropdown.options = { multiple: true };
  const widget = {
    id: 'cbid.forkop.settings.bypass_services',
    hasAttribute: () => false,
    querySelectorAll: () => [],
  };
  const unrelated = { id: 'cbid.network.lan.device' };
  assert.equal(dropdown.getScrollParent(widget).getBoundingClientRect().top, 0);
  assert.equal(dropdown.getScrollParent(widget).getBoundingClientRect().bottom, 700);
  assert.equal(dropdown.getScrollParent(unrelated), nativeScrollParent);
  assert.equal(dropdown.setFocus(unrelated), 'native focus');

  const list = {
    classList: { contains: name => name === 'dropdown' },
    getBoundingClientRect: () => ({ top: 100 }),
    clientTop: 1,
    clientHeight: 80,
    scrollTop: 0,
  };
  let preventScroll;
  const item = {
    parentElement: list,
    classList: { add: name => assert.equal(name, 'focus') },
    getBoundingClientRect: () => ({ top: 170, bottom: 200 }),
    focus: options => { preventScroll = options.preventScroll; },
  };
  dropdown.setFocus(widget, item);
  assert.equal(preventScroll, true, 'focusing a choice must not scroll the page');
  assert.equal(list.scrollTop, 19, 'keyboard navigation scrolls the dropdown only');
  dropdown.setFocus(widget, item, true);
  assert.equal(list.scrollTop, 88, 'opening focuses the first or selected row');
  dropdown.options.multiple = false;
  assert.equal(dropdown.setFocus(widget), 'native focus');
}

function checkLegacyMainSurface(main) {
  // Cached views can load the new main.js after an upgrade.
  assert.equal(typeof main.bulkValidate, 'function', 'older section.js calls bulkValidate');
  const validation = main.bulkValidate(['ok', 'invalid'], value => ({
    valid: value === 'ok', message: value === 'ok' ? '' : 'Invalid input',
  }));
  assert.deepEqual(structuredClone(validation), {
    valid: false,
    results: [
      { valid: true, message: '', value: 'ok' },
      { valid: false, message: 'Invalid input', value: 'invalid' },
    ],
  });
  assert.equal(typeof main.showToast, 'function', 'older server.js calls showToast');
  for (const method of [
    'getOutboundMetadata',
    'getSubscriptionMetadata',
    'getClashApiProxyLatencies',
    'checkXrustLogs',
  ]) {
    assert.equal(typeof main.ForkopShellMethods[method], 'function', method);
  }
}

async function checkManualSocks5Connection(assetDir) {
  const extendable = { extend(values) { return Object.assign(Object.create(this), values); } };
  const context = vm.createContext({
    baseclass: extendable,
    ui: { DynamicList: extendable, Dropdown: extendable },
    form: { DynamicList: extendable, MultiValue: extendable },
    TextEncoder, URL, URLSearchParams, console, structuredClone,
    document: {
      documentElement: { lang: 'en' },
      querySelector: () => null,
      querySelectorAll: () => [],
    },
    MutationObserver: class { observe() {} },
    uci: {}, fs: {},
  });
  context.main = loadLuciEntry(dir, 'main', context);
  checkLegacyMainSurface(context.main);
  const rules = loadLuciEntry(assetDir, 'section', context);
  const open = 'socks5://127.0.0.1:1080';
  const auth = 'socks5://u+%3A:p%2F%40%23@[::1]:1080#Label';
  const done = new Error('Configured the connection URL field');
  const stored = [open];
  let option;
  let resolveCapabilities;
  const capabilities = new Promise(resolve => { resolveCapabilities = resolve; });
  const section = {
    tab() {},
    taboption(_tab, _type, name, _label, description) {
      if (option) throw done;
      const field = {
        description, load: () => stored, cfgvalue: () => stored,
        depends() {}, value() {}, remove() {},
      };
      if (name === 'selector_proxy_links') option = field;
      return field;
    },
  };
  assert.throws(() => rules.createSectionContent(section, () => capabilities), error => error === done);
  assert.equal(option.modalonly, true);
  assert.match(option.description, /socks5:\/\//);
  assert.equal(option.validate('rule', open), true, 'preserve an existing URL while the capability is unknown');
  assert.notEqual(option.validate('rule', auth), true, 'reject a new URL until the core advertises SOCKS5');
  const loading = option.load('rule');
  resolveCapabilities({ xrustSocks5: true });
  assert.deepEqual(await loading, stored);
  for (const url of [open, auth]) assert.equal(option.validate('rule', url), true);
  for (const url of ['socks4://127.0.0.1:1080', 'socks5://user@127.0.0.1:1080',
    'socks5://user:@127.0.0.1:1080', 'socks5://127.0.0.1:1080?security=tls']) {
    assert.notEqual(option.validate('rule', url), true);
  }
}

function checkDownloadChoices() {
  const source = fs.readFileSync(dir + 'settings.js', 'utf8');
  const start = source.indexOf('function isDownloadSectionAction(');
  const end = source.indexOf('function configureDownloadViaProxyFlag(');
  const listeners = {};
  let value = 'edited-selection', choices;
  const widget = { clearChoices() {}, addChoices(keys) { choices = [...keys]; } };
  const sections = {
    proxy: { '.type': 'section', action: 'connection' },
    tunnel: { '.type': 'section', action: 'vpn' },
    direct: { '.type': 'section', action: 'bypass' },
  };
  const option = {
    map: { data: { state: { values: { forkop: sections } } } },
    value(key, label) { this.keylist.push(key); this.vallist.push(label); },
    renderWidget: () => ({ addEventListener: (event, fn) => { listeners[event] = fn; } }),
    getUIElement: () => widget,
  };
  const context = vm.createContext({ UCI_PACKAGE: 'forkop', uci: { get: () => value }, _: v => v });
  vm.runInContext(source.slice(start, end), context);
  context.configureDownloadSectionOption(option, 'download_section');
  assert.equal(option.load('settings'), value);
  assert.deepEqual([...option.keylist], ['proxy', 'tunnel'], 'only outbound-capable sections are offered');
  option.renderWidget('settings');
  sections.tunnel.enabled = '0';
  listeners.mousedown();
  assert.deepEqual(choices, ['proxy']);
  assert.equal(option.cfgvalue('settings'), 'edited-selection', 'refresh does not rewrite selection');
}

async function checkTailscaleStatusOrder(assetDir) {
  const requests = [];
  const updates = [];
  const watchers = [];
  const option = {};
  function element(tag, attrs = {}, children = []) {
    if (!Array.isArray(children)) children = [children];
    return {
      tag, attrs, children, style: {}, isConnected: true,
      textContent: typeof children[0] === 'string' ? children[0] : '',
      addEventListener(name, handler) { this[name] = handler; },
      setAttribute(name, value) { this.attrs[name] = String(value); },
      replaceChildren(...items) { this.children = items; },
      appendChild(child) { this.children.push(child); },
    };
  }
  const context = vm.createContext({
    main: { translateForkop: value => value, isReadOnlyForkopView: () => false,
      pollLuciTab: (_root, callback) => { watchers.push(callback); void callback(); } },
    baseclass: { extend: value => value },
    form: {},
    ui: { addNotification: (_title, content) => updates.push(content.textContent) },
    E: element,
    fs: {
      exec: (_command, [operation]) => new Promise((resolve, reject) => {
        requests.push({ operation, reject, respond: (data) =>
          resolve({ code: 0, stdout: JSON.stringify({ available: true, ...data }) }) });
      }),
    },
  });
  const module = loadLuciEntry(assetDir, 'tailscale', context);
  module.createTailscaleContent({ option: () => option });
  const root = option.cfgvalue();
  const find = (node, check) => node?.tag && (check(node) ? node :
    node.children.map(child => find(child, check)).find(Boolean));
  const currentState = find(root, node => node.attrs.role === 'status').children[1];
  const disconnect = find(root, node => node.tag === 'button' && node.textContent === 'Disconnect');
  const drain = () => new Promise(resolve => setImmediate(resolve));
  const respond = (operation, state) => {
    const request = requests.shift();
    assert.equal(request?.operation, 'tailscale_native_' + operation);
    request.respond({ state });
  };

  respond('status', 'connected');
  await drain();
  assert.equal(currentState.textContent, 'Router is connected to Tailscale');
  const staleSuccess = watchers[0]();
  const staleError = watchers[0]();
  const action = disconnect.click();
  const pendingSuccess = requests.shift();
  const pendingFailure = requests.shift();
  respond('disconnect', 'disconnected');
  await drain();
  assert.equal(currentState.textContent, 'Tailscale is disconnected');
  assert.equal(requests.length, 1, 'refresh immediately after an action');
  pendingSuccess.respond({ state: 'connected' });
  pendingFailure.reject(new Error('late status failure'));
  await Promise.all([staleSuccess, staleError]);
  assert.equal(currentState.textContent, 'Tailscale is disconnected');
  respond('status', 'disconnected');
  await action;
  assert.equal(currentState.textContent, 'Tailscale is disconnected');
  assert.deepEqual(updates, []);
}

function checkRussianCatalog() {
  const catalog = fs.readFileSync('luci-app-forkop/po/ru/forkop.po', 'utf8');
  const source = fs.readFileSync('fe-app-forkop/locales/forkop.ru.po', 'utf8');
  assert.equal(catalog, source, 'the source and packaged locale catalogs must agree');
  const entries = new Map([...catalog.matchAll(/^msgid (".*")\r?\nmsgstr (".*")$/gm)]
    .map(match => match.slice(1).map(JSON.parse)));
  for (const key of [
    'Route detected BitTorrent directly',
    'Incompatible subscription nodes were skipped',
    'Closed Connections',
    'Failed to select server',
    'Previous page',
    'Next page',
    'Required connection is unavailable',
    'Rejected by the selected core',
    'Settings saved. Refreshing the page…',
    'Kernel module required',
    'Install kernel module',
    'Waiting for the rule to apply',
    'The generated Xrust configuration is invalid. Previous configuration recovery was requested. Correct the settings and apply them again; see the system log for details.',
  ]) {
    assert.ok(entries.get(key), 'Missing Russian translation: ' + key);
  }
}

async function checkBypassLabels(assetDir) {
  let support = 'missing';
  let readOnly = false;
  let option;
  const saved = ['telemt'];
  const services = [
    { name: 'telemt', state: 'pending' },
    { name: 'torrserver', state: 'ready' },
    { name: 'rpcd', state: 'shared' },
  ];
  let rpcCode = 0;
  const status = async () => ({ code: rpcCode, stdout: JSON.stringify({ support, services }) });
  const node = (tag, attrs, content) => ({
    tag, attrs, children: Array.isArray(content) ? content : [],
    textContent: typeof content === 'string' ? content : '',
    addEventListener(_event, listener) { this.click = listener; },
    remove() { this.removed = true; },
    getAttribute(key) { return this.attrs[key]; },
    removeAttribute(key) { delete this.attrs[key]; },
    querySelectorAll(selector) {
      const key = selector.slice(1, -1);
      return this.children.flatMap(child => typeof child === 'string' ? [] :
        [...(key in child.attrs ? [child] : []), ...child.querySelectorAll(selector)]);
    },
  });
  const context = vm.createContext({
    main: { FORKOP_UCI_PACKAGE: 'forkop', translateForkop: text => text,
      DNS_SERVER_OPTIONS: {}, BOOTSTRAP_DNS_SERVER_OPTIONS: {}, getClashUIUrl: () => '',
      isReadOnlyForkopView: () => readOnly, readForkopStatus: status,
      ForkopShellMethods: {
        componentActionStart: async () => ({ success: true, data: { job_id: 'test' } }),
        waitComponentActionJob: async () => ({ success: true, data: { success: true } }),
      },
    },
    form: {}, widgets: {}, fs: { exec: status }, uci: {}, E: node,
    L: { toArray: value => value }, baseclass: { extend: value => value },
  });
  vm.runInContext("String.prototype.format = function (...args) { return this.replace(/%s/g, () => args.shift()); };", context);
  const entry = loadLuciEntry(assetDir, 'settings', context);
  entry.createSettingsContent({
    option(_type, key) {
      const field = {
        map: {}, depends() {}, load: () => saved,
        value(id, label) { this.keylist?.push(id); this.vallist?.push(label); },
        renderWidget() { return node('dropdown', {}, [...this.vallist]); },
      };
      if (key === 'bypass_services') option = field;
      return field;
    },
  });
  assert.equal(await option.load('settings'), saved);
  assert.equal(option.vallist[0].children[1].textContent, ' (Kernel module required)');
  assert.equal(option.vallist[1].children[1].textContent, ' (Kernel module required)');
  assert.equal(option.vallist[2], 'rpcd (No dedicated cgroup)');
  readOnly = true;
  assert.equal(option.renderWidget('settings').tag, 'dropdown');
  readOnly = false;
  const [, notice, install] = option.renderWidget('settings').children;
  assert.equal(notice.attrs.hidden, true);
  assert.equal(install.textContent, 'Install kernel module');
  await install.click();
  assert.equal(install.removed, true);
  assert.equal(option.vallist[0].children[1].textContent, ' (Waiting for the rule to apply)');
  assert.equal(option.vallist[1].children[1].textContent, '');
  support = 'ready';
  assert.equal(await option.load('settings'), saved);
  assert.equal(option.vallist[0], 'telemt (Waiting for the rule to apply)');
  rpcCode = 1;
  await option.load('settings');
  assert.deepEqual([...option.keylist], saved);
  assert.equal(option.renderWidget('settings').children[0].tag, 'dropdown');
  saved.length = 0;
  await option.load('settings');
  assert.equal(option.renderWidget('settings').textContent, 'Unable to read the OpenWrt service list.');
  rpcCode = 0;
  services.length = 0;
  await option.load('settings');
  assert.equal(option.renderWidget('settings').textContent, 'No OpenWrt services available.');
  support = 'missing';
  await option.load('settings');
  const empty = option.renderWidget('settings').children;
  assert.equal(empty[0].textContent, 'No OpenWrt services available.');
  assert.equal(empty[2].textContent, 'Install kernel module');
}

function checkEditorScroll() {
  const source = fs.readFileSync(dir + 'section.js', 'utf8');
  const from = source.indexOf('function syncAnnotatedTextareaOverlay(');
  const to = source.indexOf('function parseCommentAwareListTokens(');
  const handlers = {};
  const overlay = { style: {}, setAttribute() {} };
  const parentNode = { classList: { add() {} }, style: {}, insertBefore() {} };
  const textarea = {
    parentNode, value: 'example.com\n'.repeat(10000),
    scrollTop: 0, scrollLeft: 0,
    addEventListener(event, fn) { handlers[event] = fn; },
  };
  let analysisRuns = 0, styleReads = 0, onResize;
  const context = vm.createContext({
    document: { createElement: () => overlay },
    window: { getComputedStyle: () => { styleReads++; return {}; } },
    ResizeObserver: class {
      constructor(fn) { onResize = fn; }
      observe() {}
    },
    ensureAnnotatedTextareaStyles() {}, escapeHtml: value => value,
  });
  vm.runInContext(source.slice(from, to), context);
  context.attachAnnotatedTextarea(textarea, value => {
    analysisRuns++;
    assert.ok(value.length >= 120000);
    return { annotations: [] };
  });
  for (let i = 1; i <= 80; i++) {
    textarea.scrollTop = i * 100;
    textarea.scrollLeft = i * 2;
    handlers.scroll();
  }
  assert.equal(analysisRuns, 1, 'scroll never reparses the editor');
  assert.equal(styleReads, 1, 'scroll never asks for layout styles');
  assert.equal(overlay.scrollTop, textarea.scrollTop);
  assert.equal(overlay.scrollLeft, textarea.scrollLeft);
  onResize();
  assert.equal(analysisRuns, 1, 'layout-only resize reuses the parsed overlay');
  textarea.value += 'updated.example';
  handlers.input();
  handlers.change();
  assert.equal(analysisRuns, 2, 'input parses once, change reuses the result');
}

(async () => {
  for (const assetDir of [dir, dir.replace('/htdocs/', '/generated/')]) {
    await checkInitialRender(assetDir, { supported: true });
    await checkInitialRender(assetDir, { saved: '0', supported: true });
    await checkInitialRender(assetDir, { saved: '1', supported: false });
    await checkInitialRender(assetDir, { supported: true, readonly: true });
    await checkInitialRender(assetDir, { supported: true, lite: true });
    await checkManualSocks5Connection(assetDir);
    await checkTailscaleStatusOrder(assetDir);
    await checkBypassLabels(assetDir);
  }
  checkDownloadChoices();
  checkEditorScroll();
  checkRussianCatalog();
  console.log('Initial rendering with stalled RPC, SOCKS5 connection URLs, BitTorrent Direct and live download choices: PASS');
})().catch(error => { console.error(error); process.exitCode = 1; });
