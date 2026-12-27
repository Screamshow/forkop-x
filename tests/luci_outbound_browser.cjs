// Run from the Forkop root after building main.js. Supply a local Chromium executable.
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { pathToFileURL } = require('node:url');
const { spawnSync } = require('node:child_process');
const assert = require('node:assert/strict');

const dir = 'luci-app-forkop/htdocs/luci-static/resources/view/forkop/';
const section = fs.readFileSync(dir + 'section.js', 'utf8');
const main = fs.readFileSync(dir + 'main.js', 'utf8');
const source = ['parseOutboundJsonObject', 'outboundJsonDisplayTag',
  'showOutboundJsonSettingsModal', 'validateOutboundJsonItemsBeforeSave']
  .map(name => section.match(new RegExp('function ' + name + '\\([\\s\\S]*?\\n\\}'))[0]).join('\n');

function exercise() {
  const box = document.querySelector('textarea');
  const save = document.querySelector('button');
  const option = {};
  const form = { JSONMap: class { section() { return { option: () => option }; } } };
  function configureTextareaOption() {}
  function renderStackedJsonSettingsModal(_label, map, commit) {
    box.oninput = () => {
      const result = option.validate('settings', box.value);
      box.setCustomValidity(result === true ? '' : result);
    };
    save.onclick = () => {
      if (box.checkValidity()) commit({ outbound_json: box.value });
    };
  }
  const items = [];
  function addDynamicListItem(_widget, value) { items.push(value); }
  eval(sectionCode + '\nshowOutboundJsonSettingsModal("s", "", {}, {}, null, {adding:true});');
  const validate = eval(sectionCode + '\nvalidateOutboundJsonItemsBeforeSave');
  const good = { type: 'vless', tag: 'probe', server: 'localhost', server_port: 443,
    uuid: '00000000-0000-4000-8000-000000000001', xray_domain_strategy: 'ForceIPv4',
    xray_multiplex: { maxInnerConns: 2 }, tls: { enabled: true, curve_preferences: ['X25519'] } };
  for (const patch of [{ xray_domain_strategy: 'invalid' }, { xray_multiplex: { maxInnerConns: -1 } },
    { tls: { enabled: true, curve_preferences: ['p521'] } },
    { transport: { type: 'xhttp', h2_params: { MaxReadFrameSize: 16383 } } },
    { transport: { type: 'xhttp', h2_params: { StrictMaxConcurrentRequests: 'true' } } }, {}]) {
    const valid = Object.keys(patch).length === 0;
    box.focus();
    box.value = JSON.stringify({ ...good, ...patch });
    box.dispatchEvent(new InputEvent('input', { bubbles: true }));
    save.click();
    if (box.validity.valid !== valid || items.length !== Number(valid))
      throw Error(JSON.stringify(patch) + ' ' + box.validationMessage);
  }
  if (items[0] !== JSON.stringify(good) || validate('s', items) !== true ||
      validate('s', items.concat(items)) === true) throw Error('save or duplicate tag');
}

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'forkop-luci-'));
try {
  const file = path.join(tmp, 'index.html');
  fs.writeFileSync(file, '<!doctype html><meta charset="utf-8"><textarea></textarea><button>Save</button><output></output><script>' +
    'const _=s=>s,baseclass={extend:x=>x},uci={},ui={},fs={};try {const main=Function(' +
    JSON.stringify('return function(baseclass,uci,ui,fs,_){\n' + main + '\n}').replaceAll('<', '\\u003c') +
    ')()(baseclass,uci,ui,fs,_);const sectionCode=' + JSON.stringify(source).replaceAll('<', '\\u003c') +
    ';(' + exercise.toString() + ')();document.body.textContent="PASS";}' +
    'catch(e){document.body.textContent=e.stack}</script>');
  for (const size of ['390,844', '1280,800']) {
    const result = spawnSync(process.argv[2], ['--headless', '--disable-background-networking',
      '--no-first-run', '--disable-extensions', '--host-resolver-rules=MAP * ~NOTFOUND',
      '--user-data-dir=' + path.join(tmp, size), '--window-size=' + size,
      '--dump-dom', pathToFileURL(file).href], { encoding: 'utf8', timeout: 30000 });
    assert.equal(result.status, 0, String(result.error || result.stderr).slice(-600));
    assert.ok(result.stdout.includes('<body>PASS</body>'), result.stdout.slice(0, 550));
    console.log('PASS modal validation, correction, save and duplicate tag', size);
  }
} finally {
  fs.rmSync(tmp, { recursive: true, force: true, maxRetries: 5 });
}
