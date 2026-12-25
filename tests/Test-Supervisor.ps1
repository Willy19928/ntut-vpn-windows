#Requires -Version 5.1
<#
Regression tests for 1.2.7 to 1.2.12: reconnect policy, OpenConnect arguments, state
reporting, forced restarts (reconnect limit, failed Wintun adapter), the adapter-failure
and unreachable-server limits, the console input flush before the error pause, the redacted diagnostic log, and
the cleanup of the TCP/IP keys and NetworkList profiles left by earlier adapters.
OpenConnect is replaced by a small fake program; nothing connects, elevates, or
changes network settings. Registry checks use a scratch tree under HKCU, never HKLM.
Everything is created in a temporary folder or that scratch tree and removed.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$src = Join-Path $root 'src'
$work = Join-Path ([IO.Path]::GetTempPath()) ('NTUT-VPN-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work
$failed = 0
function Check([string]$name, [bool]$ok) {
    if ($ok) { Write-Host "PASS  $name" } else { Write-Host "FAIL  $name"; $script:failed++ }
}
$fakeOpenConnect = @'
using System; using System.IO; using System.Threading;
static class FakeOpenConnect {
    static string state, token;
    // Events are appended as route-worker.js (state.txt) and hook.js (state.txt.hook) do.
    static void Report(string file, string kind) {
        long now = (DateTime.UtcNow.Ticks - 621355968000000000L) / 10000;
        File.AppendAllText(file, "\n" + token + ":" + kind + ":" + now + ":\n");
    }
    static void Route(string kind) { Report(state, kind); }
    static void Hook(string kind) { Report(state + ".hook", kind); }
    static int Main() {
        Console.In.ReadLine(); // The password line; discarded, never printed.
        string plan = Environment.GetEnvironmentVariable("FAKE_PLAN");
        string counter = plan + ".count";
        int n = File.Exists(counter) ? int.Parse(File.ReadAllText(counter)) : 0;
        File.WriteAllText(counter, (n + 1).ToString());
        string[] steps = File.ReadAllLines(plan);
        if (n >= steps.Length) return 99;
        string[] f = steps[n].Split(new char[] { '|' }, 4);
        state = Environment.GetEnvironmentVariable("NTUT_STATE_FILE");
        token = Environment.GetEnvironmentVariable("NTUT_EVENT_TOKEN");
        // connect|ms|exit: connects, stays up ms, exits.
        if (f[0] == "connect") {
            Route("connected");
            Thread.Sleep(int.Parse(f[1]));
            return int.Parse(f[2]);
        }
        // connectfail|ms|exit|line~line: connects, then the server ends the session.
        if (f[0] == "connectfail") {
            Route("connected");
            Thread.Sleep(int.Parse(f[1]));
            foreach (string line in f[3].Split('~')) Console.Error.WriteLine(line);
            return int.Parse(f[2]);
        }
        // startedfail|exit|line~line: dropped while routes are still being configured.
        if (f[0] == "startedfail") {
            File.WriteAllText(state + ".started", token);
            Hook("configuring");
            Thread.Sleep(300);
            foreach (string line in f[2].Split('~')) Console.Error.WriteLine(line);
            File.WriteAllText(state + ".cleanup", token + ":0");
            return int.Parse(f[1]);
        }
        // phases|ms|exit: the reports of hook.js and route-worker.js through a whole session.
        if (f[0] == "phases") {
            File.WriteAllText(state + ".started", token);
            Hook("configuring");
            Thread.Sleep(400);
            Route("configuring");
            Thread.Sleep(400);
            Route("connected");
            Thread.Sleep(int.Parse(f[1]));
            Hook("disconnecting");
            Thread.Sleep(400);
            Route("disconnecting");
            Thread.Sleep(1000);
            Route("disconnected");
            File.WriteAllText(state + ".cleanup", token + ":0");
            return int.Parse(f[2]);
        }
        // script|op;op;...|exit: R:kind route-worker event, H:kind hook event,
        // W:ms wait, L:text OpenConnect output line, S: write the .started marker.
        if (f[0] == "script") {
            foreach (string op in f[1].Split(';')) {
                string arg = op.Substring(2);
                if (op[0] == 'R') Route(arg);
                else if (op[0] == 'H') Hook(arg);
                else if (op[0] == 'W') Thread.Sleep(int.Parse(arg));
                else if (op[0] == 'L') Console.Error.WriteLine(arg);
                else if (op[0] == 'S') File.WriteAllText(state + ".started", token);
            }
            return int.Parse(f[2]);
        }
        // fail|exit|line~line: fails before connecting.
        foreach (string line in f[2].Split('~')) Console.Error.WriteLine(line);
        return int.Parse(f[1]);
    }
}
'@
try {
    Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $src 'supervisor.cs')))
    $fake = Join-Path $work 'openconnect.exe'
    Add-Type -TypeDefinition $fakeOpenConnect -OutputAssembly $fake -OutputType ConsoleApplication
    # Writes .cleanup for the session that writes .started, a given time later, as
    # route-worker.js does after OpenConnect has already exited.
    Add-Type -TypeDefinition @'
