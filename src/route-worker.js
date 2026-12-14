// Serialize routing work outside OpenConnect's 10-second callback deadline.
var shell = new ActiveXObject("WScript.Shell"), env = shell.Environment("Process");
var fso = new ActiveXObject("Scripting.FileSystemObject");
var token = env("NTUT_EVENT_TOKEN"), state = env("NTUT_STATE_FILE");
var route = env("NTUT_ROUTE_SCRIPT"), reason = env("reason"), lock = state + ".lock";
if (!/^[a-f0-9]{32}$/.test(token) || !state || !route || /["\r\n]/.test(route)) WScript.Quit(2);
// State files can be briefly open in another process, so file operations retry.
function retry(action) {
    for (var i = 0; ; i++) {
        try { action(); return; }
        catch (e) { if (i >= 50) throw e; WScript.Sleep(100); }
    }
}
function writeText(path, value) { retry(function () { var f = fso.CreateTextFile(path, true, false); f.Write(value); f.Close(); }); }
// Marker files start with the session token; a leftover from an earlier session is ignored.
function owned(path) {
    try {
        if (!fso.FileExists(path)) return false;
        var f = fso.OpenTextFile(path, 1, false, 0), value = f.AtEndOfStream ? "" : f.ReadAll(); f.Close();
        return value.indexOf(token) == 0;
    } catch (e) { return false; }
}
// This worker is the only writer of state.txt (hook.js writes state.txt.hook), so no
// event overwrites another. One ASCII line per event, framed by newlines so it never
// joins a partial line left by an earlier session. The detail is percent-encoded to
// stay on that line; a lone surrogate makes encodeURIComponent throw, so non-ASCII
// text then falls back to "?".
function report(value, detail) {
    var text = String(detail || ""), encoded;
    try { encoded = encodeURIComponent(text); }
    catch (e) { encoded = encodeURIComponent(text.replace(/[^\x00-\x7f]/g, "?")); }
    var line = token + ":" + value + ":" + new Date().getTime() + ":" + encoded;
    retry(function () { var f = fso.OpenTextFile(state, 8, true, 0); f.Write("\n" + line + "\n"); f.Close(); });
}
var cscript = shell.ExpandEnvironmentStrings("%SystemRoot%\\System32\\cscript.exe");
var command = '"' + cscript + '" //Nologo //E:JScript "' + route + '"';
var acquired = false, start = new Date().getTime(), result = 1;
// The supervisor ends this process tree as soon as it sees .cleanup, so .cleanup is
// always written last: after the final report and after the lock is released.
function releaseLock() {
    if (!acquired) return;
    acquired = false;
    try { if (fso.FolderExists(lock)) fso.DeleteFolder(lock, false); } catch (e) { }
}
try {
    while (!acquired && new Date().getTime() - start < 120000) {
        try { fso.CreateFolder(lock); acquired = true; }
        catch (e) { WScript.Sleep(100); }
    }
    if (!acquired) throw new Error("Route worker lock timed out.");
    if (reason == "connect" && owned(state + ".cancel")) {
        report("cancelled"); result = 0;
    } else {
        report(reason == "disconnect" ? "disconnecting" : "configuring");
        result = shell.Run(command, 0, true);
        if (reason == "disconnect") {
            report("disconnected", String(result));
            releaseLock();
            writeText(state + ".cleanup", token + ":" + result);
        } else if (result == 0 && !owned(state + ".cancel")) {
            // Routes are in place; whether OpenConnect is reconnecting comes from hook.js.
            report("connected");
        } else if (owned(state + ".cancel")) {
            report("cancelled");
        } else {
            var errorDetail = "";
            if (fso.FileExists(state + ".error")) {
                var errorFile = fso.OpenTextFile(state + ".error", 1, false, -1);
                // An empty file (cut off before its first write) cannot be ReadAll'd.
                errorDetail = errorFile.AtEndOfStream ? "" : errorFile.ReadAll().substring(0, 2400); errorFile.Close();
                // Do not keep half of a surrogate pair cut by the length limit.
                if (/[\ud800-\udbff]$/.test(errorDetail)) errorDetail = errorDetail.substring(0, errorDetail.length - 1);
            }
            env("reason") = "disconnect";
            var cleanupResult = shell.Run(command, 0, true);
            report("setup-error", "route exit=" + result + "; cleanup exit=" + cleanupResult + "\r\n" + errorDetail);
            releaseLock();
            writeText(state + ".cleanup", token + ":" + cleanupResult);
        }
    }
} catch (error) {
    try { report("setup-error", error.message || String(error)); } catch (ignored) { }
    result = 1;
} finally {
    releaseLock();
}
WScript.Quit(result);
