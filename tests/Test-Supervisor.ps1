#Requires -Version 5.1
<#
Regression tests for 1.2.7 to 1.2.10: reconnect policy, OpenConnect arguments, state
reporting, forced restarts (reconnect limit, failed Wintun adapter), the console input
flush before the error pause, the redacted diagnostic log, and the cleanup of empty
TCP/IP registry keys left by earlier adapters.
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
        // W:ms wait, L:text OpenConnect output line.
        if (f[0] == "script") {
            foreach (string op in f[1].Split(';')) {
                string arg = op.Substring(2);
                if (op[0] == 'R') Route(arg);
                else if (op[0] == 'H') Hook(arg);
                else if (op[0] == 'W') Thread.Sleep(int.Parse(arg));
                else if (op[0] == 'L') Console.Error.WriteLine(arg);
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
    [NtutVpn.AdapterLeftovers]::ListPath = $null
    $deleteCall = [regex]::Match([IO.File]::ReadAllText((Join-Path $src 'supervisor.cs')), 'parent\.DeleteSubKey\(item\.Guid, false\)')
    Check 'deletion is non-recursive and production expects Administrators as owner' ($deleteCall.Success -and
        ([IO.File]::ReadAllText((Join-Path $src 'supervisor.cs')) -match 'ExpectedOwner = new SecurityIdentifier\(WellKnownSidType\.BuiltinAdministratorsSid, null\)'))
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