using System; using System.IO; using System.Threading;
public static class CleanupLater {
    public static void Start(string state, int ms) {
        var thread = new Thread(() => {
            for (int i = 0; i < 600; i++) {
                try {
                    string token = File.Exists(state + ".started") ? File.ReadAllText(state + ".started") : "";
                    if (token.Length == 32) { Thread.Sleep(ms); File.WriteAllText(state + ".cleanup", token + ":0"); return; }
                } catch (IOException) { }
                Thread.Sleep(50);
            }
        });
        thread.IsBackground = true; thread.Start();
    }
}
'@
    [NtutVpn.Supervisor]::StableSeconds = 1
    [NtutVpn.Supervisor]::RetryDelays = [int[]]@(0, 0, 0, 0)
    [NtutVpn.Supervisor]::RecoveringLimitSeconds = 2
    $password = New-Object Security.SecureString
    foreach ($c in 'Test-Only-Secret-1'.ToCharArray()) { $password.AppendChar($c) }
    $logDir = Join-Path $work 'logs'
    $null = New-Item -ItemType Directory -Path $logDir

    function Invoke-Plan([string]$name, [string[]]$steps) {
        $plan = Join-Path $work "$name.plan"
        [IO.File]::WriteAllLines($plan, $steps)
        $env:FAKE_PLAN = $plan
        $state = Join-Path $work "$name-state.txt"
        $code = [NtutVpn.Supervisor]::Run($fake, (Join-Path $work 'hook.js'), (Join-Path $work 'route.js'), $state, 'test.user', $password, $false)
        $runs = [int][IO.File]::ReadAllText($plan + '.count')
        return @($code, $runs)
    }

    # 1. Reconnect policy.
    $r = Invoke-Plan 'first-fail' @('fail|1|Failed to open HTTPS connection to vpn.ntut.edu.tw')
    Check 'first connection failure stops at once (no retry)' (($r[0] -eq 1) -and ($r[1] -eq 1))

    [NtutVpn.DiagnosticLog]::Open($logDir, 'test.user')
    $r = Invoke-Plan 'transient' @(
        'connect|2500|0',
        'fail|1|Failed to complete authentication authcookie=0123456789abcdef0123456789abcdef user=test.user',
        'connect|2500|0',
        'fail|1|Invalid username or password')
    [NtutVpn.DiagnosticLog]::Close()
    Check 'after a connection, a transient failure is retried' ($r[1] -ge 3)
    Check 'a later credential rejection stops without another retry' (($r[0] -eq 1) -and ($r[1] -eq 4))

    $r = Invoke-Plan 'cert' @('connect|2500|0', 'fail|1|Server certificate verify failed: signer not found', 'connect|2500|0')
    Check 'a certificate failure stops even after a connection' (($r[0] -eq 1) -and ($r[1] -eq 2))

    $steps = @('connect|2500|0') + @(1..6 | ForEach-Object { 'fail|1|Failed to create Wintun adapter' })
    $r = Invoke-Plan 'limit' $steps
    Check 'transient failures stop after 5 consecutive attempts' (($r[0] -eq 1) -and ($r[1] -eq 6))

    $r = Invoke-Plan 'unstable' @('connect|200|0', 'connect|200|0', 'fail|1|Invalid username or password')
    Check 'a session shorter than the stability time counts as a failure and retries' ($r[1] -eq 3)

    # 1.2.8: after the connect hook the password was accepted, so the cookie-expiry
    # output (logout.esp answers "Invalid user name") must not stop retries.
    $cookieExpiry = 'Invalid authentication cookie~Cookie is no longer valid, ending session~POST https://vpn.ntut.edu.tw/ssl-vpn/logout.esp~Invalid user name~Logout failed.~Cookie was rejected by server; exiting.'
    $r = Invoke-Plan 'cookie' @("connectfail|300|2|$cookieExpiry", 'fail|1|Invalid username or password')
    Check 'cookie expiry soon after connecting is retried, not treated as a wrong password' (($r[0] -eq 1) -and ($r[1] -eq 2))
    $r = Invoke-Plan 'route-setup' @('connect|2500|0', "startedfail|2|$cookieExpiry", 'fail|1|Invalid username or password')
    Check 'a drop during route setup (after the connect hook) is retried' (($r[0] -eq 1) -and ($r[1] -eq 3))

    # 1.2.8: hook.js and route-worker.js both report each phase; shown once, timed from the first.
    $phaseLogDir = Join-Path $work 'phase-logs'
    $null = New-Item -ItemType Directory -Path $phaseLogDir
    [NtutVpn.DiagnosticLog]::Open($phaseLogDir, 'test.user')
    $r = Invoke-Plan 'phases' @('phases|1500|0', 'fail|1|Invalid username or password')
    [NtutVpn.DiagnosticLog]::Close()
    $phaseLog = [IO.File]::ReadAllText((Join-Path $phaseLogDir 'ntut-vpn.log'))
    Check 'repeated phase reports are shown once' ((([regex]::Matches($phaseLog, 'Configuring routes/DNS')).Count -eq 1) -and (([regex]::Matches($phaseLog, 'Cleaning up this VPN')).Count -eq 1))
    $cleanupTime = [regex]::Match($phaseLog, 'Network cleanup took ([0-9.]+)s')
    Check 'network cleanup is reported and timed from the first disconnect report' ($cleanupTime.Success -and ([double]$cleanupTime.Groups[1].Value -ge 1.2))
    $worker = [IO.File]::ReadAllText((Join-Path $src 'route-worker.js'))
    $disconnectPath = $worker.Substring($worker.IndexOf('if (reason == "disconnect") {'))
    Check 'route-worker reports and releases its lock before writing .cleanup' (
        ($disconnectPath.IndexOf('report("disconnected"') -lt $disconnectPath.IndexOf('releaseLock();')) -and
        ($disconnectPath.IndexOf('releaseLock();') -lt $disconnectPath.IndexOf('.cleanup"')) -and
        ($worker -match 'function releaseLock\(\) \{\s+if \(!acquired\) return;\s+acquired = false;'))

    # 1.2.9: route readiness (route-worker.js) and OpenConnect reconnects (hook.js) come
    # from separate logs and are tracked apart; no event is lost between two polls.
    function Invoke-Logged([string]$name, [string[]]$steps) {
        $dir = Join-Path $work "$name-logs"
        $null = New-Item -ItemType Directory -Path $dir
        [NtutVpn.DiagnosticLog]::Open($dir, 'test.user')
        $watch = [Diagnostics.Stopwatch]::StartNew()
        try { $r = Invoke-Plan $name $steps } finally { [NtutVpn.DiagnosticLog]::Close() }
        return @($r[0], $r[1], [IO.File]::ReadAllText((Join-Path $dir 'ntut-vpn.log')), $watch.Elapsed.TotalSeconds)
    }
    function Test-Order([string]$text, [string[]]$parts) {
        $at = -1
        foreach ($part in $parts) { $next = $text.IndexOf($part, $at + 1); if ($next -le $at) { return $false }; $at = $next }
        return $true
    }
    function Count-Text([string]$text, [string]$part) { ([regex]::Matches($text, [regex]::Escape($part))).Count }
    $stop = 'fail|1|Invalid username or password'
    $capped = 'did not re-establish the tunnel'

    $r = Invoke-Logged 'race-a1' @('script|R:configuring;W:200;H:recovering;W:200;H:reconnected;W:200;R:connected;W:2500|0', $stop)
    Check 'routes ready after OpenConnect already reconnected: stable, not stuck recovering' ((Count-Text $r[2] 'Stable for') -eq 1 -and (Count-Text $r[2] $capped) -eq 0 -and $r[1] -eq 2)
    $r = Invoke-Logged 'race-a2' @('script|R:configuring;W:200;H:recovering;W:300;R:connected;W:300;H:reconnected;W:2500|0', $stop)
    Check 'routes ready during a reconnect: stability waits for the reconnect, then starts' (
        (Test-Order $r[2] @('waiting for OpenConnect to reconnect', 'Tunnel re-established', 'Stable for')) -and (Count-Text $r[2] $capped) -eq 0)
    $r = Invoke-Logged 'race-b' @('connect|2500|0', 'script|R:configuring;W:200;H:recovering;W:300;R:connected;W:15000|0', $stop)
    Check 'routes ready do not end a reconnect: the limit still restarts OpenConnect' (
        (Count-Text $r[2] $capped) -eq 1 -and (Count-Text $r[2] 'Stable for') -eq 1 -and $r[0] -eq 1 -and $r[1] -eq 3 -and $r[3] -lt 14)
    $r = Invoke-Logged 'burst' @('script|R:configuring;W:300;R:connected;H:recovering;H:reconnected;W:2000|0', $stop)
    Check 'events written back to back are all shown, in order, with the outage timed' (
        Test-Order $r[2] @('Route/DNS setup took', 'Tunnel interrupted', 'Tunnel re-established', 'Tunnel was unavailable for', 'Stable for'))

    # 1.2.9: a reconnect that does not finish within the limit restarts OpenConnect; these
    # count as failures even after a stable session, so a dead network still stops.
    $hang = 'script|R:configuring;H:recovering;W:15000|0'
    $r = Invoke-Logged 'cap-stop' (@('script|R:connected;W:1500;H:recovering;W:15000|0') + @(1..4 | ForEach-Object { $hang }))
    Check 'unfinished reconnects restart OpenConnect and stop after 5' (
        $r[0] -eq 1 -and $r[1] -eq 5 -and (Count-Text $r[2] $capped) -eq 5 -and $r[2] -match '\[STOP\] 5 consecutive')
    $r = Invoke-Logged 'cap-ok' @('script|R:connected;W:1500;H:recovering;W:800;H:reconnected;W:300;H:recovering;W:1500;H:reconnected;W:2500|0', $stop)
    Check 'reconnects that finish within the limit are left alone, each timed on its own' ((Count-Text $r[2] $capped) -eq 0 -and $r[1] -eq 2)
    $again = @(1..6 | ForEach-Object { 'H:recovering;W:1000' }) -join ';'
    $r = Invoke-Logged 'cap-repeat' @("script|R:connected;W:1500;$again;W:15000|0", $stop)
    Check 'a repeated recovering report does not restart the reconnect limit' (
        (Count-Text $r[2] $capped) -eq 1 -and (Count-Text $r[2] 'Tunnel interrupted') -eq 1 -and $r[1] -eq 2 -and $r[3] -lt 7)
    # OpenConnect has exited and its cleanup arrives later: the wait, not the limit, decides.
    [CleanupLater]::Start((Join-Path $work 'exit-wait-state.txt'), 4000)
    $r = Invoke-Logged 'exit-wait' @('script|S:;R:connected;W:1500;H:recovering;W:200|0', $stop)
    Check 'no reconnect-limit restart while waiting for cleanup after OpenConnect exited' (
        (Count-Text $r[2] $capped) -eq 0 -and (Count-Text $r[2] 'did not finish in 60 seconds') -eq 0 -and $r[1] -eq 2 -and $r[3] -ge 4)

    # 1.2.9: a failed Wintun adapter leaves OpenConnect running without a tunnel.
    $w = 'L:[2026-12-01 10:00:00] Could not retrieve packet from Wintun adapter: The handle is invalid.'
    $dead = "script|R:connected;W:200;$w;$w;$w;W:15000|0"
    $r = Invoke-Logged 'wintun' (@("script|R:connected;W:1500;$w;$w;$w;W:15000|0") + @(1..4 | ForEach-Object { $dead }))
    Check 'a failed Wintun adapter restarts OpenConnect at once and stops after 5' (
        $r[0] -eq 1 -and $r[1] -eq 5 -and (Count-Text $r[2] 'Wintun adapter stopped working') -eq 5 -and $r[3] -lt 30)
    $send = 'L:Could not send packet to Wintun adapter: busy'
    $r = Invoke-Logged 'wintun-ok' @("script|R:connected;W:1500;$w;$w;W:1500|0", "script|R:connected;W:1500;$send;$send;$send;W:1500|0",
        "script|$w;$w;$w;W:300;R:connected;W:1500|0", $stop)
    Check 'two receive errors, send errors, or errors before connecting do not restart' ((Count-Text $r[2] 'Wintun adapter stopped') -eq 0 -and $r[1] -eq 4)
    $localized = 'L:[2026-12-01 10:00:00] Could not retrieve packet from Wintun adapter: ' + (-join [char[]](0x63A7, 0x5236, 0x4EE3, 0x78BC, 0x7121, 0x6548, 0x3002))
    $r = Invoke-Logged 'wintun-zh' @("script|R:connected;W:1500;$localized;$localized;$localized;W:15000|0", $stop)
    Check 'a receive error with a localized Windows message also restarts' ((Count-Text $r[2] 'Wintun adapter stopped working') -eq 1 -and $r[1] -eq 2 -and $r[3] -lt 10)

    # 1.2.10: when Windows cannot bring up the adapter, OpenConnect logs out and prints
    # "Cookie was rejected by server"; the supervisor says what actually failed.
    $adapterFail = "fail|2|[2026-12-01 10:00:00] 0: Creating adapter~[2026-12-01 10:00:15] Could not create Wintun adapter 'NTUT-School-VPN-000000000000': The device is not ready.~" +
        '[2026-12-01 10:00:15] Set up tun device failed~[2026-12-01 10:00:15] POST https://vpn.ntut.edu.tw/ssl-vpn/logout.esp~[2026-12-01 10:00:15] Logout successful.~' +
        '[2026-12-01 10:00:15] Cookie was rejected by server; exiting.'
    $adapterText = 'Windows could not set up the VPN network adapter (Wintun). This is not a login problem'
    $r = Invoke-Logged 'adapter-first' @($adapterFail, $stop)
    Check 'a failed adapter on the first connection is named as such, not as a login error' (
        $r[0] -eq 2 -and $r[1] -eq 1 -and (Count-Text $r[2] $adapterText) -eq 1 -and
        (Test-Order $r[2] @('Cookie was rejected', $adapterText, 'restart Windows')) -and (Count-Text $r[2] 'Check the error before') -eq 0)
    $r = Invoke-Logged 'adapter-later' @('connect|2500|0', $adapterFail, $stop)
    Check 'a failed adapter after a connection is explained once and retried' (
        $r[0] -eq 1 -and $r[1] -eq 3 -and (Count-Text $r[2] $adapterText) -eq 1 -and (Count-Text $r[2] 'restart Windows') -eq 0)
    $r = Invoke-Logged 'adapter-none' @('fail|2|Cookie was rejected by server; exiting.')
    Check 'other failures keep the general message' ((Count-Text $r[2] 'VPN network adapter') -eq 0 -and (Count-Text $r[2] 'Check the error before') -eq 1)

    # 1.2.11: after a connection, failed adapters have their own limit of 10, apart from
    # the 5 other failures; the first connection still stops at once (adapter-first).
    $r = Invoke-Logged 'adapter-retry' (@('connect|2500|0') + @(1..6 | ForEach-Object { $adapterFail }) + @('connect|2500|0', $stop))
    Check 'more than 5 failed adapters in a row are retried, each counted and shown' (
        $r[0] -eq 1 -and $r[1] -eq 9 -and (Count-Text $r[2] 'adapter failure 6/10)') -eq 1 -and
        (Count-Text $r[2] 'consecutive failures: 0/5; adapter failures: 6/10.') -eq 1 -and (Count-Text $r[2] 'consecutive unstable') -eq 0)
    Check 'a stable session resets the adapter count' ((Count-Text $r[2] 'consecutive failures: 0/5. Ctrl+C') -eq 3)
    $r = Invoke-Logged 'adapter-stop' (@('connect|2500|0') + @(1..11 | ForEach-Object { $adapterFail }))
    Check 'failed adapters stop after their own limit of 10' (
        $r[0] -eq 1 -and $r[1] -eq 11 -and (Count-Text $r[2] '[STOP] Windows could not create the VPN network adapter 10 times in a row') -eq 1)
    $net = 'fail|1|Failed to open HTTPS connection to vpn.ntut.edu.tw'
    $r = Invoke-Logged 'adapter-mixed' @('connect|2500|0', $net, $net, $adapterFail, $adapterFail, $net, $net, $net)
    Check 'failed adapters and other failures are counted apart' (
        $r[0] -eq 1 -and $r[1] -eq 8 -and (Count-Text $r[2] '(adapter failure 2/10)') -eq 1 -and (Count-Text $r[2] '(failure 4/5)') -eq 1 -and
        (Count-Text $r[2] 'consecutive failures: 2/5; adapter failures: 2/10.') -eq 1 -and (Count-Text $r[2] '[STOP] 5 consecutive unstable') -eq 1)

    # 1.2.12: after a connection, attempts that cannot reach the server are limited by time
    # and leave the 5 failures alone. Output as printed by OpenConnect 9.21.
    $prelogin = '[2026-12-26 06:27:47] POST https://vpn.ntut.edu.tw/ssl-vpn/prelogin.esp?tmp=tmp&clientVer=4100&clientos=Windows'
    $login = '[2026-12-26 06:27:48] POST https://vpn.ntut.edu.tw/ssl-vpn/login.esp'
    $noHost = '[2026-12-26 06:28:08] Failed to connect to host vpn.ntut.edu.tw'
    $noOpen = '[2026-12-26 06:28:08] Failed to open HTTPS connection to vpn.ntut.edu.tw'
    $end = 'Failed to complete authentication'
    $timeout = @($prelogin, '[2026-12-26 06:28:08] Failed to connect to 192.0.2.1:443: timed out', $noHost, $noOpen, $end)
    $dns = @($prelogin, "[2026-12-26 06:27:47] getaddrinfo failed for host 'vpn.ntut.edu.tw': unknown host", $noOpen, $end)
    function Test-Unreachable([string[]]$output) {
        $contact = New-Object NtutVpn.Supervisor+ServerContact
        foreach ($line in $output) { $contact.Read($line) }
        $contact.Unreachable
    }
    Check 'a connect timeout and a failed name lookup before login count as unreachable' ((Test-Unreachable $timeout) -and (Test-Unreachable $dns))
    Check 'a failure after login was requested, a TLS failure, or no request at all do not' (
        !(Test-Unreachable @($prelogin, $login, $noHost, $noOpen, $end)) -and
        !(Test-Unreachable @($prelogin, 'SSL connection failure: Error in the pull function.', $noOpen, $end)) -and
        !(Test-Unreachable @($noHost, $noOpen, $end)) -and !(Test-Unreachable @()))
    $down = 'fail|1|' + ($timeout -join '~')
    $noName = 'fail|1|' + ($dns -join '~')
    $r = Invoke-Logged 'down-first' @($down, $stop)
    Check 'a server that cannot be reached on the first connection still stops at once' ($r[0] -eq 1 -and $r[1] -eq 1)
    $r = Invoke-Logged 'down-retry' (@('script|R:connected;W:1500;H:recovering;W:15000|0') + @(1..4 | ForEach-Object { $down; $noName }) + @('connect|2500|0', $stop))
    Check 'an outage after a forced restart is retried beyond 5 attempts and keeps the failure count' (
        $r[0] -eq 1 -and $r[1] -eq 11 -and (Count-Text $r[2] 'The server cannot be reached; restarting') -eq 8 -and
        (Count-Text $r[2] 'consecutive failures: 1/5; server unreachable: 8 time(s).') -eq 1 -and (Count-Text $r[2] 'consecutive unstable') -eq 0 -and
        (Test-Order $r[2] @('server unreachable: 8 time(s)', 'Tunnel was unavailable for', 'consecutive failures: 0/5. Ctrl+C')))
    $r = Invoke-Logged 'down-login' (@('connect|2500|0') + @(1..6 | ForEach-Object { 'fail|1|' + (@($prelogin, $login, $noHost, $noOpen, $end) -join '~') }))
    Check 'attempts that got as far as the login still stop after 5' ($r[0] -eq 1 -and $r[1] -eq 6 -and (Count-Text $r[2] '[STOP] 5 consecutive unstable') -eq 1)
    [NtutVpn.Supervisor]::UnreachableLimitSeconds = 2
    $r = Invoke-Logged 'down-stop' (@('connect|1500|0') + @(1..200 | ForEach-Object { $noName }))
    [NtutVpn.Supervisor]::UnreachableLimitSeconds = 3600
    Check 'an outage longer than the limit stops with its own message' (
        $r[0] -eq 1 -and $r[1] -gt 3 -and $r[1] -lt 200 -and $r[3] -lt 15 -and (Count-Text $r[2] '[STOP] The VPN server could not be reached') -eq 1 -and
        (Count-Text $r[2] 'consecutive unstable') -eq 0)

    # Route/DNS setup errors stop that OpenConnect at once.
    $setupError = 'script|R:configuring;W:200;R:setup-error;W:15000|0'
    $r = Invoke-Logged 'setup-first' @($setupError, $stop)
    Check 'a setup error on the first connection stops' ($r[0] -eq 1 -and $r[1] -eq 1 -and (Count-Text $r[2] 'Network configuration failed') -eq 1 -and $r[3] -lt 10)
    $r = Invoke-Logged 'setup-later' @('connect|2500|0', $setupError, $stop)
    Check 'a setup error after a connection restarts OpenConnect at once and is retried' (
        $r[0] -eq 1 -and $r[1] -eq 3 -and (Count-Text $r[2] 'Network configuration failed') -eq 1 -and $r[3] -lt 12)

    # 1.2.9: the merge keeps each log's order and sorts the two by time, then by stage.
    function New-Events([string[]]$items) {
        $list = New-Object 'Collections.Generic.List[string[]]'
        foreach ($item in $items) { $list.Add([string[]]$item.Split(':')) }
        return ,$list
    }
    function Merge-Kinds($route, $hook) { (@([NtutVpn.Supervisor]::MergeEvents((New-Events $route), (New-Events $hook)) | ForEach-Object { $_[1] })) -join ',' }
    Check 'equal times are ordered by session stage' ((Merge-Kinds @('t:configuring:1:', 't:connected:5:') @('t:recovering:5:', 't:reconnected:5:')) -eq 'configuring,connected,recovering,reconnected')
    Check 'events are merged by time, each log keeping its own order' ((Merge-Kinds @('t:configuring:4:', 't:connected:3:') @('t:recovering:3:')) -eq 'recovering,configuring,connected')

    # 2. Restart delay and the failure classifier.
    [NtutVpn.Supervisor]::RetryDelays = [int[]]@(5, 10, 20, 30)
    Check 'a stable session reconnects without waiting' ([NtutVpn.Supervisor]::RestartDelay(0) -eq 0)
    Check 'an event detail that is not valid percent-encoding is shown as is' ([NtutVpn.Supervisor]::EventDetail([string[]]@('t', 'setup-error', '1', 'bad%zz%')) -eq 'bad%zz%')
    Check 'failure back-off is 5, 10, 20, 30, 30 seconds' ((@(1..5 | ForEach-Object { [NtutVpn.Supervisor]::RestartDelay($_) }) -join ',') -eq '5,10,20,30,30')
    $fatal = @('Invalid username or password', 'Authentication failed: Invalid username or password', 'Login failed.',
        'Server certificate verify failed: signer not found', 'Got HTTP response: HTTP/1.1 401 Unauthorized',
        'To trust this server in future, perhaps add this to your command line: --servercert pin-sha256:abc',
        'Your account is locked')
    $transient = @('Failed to complete authentication', 'Failed to open HTTPS connection to vpn.ntut.edu.tw',
        '[2026-12-07 10:00:00] Session authentication will expire at Mon, 7 Dec 2026 14:00:00', 'SSL connection failure: Error in the push function.',
        'Tunnel timeout (rekey interval) is 180 minutes.', 'GlobalProtect rekey due', 'Failed to create Wintun adapter', 'ESP session established with server')
    Check 'credential and certificate errors are fatal' (@($fatal | Where-Object { ![NtutVpn.Supervisor]::IsFatalOutput([string[]]@($_)) }).Count -eq 0)
    Check 'network, adapter and rekey messages are not fatal' (@($transient | Where-Object { [NtutVpn.Supervisor]::IsFatalOutput([string[]]@($_)) }).Count -eq 0)

    # 3. OpenConnect arguments.
    $tls = [NtutVpn.Supervisor]::OpenConnectArguments('u', ('a' * 32), 'C:\x\hook.js', $false)
    $esp = [NtutVpn.Supervisor]::OpenConnectArguments('u', ('a' * 32), 'C:\x\hook.js', $true)
    Check 'default tunnel uses --no-dtls (HTTPS/TLS only)' ($tls -match '(^| )--no-dtls( |$)')
    Check '-UseEsp leaves ESP enabled' ($esp -notmatch '--no-dtls')
    Check 'OpenConnect messages carry timestamps' (($tls -match '--timestamp') -and ($esp -match '--timestamp'))

    # 4. Diagnostic log: redacted, and never the password.
    $log = [IO.File]::ReadAllText((Join-Path $logDir 'ntut-vpn.log'))
    Check 'log records supervisor events and the stop summary' (($log -match 'OpenConnect exited: 1') -and ($log -match '\[STOP\] Authentication or certificate error'))
    Check 'log keeps the redacted OpenConnect tail' ($log -match 'authcookie=<redacted>')
    Check 'log contains no cookie value, username or password' (($log -notmatch '0123456789abcdef0123456789abcdef') -and ($log -notmatch 'test\.user') -and ($log -notmatch 'Test-Only-Secret'))
    $samples = @{
        'Set-Cookie: SESSION=abc123' = 'abc123'
        'POST https://vpn.ntut.edu.tw/ssl-vpn/login.esp?user=s1&prelogin-cookie=zz9' = 'zz9'
        'portal-userauthcookie: TEST-ONLY-not-a-real-cookie-0000000000' = 'TEST-ONLY-not-a-real-cookie-0000000000'
        'token="secret value"' = 'secret value'
        'portal-userauthcookie: abc-123' = 'abc-123'
        '{"token": "abc"}' = 'abc'
        'Cookie: a=1' = 'a=1'
        'session=abcd' = 'abcd'
        'session: "abc"' = 'abc'
        'session: 1234-abcd' = '1234-abcd'
    }
    $leaks = @($samples.Keys | Where-Object { [NtutVpn.DiagnosticLog]::Redact($_, 's1').Contains($samples[$_]) })
    Check 'redaction masks cookies, query strings, tokens and quoted secrets' ($leaks.Count -eq 0)
    $prose = 'Read error on SSL session: The TLS connection was non-properly terminated.'
    Check 'redaction leaves "SSL session: The ..." readable' ([NtutVpn.DiagnosticLog]::Redact($prose, 's1') -eq $prose)
    Check 'redaction keeps ordinary diagnostics readable' ([NtutVpn.DiagnosticLog]::Redact('Failed to open HTTPS connection to vpn.ntut.edu.tw', 's1') -eq 'Failed to open HTTPS connection to vpn.ntut.edu.tw')
    Check "the tool's own status messages are logged unmasked" ($log -match 'connected this session: (True|False)\.')
    Check 'adapter names stay readable' ([NtutVpn.DiagnosticLog]::Redact('Using Wintun device NTUT-School-VPN-563a32b5455c', 'u') -eq 'Using Wintun device NTUT-School-VPN-563a32b5455c')
    Check 'username is masked only as a whole word' ([NtutVpn.DiagnosticLog]::MaskUser('as 1234567; 91234567, 12345678, 10.1.2.3', '1234567') -eq 'as <user>; 91234567, 12345678, 10.1.2.3')

    # Leftover runtime folders: only old, unused folders with the expected name are removed.
    $parent = Join-Path $work 'appdata'
    $null = New-Item -ItemType Directory -Path $parent
    function New-Folder([string]$name, [bool]$old) {
        $path = Join-Path $parent $name
        $null = New-Item -ItemType Directory -Path $path
        [IO.File]::WriteAllText((Join-Path $path 'hook.js'), '')
        if ($old) { [IO.Directory]::SetCreationTimeUtc($path, [DateTime]::UtcNow.AddHours(-1)) }
        $path
    }
    $hex = { [guid]::NewGuid().ToString('N') }
    $stale = New-Folder ('runtime-' + (& $hex)) $true
    $locked = New-Folder ('runtime-' + (& $hex)) $true
    $running = New-Folder ('runtime-' + (& $hex)) $true
    $young = New-Folder ('runtime-' + (& $hex)) $false
    $other = New-Folder 'runtime-keep' $true
    $oldTemp = New-Folder ('NTUT-VPN-' + (& $hex)) $true
    $lockHandle = [NtutVpn.RuntimeFolders]::Hold($locked)
    [IO.File]::WriteAllText((Join-Path $running 'openconnect.exe'), '')
    $exeHandle = New-Object IO.FileStream((Join-Path $running 'openconnect.exe'), 'Open', 'Read', 'ReadWrite')
    try {
        $removed = [NtutVpn.RuntimeFolders]::CleanStale($parent, '^runtime-[0-9a-f]{32}$', [TimeSpan]::FromMinutes(10))
        $removedTemp = [NtutVpn.RuntimeFolders]::CleanStale($parent, '^NTUT-VPN-[0-9a-f]{32}$', [TimeSpan]::FromMinutes(10))
    } finally { $lockHandle.Dispose(); $exeHandle.Dispose() }
    Check 'an old unused runtime folder is removed' (($removed -eq 1) -and !(Test-Path $stale))
    Check 'a folder whose lock is held is kept' (Test-Path (Join-Path $locked 'hook.js'))
    Check 'a pre-1.2.7 folder whose OpenConnect is running is kept' (Test-Path (Join-Path $running 'hook.js'))
    Check 'a folder younger than 10 minutes is kept' (Test-Path $young)
    Check 'a folder with another name is kept' (Test-Path $other)
    Check 'an old unused %TEMP% folder from earlier versions is removed' (($removedTemp -eq 1) -and !(Test-Path $oldTemp))
    $mainScript = [IO.File]::ReadAllText((Join-Path $src 'NTUT-VPN.ps1'))
    Check 'runtime folder lives under %LOCALAPPDATA%\NTUT-VPN, not %TEMP%' (($mainScript -match "Join-Path \`$appDir \('runtime-'") -and ($mainScript -notmatch "GetTempPath\(\)\) \('NTUT-VPN-'"))
    Check 'exit cleanup only deletes inside the runtime-* prefix' ($mainScript -match "\`$prefix = Join-Path \(\[IO\.Path\]::GetFullPath\(\`$appDir\)\) 'runtime-'")

    $rotateDir = Join-Path $work 'rotate'
    $null = New-Item -ItemType Directory -Path $rotateDir
    [NtutVpn.DiagnosticLog]::MaxBytes = 1024
    [NtutVpn.DiagnosticLog]::Open($rotateDir, 'u')
    1..100 | ForEach-Object { [NtutVpn.DiagnosticLog]::Write("line $_ of the rotation test") }
    [NtutVpn.DiagnosticLog]::Close()
    $sizes = @('ntut-vpn.log', 'ntut-vpn.log.1') | ForEach-Object { (Get-Item (Join-Path $rotateDir $_)).Length }
    Check 'log rotates at the size limit and keeps one old file' (($sizes[0] -le 1200) -and ($sizes[1] -le 1200) -and @(Get-ChildItem $rotateDir).Count -eq 2)

    # 1.2.8: empty TCP/IP keys of this tool's earlier adapters. A scratch HKCU tree
    # stands in for HKLM; GUIDs are random and match no real adapter.
    $hkcu = [Microsoft.Win32.Registry]::CurrentUser
    $script:regBase = 'Software\NTUT-VPN-Test-' + [guid]::NewGuid().ToString('N')
    foreach ($part in 'Tcpip', 'Tcpip6', 'NetBT', 'Class') { $hkcu.CreateSubKey("$regBase\$part").Dispose() }
    $probe = $hkcu.CreateSubKey("$regBase\probe")
    $owner = $probe.GetAccessControl([Security.AccessControl.AccessControlSections]::Owner).GetOwner([Security.Principal.SecurityIdentifier])
    $probe.Dispose()
    [NtutVpn.AdapterLeftovers]::Root = $hkcu
    [NtutVpn.AdapterLeftovers]::TcpipPath = "$regBase\Tcpip"
    [NtutVpn.AdapterLeftovers]::Tcpip6Path = "$regBase\Tcpip6"
    [NtutVpn.AdapterLeftovers]::NetBTPath = "$regBase\NetBT"
    [NtutVpn.AdapterLeftovers]::AdapterClassPath = "$regBase\Class"
    [NtutVpn.AdapterLeftovers]::ExpectedOwner = $owner # Production keeps BUILTIN\Administrators (S-1-5-32-544).
    $list = Join-Path $work 'adapters.txt'
    [NtutVpn.AdapterLeftovers]::ListPath = $list
    $now = [DateTime]::UtcNow.Ticks
    $minute = [TimeSpan]::FromMinutes(1).Ticks
    $g = @{}
    foreach ($name in 'empty', 'value', 'sub', 'present', 'missing', 'recent', 'unended', 'ipv6', 'netbt', 'expired') { $g[$name] = [guid]::NewGuid().ToString('B').ToUpperInvariant() }
    function New-Interface([string]$guid) { $hkcu.CreateSubKey("$regBase\Tcpip\$guid").Dispose() }
    function Test-Interface([string]$guid) { $k = $hkcu.OpenSubKey("$regBase\Tcpip\$guid"); if ($k) { $k.Dispose(); $true } else { $false } }
    foreach ($name in 'empty', 'value', 'sub', 'present', 'recent', 'unended', 'ipv6', 'netbt', 'expired') { New-Interface $g[$name] }
    $k = $hkcu.OpenSubKey("$regBase\Tcpip\$($g.value)", $true); $k.SetValue('EnableDHCP', 0); $k.Dispose()
    $hkcu.CreateSubKey("$regBase\Tcpip\$($g.sub)\child").Dispose()
    $hkcu.CreateSubKey("$regBase\Class\$($g.present)").Dispose()
    $hkcu.CreateSubKey("$regBase\Tcpip6\$($g.ipv6)").Dispose()
    $hkcu.CreateSubKey("$regBase\NetBT\Tcpip_$($g.netbt)").Dispose()
    $ended = $now - $minute
    $lines = @(
        "$($g.empty) $($now - 2 * $minute) $ended", "$($g.value) $ended $ended", "$($g.sub) $ended $ended",
        "$($g.present) $ended $ended", "$($g.missing) $ended $ended", "$($g.recent) $now $now",
        "$($g.unended) $ended 0", "$($g.ipv6) $ended $ended", "$($g.netbt) $ended $ended",
        "$($g.expired) $($now - [TimeSpan]::FromDays(8).Ticks) $ended",
        'garbage line', '{not-a-guid} 1 2', "$($g.empty.ToLowerInvariant()) 1 2")
    [IO.File]::WriteAllLines($list, [string[]]$lines)
    $messages = @([NtutVpn.AdapterLeftovers]::Sweep())
    $left = [IO.File]::ReadAllText($list)
    Check 'an empty key of an ended adapter is removed and dropped from the list' (!(Test-Interface $g.empty) -and ($left -notmatch [regex]::Escape($g.empty)) -and ($messages -match 'Removed the empty'))
    Check 'keys with values or subkeys are kept' ((Test-Interface $g.value) -and (Test-Interface $g.sub) -and ($left -notmatch [regex]::Escape($g.value)))
    Check 'a GUID still used by an adapter is kept and stays listed' ((Test-Interface $g.present) -and ($left -match [regex]::Escape($g.present)))
    Check 'a key that is already gone is dropped from the list' ($left -notmatch [regex]::Escape($g.missing))
    Check 'within 15 seconds of the session end nothing is decided' ((Test-Interface $g.recent) -and ($left -match [regex]::Escape($g.recent)))
    Check 'an entry with no end time waits for the grace time' ((Test-Interface $g.unended) -and ($left -match ([regex]::Escape($g.unended) + ' [0-9]+ [1-9][0-9]*')))
    Check 'a key with IPv6 or NetBT settings left is kept' ((Test-Interface $g.ipv6) -and (Test-Interface $g.netbt))
    Check 'entries older than 7 days are dropped without touching the key' ((Test-Interface $g.expired) -and ($left -notmatch [regex]::Escape($g.expired)))
    Check 'malformed list lines are ignored and dropped' (($left -notmatch 'garbage') -and ($left -notmatch 'not-a-guid') -and ($left -cnotmatch [regex]::Escape($g.empty.ToLowerInvariant())))
    $other = [guid]::NewGuid().ToString('B').ToUpperInvariant()
    New-Interface $other
    [IO.File]::WriteAllLines($list, [string[]]@("$other $ended $ended"))
    [NtutVpn.AdapterLeftovers]::ExpectedOwner = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $messages = @([NtutVpn.AdapterLeftovers]::Sweep())
    Check 'a key with another owner is kept' ((Test-Interface $other) -and ($messages -match 'unexpected owner'))
    $mark = [guid]::NewGuid().ToString('B').ToUpperInvariant()
    [IO.File]::WriteAllLines($list, [string[]]@("$mark $now 0"))
    [NtutVpn.AdapterLeftovers]::MarkEnded($mark)
    Check 'the session end is recorded' ([IO.File]::ReadAllText($list) -match ([regex]::Escape($mark) + ' [0-9]+ [1-9][0-9]*'))
    Check 'an adapter name that does not exist records nothing' (($null -eq [NtutVpn.AdapterLeftovers]::Record('NTUT-School-VPN-000000000000')) -and ([IO.File]::ReadAllText($list) -notmatch '\r\n.+'))

    # 1.2.11: NetworkList profiles and signatures of this tool's earlier adapters, in the
    # same scratch tree. Adapters and connected networks are stood in for.
    foreach ($part in 'Profiles', 'Signatures') { $hkcu.CreateSubKey("$regBase\$part").Dispose() }
    [NtutVpn.AdapterLeftovers]::NetworkProfilesPath = "$regBase\Profiles"
    [NtutVpn.AdapterLeftovers]::UnmanagedSignaturesPath = "$regBase\Signatures"
    [NtutVpn.AdapterLeftovers]::ExpectedOwner = $owner
    $script:present = New-Object 'Collections.Generic.List[Collections.Generic.KeyValuePair[string,string]]'
    $script:connectedIds = @()
    $script:networkReads = 0
    $script:networkFails = $false
    [NtutVpn.AdapterLeftovers]::Adapters = [Func[Collections.Generic.IEnumerable[Collections.Generic.KeyValuePair[string,string]]]]{ ,$script:present }
    [NtutVpn.AdapterLeftovers]::ConnectedProfiles = [Func[Collections.Generic.IEnumerable[string]]]{
        $script:networkReads++
        if ($script:networkFails) { throw 'Network List Manager unavailable (test)' }
        ,[string[]]$script:connectedIds
    }
    function New-AdapterName { 'NTUT-School-VPN-' + [guid]::NewGuid().ToString('N').Substring(0, 12) }
    function New-Id { [guid]::NewGuid().ToString('B').ToUpperInvariant() }
    function New-Profile([string]$name, [int]$managed = 0, [string]$id = (New-Id), [switch]$Sub) {
        $k = $hkcu.CreateSubKey("$regBase\Profiles\$id")
        $k.SetValue('ProfileName', $name); $k.SetValue('Description', $name)
        $k.SetValue('Managed', $managed, [Microsoft.Win32.RegistryValueKind]::DWord); $k.Dispose()
        if ($Sub) { $hkcu.CreateSubKey("$regBase\Profiles\$id\child").Dispose() }
        return $id
    }
    function New-Signature([string]$profileId, [string]$name, [switch]$Sub) {
        $key = ([guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N').Substring(0, 8)).ToUpperInvariant()
        $k = $hkcu.CreateSubKey("$regBase\Signatures\$key")
        if ($profileId) { $k.SetValue('ProfileGuid', $profileId) }
        $k.SetValue('FirstNetwork', $name); $k.SetValue('Description', $name); $k.Dispose()
        if ($Sub) { $hkcu.CreateSubKey("$regBase\Signatures\$key\child").Dispose() }
        return $key
    }
    function Test-Key([string]$path) { $k = $hkcu.OpenSubKey("$regBase\$path"); if ($k) { $k.Dispose(); $true } else { $false } }
    $n = @{}; $id = @{}
    foreach ($name in 'full', 'gone', 'orphan', 'liveGuid', 'liveName', 'recent', 'managed', 'sub', 'sigsub', 'pointer', 'connected', 'old', 'other') { $n[$name] = New-AdapterName; $id[$name] = New-Id }

    # Only entries without a name, or not yet due: the network list is not even read.
    New-Interface $id.old
    $oldProfile = New-Profile $n.old
    [IO.File]::WriteAllLines($list, [string[]]@("$($id.old) $ended $ended", "$($id.recent) $now $now $($n.recent)"))
    $messages = @([NtutVpn.AdapterLeftovers]::Sweep())
    $left = [IO.File]::ReadAllText($list)
    Check 'a 3-column entry from an earlier version gets the TCP/IP part only' (!(Test-Interface $id.old) -and (Test-Key "Profiles\$oldProfile") -and ($left -notmatch [regex]::Escape($id.old)))
    Check 'the network list is not read when no named entry is due' ($script:networkReads -eq 0 -and ($left -match [regex]::Escape("$($id.recent) $now $now $($n.recent)")))

    # full: everything left; gone: Windows removed the TCP/IP key itself, and the key and
    # signature pointer use lowercase GUIDs; orphan: only a signature naming the adapter.
    New-Interface $id.full
    $p = @{}; $s = @{}
    $p.full = New-Profile $n.full; $s.full = New-Signature $p.full $n.full
    $p.gone = New-Profile $n.gone 0 $id.gone.ToLowerInvariant(); $s.gone = New-Signature $id.gone.ToLowerInvariant() 'Some other first network'
    $s.orphan = New-Signature (New-Id) $n.orphan
    foreach ($name in 'liveGuid', 'liveName', 'recent', 'connected') { $p[$name] = New-Profile $n[$name]; $s[$name] = New-Signature $p[$name] $n[$name] }
    $script:present.Add((New-Object 'Collections.Generic.KeyValuePair[string,string]'($id.liveGuid, 'Ethernet 9')))
    $script:present.Add((New-Object 'Collections.Generic.KeyValuePair[string,string]'((New-Id), $n.liveName)))
    $script:connectedIds = @($p.connected.ToLowerInvariant())
    $p.managed = New-Profile $n.managed 1; $s.managed = New-Signature $p.managed $n.managed
    $p.sub = New-Profile $n.sub 0 (New-Id) -Sub
    $p.sigsub = New-Profile $n.sigsub; $s.sigsub = New-Signature $p.sigsub $n.sigsub -Sub
    $p.otherProfile = New-Profile $n.other
    $s.pointer = New-Signature $p.otherProfile $n.pointer
    $p.unlisted = New-Profile (New-AdapterName); $p.wifi = New-Profile 'Home Wi-Fi'
    $lines = foreach ($name in 'full', 'gone', 'orphan', 'liveGuid', 'liveName', 'connected', 'managed', 'sub', 'sigsub', 'pointer') { "$($id[$name]) $ended $ended $($n[$name])" }
    [IO.File]::WriteAllLines($list, [string[]]@($lines + "$($id.recent) $now $now $($n.recent)"))
    $messages = @([NtutVpn.AdapterLeftovers]::Sweep())
    $left = [IO.File]::ReadAllText($list)
    function Test-Listed([string]$name) { $left -match [regex]::Escape($id[$name]) }
    Check 'an ended adapter loses its TCP/IP key, signature and profile' (
        !(Test-Interface $id.full) -and !(Test-Key "Profiles\$($p.full)") -and !(Test-Key "Signatures\$($s.full)") -and !(Test-Listed 'full') -and
        ($messages -match [regex]::Escape("Removed 1 network profile(s) and 1 signature(s) of an earlier VPN adapter $($n.full)")))
    Check 'with the TCP/IP key already gone, the profile and signature are still removed (GUID case ignored)' (
        !(Test-Key "Profiles\$($p.gone)") -and !(Test-Key "Signatures\$($s.gone)") -and !(Test-Listed 'gone'))
    Check 'a signature naming the adapter whose profile is gone is removed' (!(Test-Key "Signatures\$($s.orphan)") -and !(Test-Listed 'orphan'))
    Check 'an adapter still present by GUID or by name keeps everything and stays listed' (
        (Test-Key "Profiles\$($p.liveGuid)") -and (Test-Key "Signatures\$($s.liveGuid)") -and (Test-Key "Profiles\$($p.liveName)") -and
        (Test-Key "Signatures\$($s.liveName)") -and (Test-Listed 'liveGuid') -and (Test-Listed 'liveName'))
    Check 'within 15 seconds of the session end the network list is kept' ((Test-Key "Profiles\$($p.recent)") -and (Test-Key "Signatures\$($s.recent)") -and (Test-Listed 'recent'))
    Check 'a profile Windows reports as connected is kept, with its signature, and stays listed' (
        (Test-Key "Profiles\$($p.connected)") -and (Test-Key "Signatures\$($s.connected)") -and (Test-Listed 'connected'))
    Check 'a managed profile, one with subkeys, and one whose signature has subkeys are kept' (
        (Test-Key "Profiles\$($p.managed)") -and (Test-Key "Signatures\$($s.managed)") -and (Test-Key "Profiles\$($p.sub)") -and
        (Test-Key "Profiles\$($p.sigsub)") -and (Test-Key "Signatures\$($s.sigsub)") -and !(Test-Listed 'managed') -and !(Test-Listed 'sub') -and !(Test-Listed 'sigsub'))
    Check 'a signature naming the adapter but pointing to another existing profile is kept' ((Test-Key "Signatures\$($s.pointer)") -and (Test-Key "Profiles\$($p.otherProfile)"))
    Check 'profiles of other networks and unlisted adapters are never touched' ((Test-Key "Profiles\$($p.unlisted)") -and (Test-Key "Profiles\$($p.wifi)"))
    Check 'the network list is read once per sweep' ($script:networkReads -eq 1)

    # The network list cannot be read: the TCP/IP part still runs; the entry waits.
    $script:networkFails = $true
    $failId = New-Id; $failName = New-AdapterName
    New-Interface $failId
    $failProfile = New-Profile $failName
    [IO.File]::WriteAllLines($list, [string[]]@("$failId $ended $ended $failName"))
    $messages = @([NtutVpn.AdapterLeftovers]::Sweep())
    Check 'when Windows cannot list connected networks nothing in the network list is deleted and the entry waits' (
        !(Test-Interface $failId) -and (Test-Key "Profiles\$failProfile") -and ([IO.File]::ReadAllText($list) -match [regex]::Escape($failId)) -and
        ($messages -match 'Network list cleanup skipped this time'))
    $script:networkFails = $false
    $messages = @([NtutVpn.AdapterLeftovers]::Sweep())
    Check 'the next sweep finishes it' (!(Test-Key "Profiles\$failProfile") -and ([IO.File]::ReadAllText($list) -notmatch [regex]::Escape($failId)))

    # Recording: the adapter name is the optional 4th column.
    $recId = New-Id; $recName = New-AdapterName
    $script:present.Add((New-Object 'Collections.Generic.KeyValuePair[string,string]'($recId.ToLowerInvariant(), $recName)))
    $script:present.Add((New-Object 'Collections.Generic.KeyValuePair[string,string]'((New-Id), 'Ethernet 7')))
    [IO.File]::WriteAllText($list, '')
    $recorded = [NtutVpn.AdapterLeftovers]::Record($recName)
    $plain = [NtutVpn.AdapterLeftovers]::Record('Ethernet 7')
    $text = [IO.File]::ReadAllText($list)
    Check 'the GUID and adapter name are recorded; other names get 3 columns' (
        ($recorded -eq $recId) -and ($text -match ('(?m)^' + [regex]::Escape($recId) + ' [0-9]+ 0 ' + $recName + '\r?$')) -and
        ($text -match ('(?m)^' + [regex]::Escape($plain) + ' [0-9]+ 0\r?$')))
    $held = New-Object IO.FileStream($list, 'Open', 'ReadWrite', 'None')
    try { $blocked = [NtutVpn.AdapterLeftovers]::Record($recName) } finally { $held.Dispose() }
    Check 'a list that cannot be written records nothing and returns no GUID, so a later event retries' ($null -eq $blocked)

    # 1.2.12: a session records its adapter beside the main loop. SlowAdapters stands in for
    # a slow Windows: only lookups from another thread wait and see the session's adapter,
    # whose name comes from the token in .started.
    Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.IO; using System.Threading;
using Pair = System.Collections.Generic.KeyValuePair<string, string>;
public static class SlowAdapters {
    public static string State, Id; public static int Delay, Missing, Lookups;
    public static Func<IEnumerable<Pair>> Source = delegate() {
        if (!Thread.CurrentThread.IsThreadPoolThread) return new Pair[0];
        Thread.Sleep(Delay);
        if (Interlocked.Increment(ref Lookups) <= Missing) return new Pair[0];
        return new Pair[] { new Pair(Id, "NTUT-School-VPN-" + File.ReadAllText(State + ".started").Substring(0, 12)) };
    };
}
'@
    [NtutVpn.DiagnosticLog]::MaxBytes = 256KB # The rotation test above made it small.
    [NtutVpn.AdapterLeftovers]::Adapters = [SlowAdapters]::Source
    [NtutVpn.Supervisor]::RetryDelays = [int[]]@(0, 0, 0, 0)
    function Invoke-Recorded([string]$name, [int]$delay, [int]$missing, [string]$step) {
        [IO.File]::WriteAllText($list, '')
        [SlowAdapters]::State = Join-Path $work "$name-state.txt"; [SlowAdapters]::Id = New-Id
        [SlowAdapters]::Delay = $delay; [SlowAdapters]::Missing = $missing; [SlowAdapters]::Lookups = 0
        $script:r = Invoke-Logged $name @($step)
        $script:entry = [IO.File]::ReadAllText($list) -match ('(?m)^' + [regex]::Escape([SlowAdapters]::Id) + ' [0-9]+ [1-9][0-9]* NTUT-School-VPN-[0-9a-f]{12}\r?$')
    }
    Invoke-Recorded 'record-slow' 3000 0 'script|S:;R:configuring;W:300;R:connected;W:300;R:setup-error;W:15000|0'
    $setup = [regex]::Match($r[2], 'Route/DNS setup took ([0-9.]+)s')
    Check 'a slow adapter lookup does not hold up the main loop' ($setup.Success -and [double]$setup.Groups[1].Value -lt 1.5)
    Check 'a session that ends before its adapter is recorded still gets its end noted' $entry
    Invoke-Recorded 'record-again' 0 1 'script|S:;R:configuring;W:500;R:connected;W:500;R:setup-error;W:15000|0'
    Check 'an adapter not found at first is recorded at the next event, once' ($entry -and [SlowAdapters]::Lookups -eq 2)

    $nlm = $null
    try { $nlm = @([NtutVpn.AdapterLeftovers]::ConnectedProfileGuids()) } catch { $nlm = $_ }
    Check "Windows' list of connected networks can be read (read-only)" (($nlm -isnot [Management.Automation.ErrorRecord]) -and
        @($nlm | Where-Object { $_ -notmatch '^\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}$' }).Count -eq 0)
    [NtutVpn.AdapterLeftovers]::ListPath = $null
    $code = [IO.File]::ReadAllText((Join-Path $src 'supervisor.cs'))
    $deleteCall = [regex]::Match($code, 'parent\.DeleteSubKey\(item\.Guid, false\)')
    Check 'deletion is non-recursive and production expects Administrators as owner' ($deleteCall.Success -and
        ($code -match 'ExpectedOwner = new SecurityIdentifier\(WellKnownSidType\.BuiltinAdministratorsSid, null\)'))
    Check 'network list deletion is non-recursive too' (($code -match 'parent\.DeleteSubKey\(key, false\)') -and
        ($code -match 'parent\.DeleteSubKey\(profile\.Key, false\)') -and ($code -notmatch 'DeleteSubKeyTree'))
    Check 'the tool records adapter GUIDs in %LOCALAPPDATA%\NTUT-VPN\adapters.txt' ($mainScript -match "AdapterLeftovers\]::ListPath = Join-Path \`$appDir 'adapters\.txt'")

    # 5. Error pause: an Enter typed earlier must not close the window. Runs the real
    #    functions from NTUT-VPN.ps1 in a separate hidden console.
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $src 'NTUT-VPN.ps1'), [ref]$null, [ref]$null)
    $functions = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false) |
        Where-Object { $_.Name -in @('Restore-ConsoleMode', 'Clear-ConsoleInput', 'Stop-WithVisibleError') } | ForEach-Object { $_.Extent.Text }
    $result = Join-Path $work 'console.txt'
    $child = @"
