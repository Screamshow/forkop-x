// ucode -L forkop/files/usr/lib scripts/tests/subscription_nested_headers.uc
let parser = require("subscription.parser");
function feed(field, root, nested) {
    let node = {
        type: "vless", tag: "ws", server: "host.invalid", server_port: 443,
        uuid: "00000000-0000-4000-8000-000000000001",
        transport: {type:"ws", path:"/", headers:{"X-Other":"unchanged"}}
    };
    node[field] = root;
    node.transport.headers[field] = nested;
    return {outbounds:[node]};
}
for (let key in ["share_link", "__forkop_filter_names", "__forkop_repaired_transport"]) {
    let old = feed(key, "old", "first");
    assert(parser.runtime_outbounds_values_equal(old, feed(key, "new", "first")), key + " root");
    assert(!parser.runtime_outbounds_values_equal(old, feed(key, "old", "second")), key + " header");
    let changed = feed(key, "old", "first");
    changed.outbounds[0].transport.headers["X-Other"] = "changed";
    assert(!parser.runtime_outbounds_values_equal(old, changed), "ordinary header");
}
print("PASS subscription annotations ignored only at outbound root\n");
