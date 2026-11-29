#!/usr/bin/env ucode

let constants = require("core.constants");
let lib = getenv("FORKOP_LIB") || "/usr/lib/forkop";
function quote(value) { return "'" + replace(value, /'/g, "'\\''") + "'"; }
let packages = [ constants.FORKOP_I18N_PACKAGE, constants.FORKOP_LUCI_PACKAGE, constants.FORKOP_PACKAGE ];
if (constants.FORKOP_LITE)
    push(packages, constants.XRUST_PACKAGE);
let status = system("FORKOP_UNINSTALL_EDITION=" + quote(constants.FORKOP_EDITION) +
    " FORKOP_UNINSTALL_PACKAGES=" + quote(join(" ", packages)) +
    " sh " + quote(lib + "/full-uninstall.sh") + " start");
exit(status > 255 ? int(status / 256) : status);
