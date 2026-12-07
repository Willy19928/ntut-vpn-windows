#Requires -Version 5.1
<#
Regression tests for 1.2.7: reconnect policy, OpenConnect arguments, the console
input flush before the error pause, and the redacted diagnostic log.
OpenConnect is replaced by a small fake program; nothing connects, elevates, or
changes network settings. Everything is created in a temporary folder and removed.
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
    static int Main() {
        Console.In.ReadLine(); // The password line; discarded, never printed.
        string plan = Environment.GetEnvironmentVariable("FAKE_PLAN");
        string counter = plan + ".count";
        int n = File.Exists(counter) ? int.Parse(File.ReadAllText(counter)) : 0;
        File.WriteAllText(counter, (n + 1).ToString());
        string[] steps = File.ReadAllLines(plan);
        if (n >= steps.Length) return 99;
        string[] f = steps[n].Split(new char[] { '|' }, 3);
        if (f[0] == "connect") {
            File.WriteAllText(Environment.GetEnvironmentVariable("NTUT_STATE_FILE"),
                Environment.GetEnvironmentVariable("NTUT_EVENT_TOKEN") + ":connected:0:");
            Thread.Sleep(int.Parse(f[1]));
            return int.Parse(f[2]);
        }
        Console.Error.WriteLine(f[2]);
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
        'portal-userauthcookie: QWxhZGRpbjpvcGVuIHNlc2FtZQ' = 'QWxhZGRpbjpvcGVuIHNlc2FtZQ'
        'token="secret value"' = 'secret value'
    }
    $leaks = @($samples.Keys | Where-Object { [NtutVpn.DiagnosticLog]::Redact($_, 's1').Contains($samples[$_]) })
    Check 'redaction masks cookies, query strings, tokens and quoted secrets' ($leaks.Count -eq 0)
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
    Remove-Item Env:\FAKE_PLAN -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) { Write-Host "$failed check(s) failed."; exit 1 }
Write-Host 'All supervisor checks passed.'
