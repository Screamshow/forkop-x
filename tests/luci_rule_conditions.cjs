const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');

const source = fs.readFileSync(path.join(__dirname,
  '../luci-app-forkop/htdocs/luci-static/resources/view/forkop/section.js'), 'utf8');
function part(first, last) {
  const start = source.indexOf(first);
  const end = source.indexOf(last, start);
  assert.ok(start >= 0 && end > start, first);
  return source.slice(start, end);
}
const saved = {};
const fields = {};
const context = vm.createContext({
  _: x => x, UCI_PACKAGE: 'forkop', RULE_SET_ITEM_SETTINGS_KEY: 'rule_set_settings',
  ROUTING_ACTIONS: ['connection', 'bypass'],
  main: { SECONDARY_RULESET_OPTIONS: { test: 'Test' }, DOMAIN_LIST_OPTIONS: {},
    validateDomain: value => ({ valid: value === 'example.org' }) },
  section: { taboption(_tab, _type, key) {
    return fields[key] = { actions: [], depends(_name, action) { this.actions.push(action); } };
  } },
  form: {}, RulesetMultiValue: {}, SettingsDynamicList: {}, showRuleSetSettingsModal() {},
  uci: { unset(_pkg, _id, key) { delete saved[key]; } },
  getConfigListValues: (_id, key) => saved[key] || [],
  writeListOption(_id, key, values) { saved[key] = Array.from(values); },
  uniqueDynamicListItems: items => [...new Set(items)],
  normalizeDynamicListItems: items => items,
  analyzeTextListValue: (text, check) => check(text),
});
vm.runInContext([
  part('function dependsOnRoutingAction(', 'const ANNOTATED_TEXTAREA_STYLE_ID'),
  part('function isBuiltinRulesetValue(', 'function normalizeReferenceForExtensionCheck('),
  part('function getRulesetReferences(', 'function configureConnectionUrl('),
  part('const secondaryRulesetOption =', 'const domainIpListsOption ='),
  part('function analyzeDomainSuffixText(', 'function domainValuesWithPrefix('),
  part('function isXrustDuration(', 'function parseSubscriptionUrlEntry('),
  'const o = {};',
  part('o.default = "2s";', 'o = itemSection.option('),
  'this.checkTimeout = o.validate;',
].join('\n'), context);
const rules = [];
context.dependsOnRuleConditions({ depends: rule => rules.push(rule) });
assert.ok(rules.some(r => r.action === 'connection' && r.secondary_rule_sets?.test('test')));
assert.ok(!rules.some(r => r.action === 'dns' && r.secondary_rule_sets));
assert.deepEqual(fields.secondary_rule_sets.actions, ['connection', 'bypass']);
assert.equal(fields.secondary_rule_sets.retain, true);
fields.secondary_rule_sets.write('section', ['test']);
fields.rule_set.remove('section');
assert.deepEqual(context.getSecondaryRulesetReferences('section'), ['test']);
assert.deepEqual(fields._dns_rule_set.load('section'), []);
assert.ok(saved.rule_set_with_subnets, 'opening without saving must preserve routing settings');
assert.equal(fields._dns_rule_set.forcewrite, true);
fields._dns_rule_set.write('section', ['custom.srs']);
assert.deepEqual(saved.rule_set, ['custom.srs']);
assert.ok(!saved.rule_set_with_subnets);
fields.secondary_rule_sets.write('section', ['test']);
fields._dns_rule_set.remove('section');
assert.ok(!saved.rule_set_with_subnets);
assert.equal(context.analyzeDomainSuffixText('FULL:example.org').valid, true);
assert.equal(context.checkTimeout(null, '1m5s535ms'), true);
assert.notEqual(context.checkTimeout(null, '65.536s'), true);
assert.notEqual(context.checkTimeout(null, '0s'), true);