`$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition ([IO.File]::ReadAllText('$((Join-Path $src 'supervisor.cs').Replace("'", "''"))'))
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Threading;
public static class KeyInjector {
    [StructLayout(LayoutKind.Explicit)] struct Record {
        [FieldOffset(0)] public ushort EventType; [FieldOffset(4)] public int KeyDown; [FieldOffset(8)] public ushort Repeat;
        [FieldOffset(10)] public ushort VirtualKey; [FieldOffset(12)] public ushort ScanCode; [FieldOffset(14)] public char Char;
        [FieldOffset(16)] public uint ControlKeys;
    }
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int handle);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] static extern bool WriteConsoleInputW(IntPtr handle, Record[] records, uint count, out uint written);
    public static bool Press(ushort key, char c) {
        var records = new Record[2];
        for (int i = 0; i < 2; i++) { records[i].EventType = 1; records[i].KeyDown = i == 0 ? 1 : 0; records[i].Repeat = 1; records[i].VirtualKey = key; records[i].Char = c; }
        uint written; return WriteConsoleInputW(GetStdHandle(-10), records, 2, out written) && written == 2;
    }
    public static void PressLater(int ms, ushort key, char c) { new Thread(() => { Thread.Sleep(ms); Press(key, c); }).Start(); }
}
'@
`$SelfTest = `$false; `$consoleMode = -1
$($functions -join "`r`n")
`$out = @()
`$out += 'injected=' + [KeyInjector]::Press(13, [char]13)
`$out += 'queued=' + [Console]::KeyAvailable
Clear-ConsoleInput
`$out += 'afterClear=' + [Console]::KeyAvailable
`$mode = [NtutVpn.ConsoleGuard]::DisableQuickEdit()
`$out += 'quickEditOff=' + (`$mode -ge 0)
[NtutVpn.ConsoleGuard]::RestoreMode(`$mode)
`$null = [KeyInjector]::Press(13, [char]13); `$null = [KeyInjector]::Press(13, [char]13)
[KeyInjector]::PressLater(1500, 81, [char]'q')
`$watch = [Diagnostics.Stopwatch]::StartNew()
Stop-WithVisibleError 'test error'
`$out += 'waitedMs=' + [int]`$watch.ElapsedMilliseconds
[IO.File]::WriteAllLines('$($result.Replace("'", "''"))', [string[]]`$out)
"@
    $childScript = Join-Path $work 'console-child.ps1'
    [IO.File]::WriteAllText($childScript, $child, (New-Object Text.UTF8Encoding($true)))
    $p = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$childScript`"") -WindowStyle Hidden -PassThru
    if (!$p.WaitForExit(60000)) { $p.Kill(); throw 'Console test did not finish in 60 seconds.' }
    $values = @{}
    if (Test-Path $result) { foreach ($line in [IO.File]::ReadAllLines($result)) { $k, $v = $line.Split('=', 2); $values[$k] = $v } }
    Check 'test can queue a key in the console (control)' (($values['injected'] -eq 'True') -and ($values['queued'] -eq 'True'))
    Check 'queued keys are cleared before the error pause' ($values['afterClear'] -eq 'False')
    Check 'Quick Edit can be turned off and restored' ($values['quickEditOff'] -eq 'True')
    Check 'error pause ignores earlier Enter presses and waits for a new key' ([int]$values['waitedMs'] -ge 1400)
} finally {
    if ($script:regBase) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($script:regBase, $false) }
    Remove-Item Env:\FAKE_PLAN -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) { Write-Host "$failed check(s) failed."; exit 1 }
Write-Host 'All supervisor checks passed.'
