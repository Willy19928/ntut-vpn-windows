// Local changes: validate an existing route before accepting a failed duplicate add,
// keep only the first routing error in private, temporary diagnostic state, use the
// lowest-metric default gateway, and remove an earlier route to the VPN gateway first.
function ntutMatchingRoute(cmd, table, tunnelIP, tunnelIndex) {
    var add = /^route\s+add\s+(\d+\.\d+\.\d+\.\d+)\s+mask\s+(\d+\.\d+\.\d+\.\d+)\s+(\d+\.\d+\.\d+\.\d+)(.*)$/i.exec(cmd);
    if (!add || /\smetric\s/i.test(add[4])) return false;
    var wantedIf = /\sif\s+(\d+)(?:\s|$)/i.exec(add[4]);
    if (wantedIf && wantedIf[1] != tunnelIndex) return false;
    var rows = table.split(/\r?\n/);
    for (var i = 0; i < rows.length; i++) {
        var row = /^\s*(\d+\.\d+\.\d+\.\d+)\s+(\d+\.\d+\.\d+\.\d+)\s+(.+?)\s+(\d+\.\d+\.\d+\.\d+)\s+(\d+)\s*$/.exec(rows[i]);
        if (!row || row[1] != add[1] || row[2] != add[2]) continue;
        if (wantedIf && row[4] != tunnelIP) continue;
        if (row[3] == add[3]) return true;
        if (add[3] == row[4] && !/^\d+\.\d+\.\d+\.\d+$/.test(row[3])) return true;
    }
    return false;
}
function ntutTemporaryDiagnostic(suffix, value, firstOnly) {
    var state = env("NTUT_STATE_FILE");
    if (!state) return;
    try {
        var fso = new ActiveXObject("Scripting.FileSystemObject");
        var path = state + suffix;
        if (firstOnly && fso.FileExists(path)) return;
        var file = fso.CreateTextFile(path, true, true);
        file.Write(value); file.Close();
    } catch (ignored) { }
}
function ntutExistingRouteMatches(cmd) {
    if (!/^route\s+add\s/i.test(cmd)) return false;
    try {
        var dest = /^route\s+add\s+(\d+\.\d+\.\d+\.\d+)\s/i.exec(cmd);
        var query = ws.Exec(comspec + ' /C "route print -4 ' + (dest ? dest[1] : '') + '" 2>&1');
        query.StdIn.Close();
        var table = query.StdOut.ReadAll();
        if (query.ExitCode != 0) return false;
        return ntutMatchingRoute(cmd, table, env("INTERNAL_IP4_ADDRESS"), env("TUNIDX"));
    } catch (ignored) { return false; }
}
// Default gateways are chosen by row shape, never by words (route and netsh output is
// localized), and by lowest metric as Windows does, not by the first row listed.
// IPv4 rows of "route print -4 0.0.0.0" Active Routes with an IPv4 gateway (On-link rows
// are skipped). A 0.0.0.0/1 row covers only 0-127.x, so it wins only for such a gateway.
function ntutDefaultGateway4(table, vpngw) {
    var rows = table.split(/\r?\n/), parsed = false, full = null, half = null;
    for (var i = 0; i < rows.length; i++) {
        var row = /^\s*(\d+\.\d+\.\d+\.\d+)\s+(\d+\.\d+\.\d+\.\d+)\s+(.+?)\s+(\d+\.\d+\.\d+\.\d+)\s+(\d+)\s*$/.exec(rows[i]);
        if (!row) {
            if (parsed && /^=+\s*$/.test(rows[i])) break; // end of Active Routes
            continue;
        }
        parsed = true;
        if (row[1] != "0.0.0.0" || !/^\d+\.\d+\.\d+\.\d+$/.test(row[3])) continue;
        var found = { gateway: row[3], metric: parseInt(row[5], 10) };
        if (row[2] == "0.0.0.0" && (!full || found.metric < full.metric)) full = found;
        if (row[2] == "128.0.0.0" && (!half || found.metric < half.metric)) half = found;
    }
    // An IPv6 VPN gateway is not in either IPv4 half; the full default route serves it.
    if (half && /^\d+\.\d+\.\d+\.\d+$/.test(vpngw) && parseInt(vpngw.split(".")[0], 10) < 128) return half.gateway;
    if (full) return full.gateway;
    if (!parsed && table.match(/0\.0\.0\.0 *(0|128)\.0\.0\.0 *([0-9\.]*)/)) return RegExp.$2;
    return "";
}
// Routes to an IPv6 prefix in "netsh interface ipv6 show route", lowest metric first, as
// the "<Idx> <Gateway>" netsh add/delete route takes. Rows ending in an interface name
// (on-link) are skipped by requiring an address there.
function ntutRoutes6(table, prefix) {
    var rows = table.split(/\r?\n/), found = [];
    for (var i = 0; i < rows.length; i++) {
        var row = /(\d+)\s+(\S+)\s+(\d+)\s+([0-9a-fA-F.%]*:[0-9a-fA-F:.%]*)\s*$/.exec(rows[i]);
        if (!row || row[2].toLowerCase() != prefix.toLowerCase()) continue;
        var route = { gateway: row[3] + " " + row[4], metric: parseInt(row[1], 10) }, at = found.length;
        while (at > 0 && found[at - 1].metric > route.metric) at--;
        found.splice(at, 0, route);
    }
    for (var j = 0; j < found.length; j++) found[j] = found[j].gateway;
    return found;
}
function ntutDefaultGateway6(table) {
    var found = ntutRoutes6(table, "::/0");
    if (found.length) return found[0];
    if (!/\d+\s+\S+\/\d+\s+\d+\s/.test(table) && table.match(/::\/0 *([0-9]+ *[0-9a-f:]+)/)) return RegExp.$1;
    return "";
}
// Waits like run() but ignores the exit code and records nothing: removing a route
// that may not exist.
function ntutRunIgnoringExit(cmd) {
    try {
        var oExec = ws.Exec(comspec + " /C \"" + cmd + "\" > NUL 2>&1");
        oExec.StdIn.Close();
        while (oExec.Status == 0) WScript.Sleep(20);
    } catch (ignored) { }
}
