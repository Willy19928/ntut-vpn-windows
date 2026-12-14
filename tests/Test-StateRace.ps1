#Requires -Version 5.1
<#
Regression test for the restart race fixed in 1.2.6: when OpenConnect restarts,
the previous session's state files may be held open or left behind. The hook must
not abort, and leftover markers from another session must never be trusted.
Runs the real hook.js, route-worker.js and supervisor.cs with a dummy route script.
It does not connect, elevate, or change any network settings.
#>
$ErrorActionPreference = 'Stop'
$src = Join-Path (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)) 'src'
$work = Join-Path ([IO.Path]::GetTempPath()) ('NTUT-VPN-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work
$cscript = Join-Path $env:SystemRoot 'System32\cscript.exe'
$failed = 0
function Check([string]$name, [bool]$ok) {
    if ($ok) { Write-Host "PASS  $name" } else { Write-Host "FAIL  $name"; $script:failed++ }
}
function Start-Script([string]$file, [string]$reason, [string]$token, [string]$state, [string]$route) {
    $info = New-Object Diagnostics.ProcessStartInfo($cscript, "//Nologo //E:JScript `"$file`"")
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $info.EnvironmentVariables['reason'] = $reason
    $info.EnvironmentVariables['NTUT_EVENT_TOKEN'] = $token
    $info.EnvironmentVariables['NTUT_STATE_FILE'] = $state
    $info.EnvironmentVariables['NTUT_ROUTE_WORKER'] = Join-Path $src 'route-worker.js'
    $info.EnvironmentVariables['NTUT_ROUTE_SCRIPT'] = $route
    [Diagnostics.Process]::Start($info)
}
function New-Token { [guid]::NewGuid().ToString('N') }
$suffixes = @('.hook', '.started', '.cancel', '.ready', '.cleanup', '.recovering', '.error', '.command')
try {
    Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $src 'supervisor.cs')))
    # Kinds of this session's complete events in a log, as the supervisor reads them.
    function Get-Kinds([string]$path, [string]$token) { (@([NtutVpn.Supervisor]::ReadEvents($path, $token) | ForEach-Object { $_[1] })) -join ',' }
    function Get-Detail([string]$path, [string]$token, [string]$kind) {
        foreach ($e in [NtutVpn.Supervisor]::ReadEvents($path, $token)) { if ($e[1] -eq $kind) { return [NtutVpn.Supervisor]::EventDetail($e) } }
    }
    $state = Join-Path $work 'state.txt'
    $route = Join-Path $work 'route-ok.js'
    [IO.File]::WriteAllText($route, 'WScript.Quit(0);')
    $old = New-Token; $new = New-Token

    # 1. The 1.2.5 failure: the state file is held open (as the old supervisor's
    #    poll did) for longer than the hook's retries while pre-init runs.
    [IO.File]::WriteAllText($state, "${old}:disconnected:0:0")
    foreach ($s in $suffixes) { [IO.File]::WriteAllText($state + $s, $old) }
    $held = New-Object IO.FileStream($state, 'Open', 'Read', 'Read')
    try {
        $p = Start-Script (Join-Path $src 'hook.js') 'pre-init' $new $state $route
        $p.WaitForExit(); $code = $p.ExitCode
    } finally { $held.Dispose() }
    Check 'pre-init finishes even when the state file is locked' ($code -eq 0)
    Check 'pre-init still removes the other leftover files' (@($suffixes | Where-Object { Test-Path ($state + $_) }).Count -eq 0)

    # 2. A leftover cancel marker from another session must not skip setup.
    [IO.File]::WriteAllText($state + '.cancel', $old)
    $p = Start-Script (Join-Path $src 'route-worker.js') 'connect' $new $state $route
    $p.WaitForExit()
    Check 'stale cancel marker is ignored; setup runs' ((Get-Kinds $state $new) -eq 'configuring,connected')
    # 1.2.9: the old line test 1 could not delete has no newline; ours must not join it.
    Check 'events start a new line after a leftover partial line; no .ready marker' (
        [IO.File]::ReadAllText($state).StartsWith("${old}:disconnected:0:0`n${new}:configuring:") -and !(Test-Path ($state + '.ready')))

    # 3. This session's own cancel marker still cancels setup.
    [IO.File]::WriteAllText($state + '.cancel', $new)
    $p = Start-Script (Join-Path $src 'route-worker.js') 'connect' $new $state $route
    $p.WaitForExit()
    Check 'own cancel marker still cancels setup' ((Get-Kinds $state $new) -eq 'configuring,connected,cancelled')

    # 4. Disconnect writes a token-tagged cleanup marker.
    $p = Start-Script (Join-Path $src 'route-worker.js') 'disconnect' $new $state $route
    $p.WaitForExit()
    Check 'cleanup marker carries this session token' ([IO.File]::ReadAllText($state + '.cleanup') -eq "${new}:0")

    # 5. Supervisor reads never block deletion, and it clears leftovers itself.
    [IO.File]::AppendAllText($state, "`n${new}:connected:9:")
    Check 'supervisor reads only complete lines of this session' ((Get-Kinds $state $new) -eq 'configuring,connected,cancelled,disconnecting,disconnected')
    Check 'supervisor read of a missing file is empty' (([NtutVpn.Supervisor]::ReadShared($state + '.missing') -eq '') -and
        ([NtutVpn.Supervisor]::ReadEvents($state + '.missing', $new).Count -eq 0))
    $shared = New-Object IO.FileStream($state, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $p = Start-Script (Join-Path $src 'hook.js') 'pre-init' (New-Token) $state $route
        $p.WaitForExit(); $code = $p.ExitCode
    } finally { $shared.Dispose() }
    Check 'hook can delete the state file while the supervisor reads it' (($code -eq 0) -and !(Test-Path $state))
    foreach ($s in @('') + $suffixes) { [IO.File]::WriteAllText($state + $s, $old) }
    [NtutVpn.Supervisor]::ClearSessionFiles($state)
    Check 'supervisor clears leftover session files' (@(@('') + $suffixes | Where-Object { Test-Path ($state + $_) }).Count -eq 0)

    # 6. 1.2.9: hook.js keeps its own log, so a reconnect is never overwritten by the worker.
    $hookState = Join-Path $work 'hook-state.txt'
    foreach ($reason in 'attempt-reconnect', 'reconnect') {
        $p = Start-Script (Join-Path $src 'hook.js') $reason $new $hookState $route
        $p.WaitForExit()
    }
    Check 'hook appends recovering and reconnected to its own log, with no marker files' (
        (Get-Kinds ($hookState + '.hook') $new) -eq 'recovering,reconnected' -and !(Test-Path $hookState) -and !(Test-Path ($hookState + '.recovering')))

    # A locked 1.2.8 state file (UTF-16 with BOM) must not hide the new ASCII lines.
    $wideState = Join-Path $work 'wide-state.txt'
    [IO.File]::WriteAllText($wideState, "${old}:connected:1:", [Text.Encoding]::Unicode)
    $p = Start-Script (Join-Path $src 'route-worker.js') 'connect' $new $wideState $route
    $p.WaitForExit()
    Check 'events appended to a 1.2.8 UTF-16 leftover are still read' ((Get-Kinds $wideState $new) -eq 'configuring,connected')

    # Multi-line, non-ASCII error details stay on one line; a lone surrogate cannot break it.
    $failRoute = Join-Path $work 'route-fail.js'
    [IO.File]::WriteAllText($failRoute, @'
var env = new ActiveXObject("WScript.Shell").Environment("Process");
if (env("reason") != "connect") WScript.Quit(0);
var text = "\u547d\u4ee4\u5931\u6557";
if (env("FAKE_ERROR") == "cut") { while (text.length < 2399) text += "a"; text += "\ud83d\ude00"; }
else text = "x\ud800y" + text;
var f = new ActiveXObject("Scripting.FileSystemObject").CreateTextFile(env("NTUT_STATE_FILE") + ".error", true, true);
f.Write(text); f.Close();
WScript.Quit(1);
'@)
    $cutState = Join-Path $work 'cut-state.txt'
    $env:FAKE_ERROR = 'cut'
    $p = Start-Script (Join-Path $src 'route-worker.js') 'connect' $new $cutState $failRoute
    $p.WaitForExit()
    $detail = Get-Detail $cutState $new 'setup-error'
    Check 'setup error detail keeps text and line breaks, without half a surrogate pair' (
        $detail -and $detail.StartsWith("route exit=1; cleanup exit=0`r`n" + [char]0x547d) -and $detail.EndsWith('aaaa') -and $detail.IndexOf('?') -lt 0)
    $loneState = Join-Path $work 'lone-state.txt'
    $env:FAKE_ERROR = 'lone'
    $p = Start-Script (Join-Path $src 'route-worker.js') 'connect' $new $loneState $failRoute
    $p.WaitForExit()
    Check 'a detail encodeURIComponent rejects falls back to "?" for non-ASCII' ((Get-Detail $loneState $new 'setup-error') -match "`r`nx\?y\?{4}$")

    # 1.2.11: an empty .error file (cut off before its first write) is not an error.
    $emptyRoute = Join-Path $work 'route-empty-error.js'
    [IO.File]::WriteAllText($emptyRoute, @'
var env = new ActiveXObject("WScript.Shell").Environment("Process");
if (env("reason") != "connect") WScript.Quit(0);
new ActiveXObject("Scripting.FileSystemObject").CreateTextFile(env("NTUT_STATE_FILE") + ".error", true, false).Close();
WScript.Quit(1);
'@)
    $emptyState = Join-Path $work 'empty-state.txt'
    $p = Start-Script (Join-Path $src 'route-worker.js') 'connect' $new $emptyState $emptyRoute
    $p.WaitForExit()
    Check 'an empty error file still gives a setup error, a cleanup run and the .cleanup marker' (
        ((Get-Detail $emptyState $new 'setup-error') -eq "route exit=1; cleanup exit=0`r`n") -and
        ((Get-Content -LiteralPath ($emptyState + '.cleanup') -Raw -ErrorAction SilentlyContinue) -eq "${new}:0"))
} finally {
    Remove-Item Env:\FAKE_ERROR -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) { Write-Host "$failed check(s) failed."; exit 1 }
Write-Host 'All state race checks passed.'
