const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
for (const tree of ["htdocs", "generated"]) {
  const source = fs.readFileSync(path.join(__dirname,
    "../luci-app-forkop", tree, "luci-static/resources/view/forkop/section.js"), "utf8");
  const start = source.lastIndexOf("section.taboption(", source.indexOf('"dns_server"'));
  const end = source.lastIndexOf("section.taboption(", source.indexOf('"dns_detour_enabled"', start));
  assert(start > 0 && end > start);
  const options = {};
  const section = {
    taboption(_, type, name) {
      return options[name] = { type, section: this, depends() {}, value() {},
        checkDepends() { return this.section.action === "dns"; } };
    },
  };
  new Function("section", "form", "main", "L", "_",
    "let o = " + source.slice(start, end) + "null;")(
    section, { DynamicList: "list" }, { DNS_SERVER_OPTIONS: {"1.1.1.1":"Cloudflare"},
      validateDNS: v => ({ valid: v === "1.1.1.1" }) },
    { toArray: v => [].concat(v ?? []) }, text => text);
  let live = null;
  const modal = { action: "dns", getOption: name => name === "dns_server" && servers };
  const servers = { ...options.dns_server, section: modal,
    formvalue: () => live, cfgvalue: () => "1.1.1.1" };
  const mode = { ...options.dns_query_mode, section: modal };
  assert.equal(servers.type, "list");
  assert.equal(mode.default, "parallel");
  assert.equal(mode.checkDepends("test"), false);
  live = [];
  assert.notEqual(servers.validate("test", ""), true);
  live = ["1.1.1.1", "9.9.9.9"];
  assert.equal(servers.validate("test", ""), true);
  assert.notEqual(servers.validate("test", "bad"), true);
  assert.equal(mode.checkDepends("test"), true);
  modal.action = "bypass";
  assert.equal(mode.checkDepends("test"), false);
  modal.action = "dns";
  live.pop();
  assert.equal(mode.checkDepends("test"), false);
}
console.log("DNS section UI checks passed");
