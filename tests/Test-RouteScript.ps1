#Requires -Version 5.1
<#
Regression test for the 1.2.7 route-script trimming, the 1.2.8 disconnect
command (store=active) and the 1.2.9 gateway choice and earlier gateway route
removal, and the 1.2.11 IPv4 gateway for an IPv6 VPN gateway. Runs the real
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
        // The asynchronous "chcp" call can be writing the log at the same moment.
        for (int attempt = 0; ; attempt++) {
            try { File.AppendAllText(Environment.GetEnvironmentVariable("FAKE_CMD_LOG"), cmd + Environment.NewLine); break; }
            catch (IOException) { if (attempt >= 50) throw; System.Threading.Thread.Sleep(20); }
        }
        // A test-supplied default-route table, printed byte for byte.
        string table = null;
        if (cmd == "route print -4 0.0.0.0") table = Environment.GetEnvironmentVariable("FAKE_TABLE4");
        if (cmd == "netsh interface ipv6 show route") table = Environment.GetEnvironmentVariable("FAKE_TABLE6");
        if (!string.IsNullOrEmpty(table)) {
            byte[] bytes = File.ReadAllBytes(table);
            using (Stream output = Console.OpenStandardOutput()) output.Write(bytes, 0, bytes.Length);
            return 0;
        }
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
        'route delete 203.0.113.5 mask 255.255.255.255',
        'route add 203.0.113.5 mask 255.255.255.255 192.0.2.1',
        'netsh interface ip set address 42 static 10.0.0.2 255.255.255.255 store=active',
        'route add 140.124.0.0 mask 255.255.0.0 10.0.0.2 if 42')
    Check 'NTUT connect succeeds' ($r.Exit -eq 0)
    Check 'NTUT connect runs only the 6 needed commands, in order' (($r.Commands -join '|') -eq ($expected -join '|'))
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

    # 7. 1.2.9: removing an earlier gateway route that is not there is not an error.
    $r = Invoke-RouteScript 'del-missing' @{ reason = 'connect' } 'route delete 203.0.113.5'
    Check 'a missing earlier gateway route does not fail setup or record an error' (($r.Exit -eq 0) -and !(Test-Path (Join-Path $work 'del-missing-state.txt.error')))

    # 8. 1.2.9: the default gateway is the lowest-metric row, picked by shape, not words.
    function New-Table([string]$name, [string[]]$lines) {
        $path = Join-Path $work "$name.table"
        [IO.File]::WriteAllText($path, ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))
        return $path
    }
    function Get-GatewayRoute($r) { @($r.Commands | Where-Object { $_ -like 'route add 203.0.113.5 *' -or $_ -like 'route add 10.9.8.7 *' }) -join '|' }
    $rule = '==========================================================================='
    $head = @($rule, 'IPv4 Route Table', $rule, 'Active Routes:', 'Network Destination        Netmask          Gateway       Interface  Metric')
    $t = New-Table 'metric' ($head + @(
        '          0.0.0.0          0.0.0.0   25.255.255.254       25.1.2.3  10034',
        '          0.0.0.0          0.0.0.0        192.0.2.1      192.0.2.10     25',
        $rule, 'Persistent Routes:', '  Network Address          Netmask  Gateway Address  Metric',
        '          0.0.0.0          0.0.0.0     198.51.100.1        1', $rule))
    $r = Invoke-RouteScript 'metric' @{ reason = 'connect'; FAKE_TABLE4 = $t }
    Check 'a higher-metric default route listed first is not used' ((Get-GatewayRoute $r) -eq 'route add 203.0.113.5 mask 255.255.255.255 192.0.2.1')
    $t = New-Table 'half' ($head + @(
        '          0.0.0.0          0.0.0.0        192.0.2.1      192.0.2.10     25',
        '          0.0.0.0        128.0.0.0     198.51.100.1  198.51.100.10      5', $rule))
    $r = Invoke-RouteScript 'half-high' @{ reason = 'connect'; FAKE_TABLE4 = $t }
    $low = Invoke-RouteScript 'half-low' @{ reason = 'connect'; FAKE_TABLE4 = $t; VPNGATEWAY = '10.9.8.7' }
    Check 'a 0.0.0.0/1 route is used only for a gateway in 0-127.x' (((Get-GatewayRoute $r) -eq 'route add 203.0.113.5 mask 255.255.255.255 192.0.2.1') -and
        ((Get-GatewayRoute $low) -eq 'route add 10.9.8.7 mask 255.255.255.255 198.51.100.1'))
    # 1.2.11: an IPv6 VPN gateway is in neither IPv4 half; excluded IPv4 routes use the full default route.
    $v6 = Invoke-RouteScript 'half-v6' @{ reason = 'connect'; FAKE_TABLE4 = $t; VPNGATEWAY = '64:ff9b::1'
        CISCO_SPLIT_EXC = '1'; CISCO_SPLIT_EXC_0_ADDR = '192.0.2.200'; CISCO_SPLIT_EXC_0_MASK = '255.255.255.255'; CISCO_SPLIT_EXC_0_MASKLEN = '32' }
    Check 'with an IPv6 VPN gateway, excluded IPv4 routes use the full default route' (@($v6.Commands) -contains 'route add 192.0.2.200 mask 255.255.255.255 192.0.2.1')
    $onLink = -join [char[]](0x5728, 0x9023, 0x7D50, 0x4E0A)
    $t = New-Table 'zh4' @($rule, 'IPv4 ' + (-join [char[]](0x8DEF, 0x7531, 0x8868)), $rule,
        (-join [char[]](0x4F7F, 0x7528, 0x4E2D, 0x7684, 0x8DEF, 0x7531, 0xFF1A)),
        '          0.0.0.0          0.0.0.0         ' + $onLink + '        10.0.0.9      1',
        '          0.0.0.0          0.0.0.0        192.0.2.1      192.0.2.10     25', $rule)
    $r = Invoke-RouteScript 'zh4' @{ reason = 'connect'; FAKE_TABLE4 = $t }
    Check 'a localized on-link row is skipped' ((Get-GatewayRoute $r) -eq 'route add 203.0.113.5 mask 255.255.255.255 192.0.2.1')

    # 9. 1.2.9: IPv6 gateway: lowest metric, localized columns, earlier /128 routes removed first.
    $no = [string][char]0x5426; $manual = -join [char[]](0x624B, 0x52D5); $system = -join [char[]](0x7CFB, 0x7D71)
    $t = New-Table 'zh6' @(
        ((-join [char[]](0x767C, 0x884C)) + '  ' + (-join [char[]](0x985E, 0x578B)) + '  Met  Prefix  Idx  ' + (-join [char[]](0x9598, 0x9053))),
        '-------  --------  ---  ------------------------  ---  ------------------------',
        "$no       $manual      9000  ::/0                      15  fe80::9",
        "$no       $manual      256  ::/0                       12  fe80::1",
        "$no       $system      5  ::/0                          7  " + (-join [char[]](0x4E59, 0x592A, 0x7DB2, 0x8DEF)),
        "$no       $manual      256  2001:db8::1/128            15  fe80::9",
        "$no       $manual      256  2001:db8::1/128            12  fe80::1")
    $r = Invoke-RouteScript 'zh6' @{ reason = 'connect'; VPNGATEWAY = '2001:db8::1'; FAKE_TABLE6 = $t }
    $c = @($r.Commands)
    $add = [array]::IndexOf($c, 'netsh interface ipv6 add route 2001:db8::1/128 12 fe80::1')
    $del = @('netsh interface ipv6 delete route 2001:db8::1/128 15 fe80::9', 'netsh interface ipv6 delete route 2001:db8::1/128 12 fe80::1') | ForEach-Object { [array]::IndexOf($c, $_) }
    Check 'IPv6 uses the lowest-metric gateway and removes earlier /128 routes first' (($r.Exit -eq 0) -and ($add -ge 0) -and ($del[0] -ge 0) -and ($del[0] -lt $add) -and ($del[1] -ge 0) -and ($del[1] -lt $add))
    if ($add -lt 0) { $c | ForEach-Object { Write-Host "      ran: $_" } }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) { Write-Host "$failed check(s) failed."; exit 1 }
Write-Host 'All route script checks passed.'
