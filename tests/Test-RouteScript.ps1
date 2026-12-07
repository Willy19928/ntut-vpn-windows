#Requires -Version 5.1
<#
Regression test for the 1.2.7 route-script trimming and the 1.2.8 disconnect
command (store=active). Runs the real
vpnc-script-win.js with ComSpec pointing at a fake command runner that only
records each command (and prints a fake route table), so nothing touches the
real network configuration. Checks the exact commands for the NTUT case and
that DNS, WINS, several split-include routes and duplicate routes still work.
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
$fakeShell = @'
using System; using System.IO;
static class FakeShell {
    static int Main() {
        // Called as: <fake> /C "<command>" 2>&1  (or > NUL 2>&1)
        string line = Environment.CommandLine;
        int start = line.IndexOf("/C \"", StringComparison.Ordinal);
        int end = line.LastIndexOf('"');
        string cmd = start >= 0 && end > start + 4 ? line.Substring(start + 4, end - start - 4) : line;
        File.AppendAllText(Environment.GetEnvironmentVariable("FAKE_CMD_LOG"), cmd + Environment.NewLine);
        if (cmd.StartsWith("route print", StringComparison.Ordinal)) {
            Console.WriteLine("===========================================================================");
            Console.WriteLine("IPv4 Route Table");
            Console.WriteLine("Active Routes:");
            Console.WriteLine("Network Destination        Netmask          Gateway       Interface  Metric");
            Console.WriteLine("          0.0.0.0          0.0.0.0        192.0.2.1      192.0.2.10     25");
            Console.WriteLine("      203.0.113.5  255.255.255.255        192.0.2.1      192.0.2.10     26");
            Console.WriteLine("===========================================================================");
            return 0;
        }
        string fail = Environment.GetEnvironmentVariable("FAKE_FAIL");
        if (!string.IsNullOrEmpty(fail) && cmd.StartsWith(fail, StringComparison.Ordinal)) {
            Console.WriteLine("The route addition failed: The object already exists.");
            return 1;
        }
        return 0;
    }
}
'@
function Invoke-RouteScript([string]$name, [hashtable]$vars, [string]$failPrefix = '') {
    $log = Join-Path $work "$name.log"
    $info = New-Object Diagnostics.ProcessStartInfo($cscript, "//Nologo //E:JScript `"$(Join-Path $src 'vpnc-script-win.js')`"")
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.EnvironmentVariables['ComSpec'] = $script:fake
    $info.EnvironmentVariables['FAKE_CMD_LOG'] = $log
    $info.EnvironmentVariables['FAKE_FAIL'] = $failPrefix
    $info.EnvironmentVariables['NTUT_STATE_FILE'] = Join-Path $work "$name-state.txt"
    $base = @{ TUNDEV = 'NTUT-School-VPN-test'; TUNIDX = '42'; VPNGATEWAY = '203.0.113.5'
        INTERNAL_IP4_ADDRESS = '10.0.0.2'; INTERNAL_IP4_MTU = '1326'
        CISCO_SPLIT_INC = '1'; CISCO_SPLIT_INC_0_ADDR = '140.124.0.0'; CISCO_SPLIT_INC_0_MASK = '255.255.0.0'; CISCO_SPLIT_INC_0_MASKLEN = '16' }
    foreach ($k in $vars.Keys) { $base[$k] = $vars[$k] }
    foreach ($k in $base.Keys) { if ($null -ne $base[$k]) { $info.EnvironmentVariables[$k] = $base[$k] } }
    $p = [Diagnostics.Process]::Start($info)
    $null = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    Start-Sleep -Milliseconds 300 # the asynchronous "chcp" call may still be writing
    $commands = @(if (Test-Path $log) { [IO.File]::ReadAllLines($log) | Where-Object { $_ -ne 'chcp 65001' } })
    return @{ Exit = $p.ExitCode; Commands = $commands }
}
try {
    $script:fake = Join-Path $work 'fake-cmd.exe'
    Add-Type -TypeDefinition $fakeShell -OutputAssembly $script:fake -OutputType ConsoleApplication

    # 1. NTUT today: one split-include route, no DNS, WINS or IPv6.
    $r = Invoke-RouteScript 'ntut' @{ reason = 'connect' }
    $expected = @(
        'route print -4 0.0.0.0',
        'netsh interface ipv4 set subinterface 42 mtu=1326 store=active',
        'route add 203.0.113.5 mask 255.255.255.255 192.0.2.1',
        'netsh interface ip set address 42 static 10.0.0.2 255.255.255.255 store=active',
        'route add 140.124.0.0 mask 255.255.0.0 10.0.0.2 if 42')
    Check 'NTUT connect succeeds' ($r.Exit -eq 0)
    Check 'NTUT connect runs only the 5 needed commands, in order' (($r.Commands -join '|') -eq ($expected -join '|'))
    if (($r.Commands -join '|') -ne ($expected -join '|')) { $r.Commands | ForEach-Object { Write-Host "      ran: $_" } }

    # 2. Server-pushed DNS (IPv4 and IPv6), WINS and two split-include routes still work.
    $r = Invoke-RouteScript 'dns' @{ reason = 'connect'; INTERNAL_IP4_DNS = '192.0.2.53 2001:db8::53'; INTERNAL_IP4_NBNS = '192.0.2.54'
        CISCO_SPLIT_INC = '2'; CISCO_SPLIT_INC_1_ADDR = '198.51.100.0'; CISCO_SPLIT_INC_1_MASK = '255.255.255.0'; CISCO_SPLIT_INC_1_MASKLEN = '24' }
    $c = $r.Commands
    Check 'pushed WINS replaces old servers' (($c -contains 'netsh interface ipv4 delete winsservers 42 all') -and ($c -contains 'netsh interface ipv4 add winsservers 42 192.0.2.54'))
    Check 'pushed DNS clears and sets both families' (($c -contains 'netsh interface ipv4 delete dnsservers 42 all') -and ($c -contains 'netsh interface ipv6 delete dnsservers 42 all') -and
        ($c -contains 'netsh interface ipv4 add dnsservers 42 192.0.2.53 validate=no') -and ($c -contains 'netsh interface ipv6 add dnsservers 42 2001:db8::53 validate=no'))
    Check 'every split-include route is added' (($c -contains 'route add 140.124.0.0 mask 255.255.0.0 10.0.0.2 if 42') -and ($c -contains 'route add 198.51.100.0 mask 255.255.255.0 10.0.0.2 if 42'))

    # 3. Only IPv4 DNS: the IPv6 list is left alone.
    $r = Invoke-RouteScript 'dns4' @{ reason = 'connect'; INTERNAL_IP4_DNS = '192.0.2.53' }
    Check 'IPv4-only DNS does not touch IPv6 DNS' (($r.Commands -contains 'netsh interface ipv4 delete dnsservers 42 all') -and !($r.Commands -match 'ipv6'))

    # 4. An already-present gateway route is accepted after checking only that destination.
    $r = Invoke-RouteScript 'dup' @{ reason = 'connect' } 'route add 203.0.113.5'
    Check 'matching existing route is reused' (($r.Exit -eq 0) -and ($r.Commands -contains 'route print -4 203.0.113.5'))

    # 5. IPv6 VPN gateway still queries the IPv6 default gateway.
    $r = Invoke-RouteScript 'gw6' @{ reason = 'connect'; VPNGATEWAY = '2001:db8::1' }
    Check 'IPv6 VPN gateway still looks up the IPv6 route table' ($r.Commands -contains 'netsh interface ipv6 show route')

    # 6. Disconnect removes the gateway route and address.
    $r = Invoke-RouteScript 'disc' @{ reason = 'disconnect' }
    Check 'disconnect cleans up with 2 commands, active store only (1.2.8)' ((($r.Commands -join '|') -eq 'route delete 203.0.113.5 mask 255.255.255.255|netsh interface ipv4 delete address 42 10.0.0.2 gateway=all store=active') -and ($r.Exit -eq 0))
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) { Write-Host "$failed check(s) failed."; exit 1 }
Write-Host 'All route script checks passed.'
