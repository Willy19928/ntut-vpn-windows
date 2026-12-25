using System.ComponentModel;
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32;

namespace NtutVpn {
    public static class Supervisor {
        public static string DisplayOutput(string line) {
            // OpenConnect's Windows strftime time-zone suffix can already contain
            // replacement characters before it reaches our pipe. Rebuild only that
            // display suffix from Windows, preserving the reported local date/time.
            var match = Regex.Match(line,
                @"^((?:\[[^\]]+\] )?Session authentication will expire at )([A-Za-z]{3}, \d{1,2} [A-Za-z]{3} \d{4} \d{2}:\d{2}:\d{2})(?:\s+.*)?$");
            DateTime expiry;
            if (match.Success && DateTime.TryParseExact(match.Groups[2].Value,
                "ddd, d MMM yyyy HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture,
                System.Globalization.DateTimeStyles.None, out expiry)) {
                var zone = TimeZoneInfo.Local;
                string name = zone.IsDaylightSavingTime(expiry) ? zone.DaylightName : zone.StandardName;
                line = match.Groups[1].Value + match.Groups[2].Value + " " + name;
            }
            return line;
        }
        // Read without blocking the hook scripts: they may delete or rewrite the
        // file at any moment, so allow both while it is open here.
        public static string ReadShared(string path) {
            try {
                using (var stream = new System.IO.FileStream(path, System.IO.FileMode.Open, System.IO.FileAccess.Read,
                    System.IO.FileShare.ReadWrite | System.IO.FileShare.Delete))
                using (var reader = new System.IO.StreamReader(stream, System.Text.Encoding.Default, true))
                    return reader.ReadToEnd();
            } catch (System.IO.IOException) { return ""; }
            catch (UnauthorizedAccessException) { return ""; }
        }
        // Events of one session from an append-only log (state.txt from route-worker.js,
        // state.txt.hook from hook.js): one "token:kind:time:detail" line each. Only
        // complete lines with this token count, so a partial line still being written,
        // an earlier session's lines or a 1.2.8 UTF-16 leftover the hook could not delete
        // are skipped. Read as single bytes: the lines are ASCII whatever came before them.
        public static List<string[]> ReadEvents(string path, string token) {
            var events = new List<string[]>();
            string text;
            try {
                using (var stream = new System.IO.FileStream(path, System.IO.FileMode.Open, System.IO.FileAccess.Read,
                    System.IO.FileShare.ReadWrite | System.IO.FileShare.Delete))
                using (var buffer = new System.IO.MemoryStream()) {
                    stream.CopyTo(buffer);
                    text = System.Text.Encoding.GetEncoding(28591).GetString(buffer.ToArray());
                }
            } catch (System.IO.IOException) { return events; }
            catch (UnauthorizedAccessException) { return events; }
            int end = text.LastIndexOf('\n');
            if (end < 0) return events;
            foreach (string line in text.Substring(0, end).Split('\n')) {
                if (line.StartsWith(token + ":", StringComparison.Ordinal))
                    events.Add(line.TrimEnd('\r').Split(new char[] { ':' }, 4));
            }
            return events;
        }
        public static string EventDetail(string[] fields) {
            if (fields.Length < 4) return "";
            try { return Uri.UnescapeDataString(fields[3]); }
            catch (Exception) { return fields[3]; }
        }
        static long EventTime(string[] fields) {
            long time;
            return fields.Length > 2 && long.TryParse(fields[2], out time) ? time : 0;
        }
        static int EventStage(string[] fields) {
            switch (fields.Length > 1 ? fields[1] : "") {
                case "configuring": return 0;
                case "connected": case "setup-error": case "cancelled": return 1;
                case "recovering": return 2;
                case "reconnected": return 3;
                case "disconnecting": return 4;
                case "disconnected": return 5;
                default: return 6;
            }
        }
        // Interleave the new events of both logs by time, keeping each log's own order;
        // equal times go by session stage. This only orders the events of one poll (the
        // time is taken before a writer's retries), so the supervisor's flags, not this
        // order, are what keep a late event harmless.
        public static List<string[]> MergeEvents(List<string[]> route, List<string[]> hook) {
            var merged = new List<string[]>();
            int r = 0, h = 0;
            while (r < route.Count || h < hook.Count) {
                bool takeRoute;
                if (h >= hook.Count) takeRoute = true;
                else if (r >= route.Count) takeRoute = false;
                else {
                    long tr = EventTime(route[r]), th = EventTime(hook[h]);
                    takeRoute = tr != th ? tr < th : EventStage(route[r]) <= EventStage(hook[h]);
                }
                merged.Add(takeRoute ? route[r++] : hook[h++]);
            }
            return merged;
        }
        // .ready and .recovering are only removed as 1.2.8 leftovers.
        static readonly string[] SessionSuffixes = { "", ".hook", ".started", ".cancel", ".ready", ".cleanup", ".recovering", ".error", ".command" };
        // Remove the previous session's files before starting the next one. Markers are
        // also token-checked, so a file that cannot be removed is still never trusted.
        public static void ClearSessionFiles(string stateFile) {
            foreach (string suffix in SessionSuffixes) {
                string path = stateFile + suffix;
                for (int attempt = 0; attempt < 20 && System.IO.File.Exists(path); attempt++) {
                    try { System.IO.File.Delete(path); }
                    catch (System.IO.IOException) { Thread.Sleep(100); }
                    catch (UnauthorizedAccessException) { Thread.Sleep(100); }
                }
            }
        }

        // Retry policy. Settable only so the regression test can run without waiting.
        public static int MaxFailures = 5;
        // Windows sometimes fails to create a new Wintun adapter several times in a row
        // and then succeeds. After the first connection such failures have their own,
        // larger limit, so they do not use up MaxFailures; they are still bounded.
        public static int MaxAdapterFailures = 10;
        // How long to keep retrying while the server cannot be reached. After the first
        // connection such attempts end before the password is sent, so they are limited
        // by time instead of using up MaxFailures: a failed name lookup returns at once,
        // and a count would be used up within minutes.
        public static int UnreachableLimitSeconds = 3600;
        public static int[] RetryDelays = { 5, 10, 20, 30 };
        public static int StableSeconds = 60;
        // OpenConnect retries a lost tunnel for up to --reconnect-timeout, but a retry
        // can hang on the old path; a fresh OpenConnect starts over with new routes.
        public static int RecoveringLimitSeconds = 120;
        // OpenConnect keeps running after its Wintun adapter fails for good; it then
        // prints this (English prefix, localized Windows error) on each loop wakeup.
        public static int WintunErrorLimit = 3;
        const string WintunReceiveError = "Could not retrieve packet from Wintun adapter";
        // When Windows cannot bring up a new Wintun adapter, OpenConnect 9.21 returns -1
        // from its tun setup, which main.c reads as -EPERM: it logs out and prints
        // "Cookie was rejected by server" although the server rejected nothing.
        const string AdapterCreateError = "Could not create Wintun adapter";
        public static bool IsAdapterCreateError(string line) {
            return line != null && line.IndexOf(AdapterCreateError, StringComparison.Ordinal) >= 0;
        }
        // Follows one OpenConnect run's output, to tell whether it failed to reach the
        // server at all. prelogin.esp is its first request and carries no password; it is
        // printed before connecting. Any other request means the server was reached.
        public sealed class ServerContact {
            static readonly Regex Request = new Regex(@"\b(?:GET|POST) https?://[^/\s]+(/[^?\s]*)?");
            bool prelogin, other, failed;
            public void Read(string line) {
                if (line == null) return;
                Match request = Request.Match(line);
                if (request.Success) {
                    if (request.Groups[1].Value.EndsWith("/prelogin.esp", StringComparison.Ordinal)) prelogin = true;
                    else other = true;
                } else if (line.IndexOf("Failed to connect to host ", StringComparison.Ordinal) >= 0 ||
                    line.IndexOf("getaddrinfo failed for host ", StringComparison.Ordinal) >= 0) failed = true;
            }
            public bool Unreachable { get { return prelogin && failed && !other; } }
        }
        [DllImport("kernel32.dll")] static extern bool QueryUnbiasedInterruptTime(out ulong time);
        // Seconds since Windows started, without time asleep: a computer that sleeps
        // during an outage still gets its retries after waking up.
        static double AwakeSeconds() {
            ulong time;
            QueryUnbiasedInterruptTime(out time);
            return time / 1e7;
        }
        // Seconds before the next session. A session that stayed up (such as the
        // server's routine disconnect every few hours) restarts at once.
        public static int RestartDelay(int failures) {
            if (failures <= 0) return 0;
            return RetryDelays[Math.Min(failures, RetryDelays.Length) - 1];
        }
        // Output that means retrying with the same password cannot help, or risks
        // locking the account: rejected credentials or a server certificate failure.
        // OpenConnect's generic "Failed to complete authentication" also follows
        // network errors during login, so that line alone is not treated as fatal.
        static readonly Regex CredentialFailure = new Regex(
            @"(invalid|incorrect|wrong|denied|rejected|locked|disabled|expired)\b.*\b(user(name)?|password|passcode|credential|account|login)" +
            @"|\b(user(name)?|password|passcode|credential|account|login)\b.*\b(invalid|incorrect|wrong|denied|rejected|locked|disabled|expired)\b" +
            @"|\b(authentication|login|auth) (failed|failure|error)" +
            @"|\bHTTP/1\.[01] 40[13]\b|\b40[13] (Unauthorized|Forbidden)\b",
            RegexOptions.IgnoreCase);
        static readonly Regex CertificateFailure = new Regex(
            @"certificate.*(fail|invalid|untrusted|not trusted|expired|revoked|mismatch|does not match)|verif\w* failed|--servercert",
            RegexOptions.IgnoreCase);
        public static bool IsFatalOutput(IEnumerable<string> lines) {
            foreach (string line in lines) {
                if (line == null) continue;
                if (line.IndexOf("Session authentication will expire", StringComparison.OrdinalIgnoreCase) >= 0) continue;
                if (CredentialFailure.IsMatch(line) || CertificateFailure.IsMatch(line)) return true;
            }
            return false;
        }
        public static string InterfaceName(string token) { return "NTUT-School-VPN-" + token.Substring(0, 12); }
        public static string OpenConnectArguments(string user, string token, string hook, bool useEsp) {
            // Without --no-dtls, GlobalProtect uses ESP over UDP. Its periodic rekey
            // rebuilds the ESP keys and was observed to black-hole the tunnel for
            // minutes, dropping RDP sessions; the HTTPS tunnel survives the same rekey.
            return "--protocol=gp --usergroup=gateway --user=" + user +
                " --interface=" + InterfaceName(token) +
                (useEsp ? "" : " --no-dtls") +
                " --timestamp --passwd-on-stdin --non-inter --reconnect-timeout=300 --script=\"" +
                hook + "\" vpn.ntut.edu.tw";
        }
        static void Say(string format, params object[] args) {
            string message = args.Length == 0 ? format : string.Format(format, args);
            Console.WriteLine("[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "] " + message);
            DiagnosticLog.Write(message);
        }
        static string Seconds(Stopwatch watch) { return watch.Elapsed.TotalSeconds.ToString("0.0"); }

        public static int Run(string exe, string hook, string routeScript, string stateFile, string user, SecureString password, bool useEsp) {
            bool cancelled = false;
            ConsoleCancelEventHandler handler = delegate(object s, ConsoleCancelEventArgs e) {
                e.Cancel = true;
                Volatile.Write(ref cancelled, true);
            };
            Console.CancelKeyPress += handler;
            try {
                int failures = 0, adapterFailures = 0;
                // Whether any session in this run has connected. Only the very first
                // connection stops on any error; later ones retry transient failures.
                bool anySessionConnected = false;
                int unreachable = 0; // Attempts in a row that could not reach the server.
                double unreachableSince = 0;
                bool unreachableStop = false;
                var outage = new Stopwatch(); // Time without a usable tunnel, across sessions.
                Say("[VPN] Tunnel mode: {0}.", useEsp ? "ESP/UDP (-UseEsp)" : "HTTPS/TLS only (--no-dtls)");
                foreach (string message in AdapterLeftovers.Sweep()) Say(message);
                while (failures < MaxFailures && adapterFailures < MaxAdapterFailures && !Volatile.Read(ref cancelled)) {
                    // A fresh token prevents arbitrary server messages imitating hook events.
                    string token = Guid.NewGuid().ToString("N");
                    var lines = new ConcurrentQueue<string>();
                    var recent = new Queue<string>();
                    var info = new ProcessStartInfo(exe);
                    info.UseShellExecute = false;
                    info.CreateNoWindow = false; // Share console: Ctrl+C also reaches OpenConnect.
                    info.WorkingDirectory = System.IO.Path.GetDirectoryName(exe);
                    info.EnvironmentVariables["LC_ALL"] = "C";
                    info.EnvironmentVariables["PATH"] = Environment.SystemDirectory + ";" + System.IO.Path.GetDirectoryName(exe);
                    info.EnvironmentVariables["ComSpec"] = System.IO.Path.Combine(Environment.SystemDirectory, "cmd.exe");
                    info.EnvironmentVariables.Remove("LOG2FILE");
                    info.RedirectStandardInput = true;
                    info.RedirectStandardOutput = true;
                    info.RedirectStandardError = true;
                    info.Arguments = OpenConnectArguments(user, token, hook, useEsp);
                    info.EnvironmentVariables["NTUT_ROUTE_SCRIPT"] = routeScript;
                    info.EnvironmentVariables["NTUT_ROUTE_WORKER"] = System.IO.Path.Combine(System.IO.Path.GetDirectoryName(hook), "route-worker.js");
                    info.EnvironmentVariables["NTUT_EVENT_TOKEN"] = token;
                    info.EnvironmentVariables["NTUT_STATE_FILE"] = stateFile;
                    ClearSessionFiles(stateFile);
                    Say("[VPN] Starting; consecutive failures: {0}/{1}{2}{3}. Ctrl+C disconnects.", failures, MaxFailures,
                        adapterFailures > 0 ? "; adapter failures: " + adapterFailures + "/" + MaxAdapterFailures : "",
                        unreachable > 0 ? "; server unreachable: " + unreachable + " time(s)" : "");
                    bool adapterRetry = false; // This session failed to create its adapter.
                    bool serverRetry = false;  // This session could not reach the server.
                    using (var job = new ChildJob()) using (var child = new Process()) {
                        child.StartInfo = info;
                        child.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) { if(e.Data != null) lines.Enqueue(DisplayOutput(e.Data)); };
                        child.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) { if(e.Data != null) lines.Enqueue(DisplayOutput(e.Data)); };
                        bool started = false;
                        bool stable = false;
                        bool everConnected = false;
                        bool stopping = false;
                        var connected = new Stopwatch();
                        var stopWait = new Stopwatch();
                        var setupWait = new Stopwatch();
                        var exitWait = new Stopwatch();
                        var login = new Stopwatch();
                        var cleanup = new Stopwatch();
                        bool setupFailed = false;
                        // OpenConnect is running but its tunnel is not: the Wintun adapter
                        // failed, or a reconnect did not finish in time. Restart it.
                        bool forcedRestart = false;
                        int wintunErrors = 0;
                        bool adapterFailed = false;
                        var contact = new ServerContact();
                        // hook.js and route-worker.js both report "configuring" and
                        // "disconnecting", so each phase is shown once, timed from the first.
                        bool sawConfiguring = false, sawDisconnecting = false, sawDisconnected = false;
                        // Routes/DNS in place (route-worker.js) and OpenConnect reconnecting
                        // (hook.js) are tracked apart: the stability timer runs only while
                        // routes are ready and the tunnel is not recovering, and only the
                        // hook's events start or stop the reconnect limit.
                        bool routeReady = false, tunnelRecovering = false;
                        var recovering = new Stopwatch();
                        int routeEvents = 0, hookEvents = 0;
                        string interfaceName = InterfaceName(token);
                        // Listing the adapters can take seconds, so it runs beside this loop.
                        // A later event tries again if the adapter was not recorded before.
                        Task<string> recording = null;
                        Action recordAdapter = delegate() {
                            if (recording == null) recording = Task.Run(() => AdapterLeftovers.Record(interfaceName));
                            else recording = recording.ContinueWith(earlier => earlier.Result ?? AdapterLeftovers.Record(interfaceName), TaskScheduler.Default);
                        };
                        Action tunnelUsable = delegate() {
                            everConnected = true; anySessionConnected = true; connected.Restart();
                            if (outage.IsRunning) { Say("[VPN] Tunnel was unavailable for {0}s.", Seconds(outage)); outage.Reset(); }
                        };
                        Action<string[]> handleEvent = delegate(string[] fields) {
                            if (fields.Length < 2) return;
                            string kind = fields[1];
                            if (kind == "configuring") {
                                if (sawConfiguring) return;
                                sawConfiguring = true;
                                setupWait.Start();
                                if (login.IsRunning) { Say("[VPN] OpenConnect login and adapter took {0}s.", Seconds(login)); login.Reset(); }
                                connected.Reset();
                                Say("[VPN] Configuring routes/DNS...");
                                recordAdapter();
                            } else if (kind == "connected") {
                                routeReady = true;
                                string next = tunnelRecovering ? "waiting for OpenConnect to reconnect." : "starting stability timer.";
                                if (setupWait.IsRunning) Say("[VPN] Route/DNS setup took {0}s; {1}", Seconds(setupWait), next);
                                else Say("[VPN] Routing hook completed; {0}", next);
                                setupWait.Reset();
                                recordAdapter();
                                if (!tunnelRecovering) tunnelUsable();
                            } else if (kind == "reconnected") {
                                tunnelRecovering = false; recovering.Reset();
                                Say("[VPN] Tunnel re-established by OpenConnect (reconnect or rekey).");
                                if (routeReady) tunnelUsable();
                            } else if (kind == "recovering") {
                                connected.Reset();
                                if (!outage.IsRunning && everConnected) outage.Start();
                                if (!tunnelRecovering) {
                                    tunnelRecovering = true; recovering.Restart();
                                    Say("[VPN] Tunnel interrupted; OpenConnect is reconnecting (attempt-reconnect).");
                                }
                            } else if (kind == "setup-error") {
                                setupFailed = true; routeReady = false; setupWait.Reset(); connected.Reset();
                                Say("[ERROR] Network configuration failed: {0}", EventDetail(fields));
                            } else if (kind == "disconnecting") {
                                routeReady = false; tunnelRecovering = false; recovering.Reset();
                                connected.Reset(); setupWait.Reset();
                                if (!outage.IsRunning && everConnected) outage.Start();
                                if (!sawDisconnecting) {
                                    sawDisconnecting = true; cleanup.Start();
                                    Say("[VPN] Cleaning up this VPN's network configuration...");
                                }
                            } else if (kind == "disconnected") {
                                routeReady = false; connected.Reset();
                                if (sawDisconnected) return;
                                sawDisconnected = true;
                                if (cleanup.IsRunning) { Say("[VPN] Network cleanup took {0}s.", Seconds(cleanup)); cleanup.Reset(); }
                                else Say("[VPN] Network configuration removed.");
                            } else if (kind == "cancelled") {
                                routeReady = false;
                                Say("[VPN] Route/DNS setup skipped because this session is disconnecting.");
                            }
                        };
                        // Handles each complete event once, however many arrived since the last poll.
                        Action pollEvents = delegate() {
                            List<string[]> routeLog = ReadEvents(stateFile, token), hookLog = ReadEvents(stateFile + ".hook", token);
                            var newRoute = routeLog.Count > routeEvents ? routeLog.GetRange(routeEvents, routeLog.Count - routeEvents) : new List<string[]>();
                            var newHook = hookLog.Count > hookEvents ? hookLog.GetRange(hookEvents, hookLog.Count - hookEvents) : new List<string[]>();
                            routeEvents = Math.Max(routeEvents, routeLog.Count); hookEvents = Math.Max(hookEvents, hookLog.Count);
                            foreach (string[] fields in MergeEvents(newRoute, newHook)) handleEvent(fields);
                        };
                        try {
                            child.Start(); started = true; job.Assign(child); login.Start();
                            child.BeginOutputReadLine(); child.BeginErrorReadLine();
                            IntPtr ptr = Marshal.SecureStringToBSTR(password);
                            try {
                                for (int i = 0; i < password.Length; i++)
                                    child.StandardInput.Write((char)Marshal.ReadInt16(ptr, i * 2));
                                child.StandardInput.WriteLine();
                                child.StandardInput.Flush();
                            } finally {
                                Marshal.ZeroFreeBSTR(ptr);
                                child.StandardInput.Close();
                            }
                            bool exited = false;
                            while (true) {
                                string line;
                                while (lines.TryDequeue(out line)) {
                                    Console.WriteLine(line); // No raw client output is written to disk.
                                    recent.Enqueue(line); if (recent.Count > 40) recent.Dequeue();
                                    contact.Read(line);
                                    if (IsAdapterCreateError(line)) adapterFailed = true;
                                    // A Wintun receive error other than "no more items" is permanent
                                    // (send errors can be transient), so a few of them in one session
                                    // mean the tunnel is gone while OpenConnect keeps running.
                                    if (everConnected && !exited && !forcedRestart && line.IndexOf(WintunReceiveError, StringComparison.Ordinal) >= 0) {
                                        if (!outage.IsRunning) outage.Start();
                                        if (++wintunErrors >= WintunErrorLimit) {
                                            forcedRestart = true;
                                            Say("[WARNING] Wintun adapter stopped working; restarting OpenConnect...");
                                        }
                                    }
                                }
                                pollEvents();
                                if (connected.IsRunning && connected.Elapsed.TotalSeconds >= StableSeconds && !stable) {
                                    failures = 0; adapterFailures = 0; stable = true;
                                    Say("[VPN] Stable for {0} seconds; failure count reset.", StableSeconds);
                                    // The previous adapter is long gone by now, past the grace time.
                                    foreach (string message in AdapterLeftovers.Sweep()) Say(message);
                                }
                                // Neither limit below is checked once OpenConnect has exited: its
                                // cleanup wait decides then.
                                if (!exited && setupWait.IsRunning && setupWait.Elapsed.TotalSeconds >= 120) {
                                    setupFailed = true; setupWait.Reset();
                                    Say("[ERROR] Route/DNS setup exceeded 120 seconds; inspect network configuration.");
                                    string lastCommand = ReadShared(stateFile + ".command");
                                    if (lastCommand.Length != 0) Say("[ERROR] Last routing command: " + lastCommand);
                                }
                                if (!exited && !forcedRestart && tunnelRecovering && recovering.Elapsed.TotalSeconds >= RecoveringLimitSeconds) {
                                    forcedRestart = true; recovering.Reset();
                                    Say("[WARNING] OpenConnect did not re-establish the tunnel in {0} seconds; restarting OpenConnect...", RecoveringLimitSeconds);
                                }
                                // A killed OpenConnect takes its adapter, and the routes on it, with it.
                                if ((setupFailed || forcedRestart) && !child.HasExited) { child.Kill(); child.WaitForExit(); exited = true; }
                                if (exited) {
                                    bool wasStarted = ReadShared(stateFile + ".started").StartsWith(token, StringComparison.Ordinal);
                                    bool cleaned = ReadShared(stateFile + ".cleanup").StartsWith(token, StringComparison.Ordinal);
                                    if (!wasStarted || cleaned || setupFailed || forcedRestart) {
                                        // route-worker.js reports "disconnected" before it writes
                                        // .cleanup, so reading both logs once more after seeing
                                        // .cleanup cannot miss that report.
                                        pollEvents();
                                        break;
                                    }
                                    if (!exitWait.IsRunning) exitWait.Start();
                                    if (exitWait.Elapsed.TotalSeconds >= 60) {
                                        Say("[WARNING] Network cleanup did not finish in 60 seconds; inspect routes/DNS."); break;
                                    }
                                    Thread.Sleep(100); continue;
                                }
                                if (child.WaitForExit(100)) { child.WaitForExit(); exited = true; continue; }
                                if (Volatile.Read(ref cancelled) && !stopping) {
                                    stopping = true; stopWait.Start();
                                    Say("[VPN] Waiting up to 60 seconds for OpenConnect cleanup...");
                                }
                                if (stopping && stopWait.Elapsed.TotalSeconds >= 60) {
                                    Say("[WARNING] Graceful exit timed out. Stopping this child only; inspect adapter/routes/DNS.");
                                    child.Kill(); child.WaitForExit(); break;
                                }
                            }
                            // Flush final decoded diagnostic lines.
                            string tail;
                            while (lines.TryDequeue(out tail)) {
                                if (!tail.StartsWith(token + ":", StringComparison.Ordinal)) Console.WriteLine(tail);
                                recent.Enqueue(tail); if (recent.Count > 40) recent.Dequeue();
                                contact.Read(tail);
                                if (IsAdapterCreateError(tail)) adapterFailed = true;
                            }
                            DiagnosticLog.WriteTail(recent, 30);
                            if (Volatile.Read(ref cancelled)) return 130;
                            if (everConnected && !outage.IsRunning) outage.Start();
                            Say("[VPN] OpenConnect exited: {0}; connected this session: {1}.", child.ExitCode, everConnected);
                            if (adapterFailed) {
                                bool cookieLine = false;
                                foreach (string item in recent)
                                    if (item != null && item.IndexOf("Cookie was rejected", StringComparison.Ordinal) >= 0) cookieLine = true;
                                Say("[ERROR] Windows could not set up the VPN network adapter (Wintun)." + (cookieLine
                                    ? " This is not a login problem: OpenConnect's \"Cookie was rejected by server\" above follows from the adapter failure."
                                    : ""));
                            }
                            // A forced restart counts as a failure even after a stable session,
                            // so a tunnel that keeps dying still ends at MaxFailures.
                            if (!stable || forcedRestart) {
                                // The first connection of a run stops on any error, so a wrong
                                // password or setting is never replayed automatically.
                                if (!anySessionConnected) {
                                    if (setupFailed) return 1;
                                    if (forcedRestart || child.ExitCode != 0) {
                                        Say(adapterFailed
                                            ? "[STOP] Initial connection failed. Try again in a moment; if the adapter keeps failing, restart Windows."
                                            : "[STOP] Initial connection failed. Check the error before trying again.");
                                        return forcedRestart ? 1 : child.ExitCode;
                                    }
                                }
                                // Once OpenConnect has run the connect hook, or tried to create
                                // its adapter (which follows the login), the password was
                                // accepted. Later rejections concern the session cookie (after
                                // it expires, logout.esp answers "Invalid user name"), and a
                                // fresh login is the right response. If the password itself
                                // stopped working, the next login fails before connecting and
                                // stops here then.
                                bool authenticated = sawConfiguring || everConnected || adapterFailed ||
                                    ReadShared(stateFile + ".started").StartsWith(token, StringComparison.Ordinal);
                                if (!authenticated && IsFatalOutput(recent)) {
                                    Say("[STOP] Authentication or certificate error; not retrying with the saved password.");
                                    return child.ExitCode != 0 ? child.ExitCode : 1;
                                }
                                // A session that never connected because its adapter could not be
                                // created, or because the server could not be reached, has its own
                                // limit; anything else is a failure.
                                if (adapterFailed && !everConnected) { adapterFailures++; adapterRetry = true; }
                                else if (anySessionConnected && !authenticated && !setupFailed && !forcedRestart && contact.Unreachable) {
                                    if (unreachable++ == 0) unreachableSince = AwakeSeconds();
                                    serverRetry = true;
                                } else failures++;
                            }
                            if (!serverRetry) unreachable = 0;
                        } finally {
                            if (started && !child.HasExited) {
                                Say("[WARNING] Unexpected supervisor exit. Stopping its child; network cleanup is unverified.");
                                child.Kill(); child.WaitForExit();
                            }
                            // The end can only be noted once the adapter is recorded. If that is
                            // still not done, a later sweep notes the end instead.
                            if (recording != null && recording.Wait(30000)) AdapterLeftovers.MarkEnded(recording.Result);
                        }
                    }
                    foreach (string message in AdapterLeftovers.Sweep()) Say(message);
                    if (failures >= MaxFailures || adapterFailures >= MaxAdapterFailures) break;
                    double unreachableSeconds = unreachable > 0 ? AwakeSeconds() - unreachableSince : 0;
                    if (unreachable > 0 && unreachableSeconds >= UnreachableLimitSeconds) { unreachableStop = true; break; }
                    // Back off by whichever count is highest, so none of these retries at once.
                    int delay = RestartDelay(Math.Max(unreachable, Math.Max(failures, adapterFailures)));
                    if (serverRetry) Say("[VPN] The server cannot be reached; restarting in {0} seconds (for {1} of up to {2} minutes).",
                        delay, (int)(unreachableSeconds / 60), UnreachableLimitSeconds / 60);
                    else if (adapterRetry) Say("[VPN] Restarting in {0} seconds (adapter failure {1}/{2}).", delay, adapterFailures, MaxAdapterFailures);
                    else if (failures == 0) Say("[VPN] Previous session was stable; reconnecting now.");
                    else Say("[VPN] Restarting in {0} seconds (failure {1}/{2}).", delay, failures, MaxFailures);
                    for (int i = 0; i < delay * 10 && !Volatile.Read(ref cancelled); i++) Thread.Sleep(100);
                }
                if (Volatile.Read(ref cancelled)) return 130;
                if (unreachableStop)
                    Say("[STOP] The VPN server could not be reached for {0} minutes. Automatic retries stopped; check the network and start again.", UnreachableLimitSeconds / 60);
                else if (adapterFailures >= MaxAdapterFailures)
                    Say("[STOP] Windows could not create the VPN network adapter {0} times in a row. Automatic retries stopped; restart Windows and try again.", MaxAdapterFailures);
                else Say("[STOP] {0} consecutive unstable sessions. Automatic retries stopped.", MaxFailures);
                return 1;
            } finally { Console.CancelKeyPress -= handler; }
        }
    }

    // Optional local diagnostic log: supervisor events plus a redacted tail of
    // OpenConnect output when a session ends. Never the password (it is only ever
    // written to OpenConnect's stdin), and cookies, tokens, query strings, long
    // secret-like strings and the VPN username are masked before writing.
    public static class DiagnosticLog {
        public static long MaxBytes = 256 * 1024;
        static string path;
        static string user;
        static readonly object gate = new object();
        public static string FilePath { get { return path; } }
        // directory must already exist with a private ACL; null disables logging.
        public static void Open(string directory, string vpnUser) {
            lock (gate) {
                path = string.IsNullOrEmpty(directory) ? null : System.IO.Path.Combine(directory, "ntut-vpn.log");
                user = vpnUser;
            }
        }
        public static void Close() { lock (gate) { path = null; user = null; } }
        static readonly Regex[] Secrets = {
            // name=value pairs whose name suggests a secret (cookies, tokens, keys, passwords, user names),
            // including quoted JSON names such as "token": "...".
            new Regex(@"(?i)\b([\w.-]*(cookie|token|auth|session|sess|pass|pwd|secret|key|sig|user|portal|otp|saml)[\w.-]*)[""']?\s*([=:])\s*(""[^""]*""|'[^']*'|[^\s&;,]+)"),
            // HTTP cookie headers.
            new Regex(@"(?i)\b(set-cookie|cookie|authorization)\s*:.*$"),
            // URL query strings can carry login tokens.
            new Regex(@"\?[^\s""']+"),
            // Long hex or base64-like runs (session tokens, cookies, keys). "-" is left out
            // so hyphenated names such as NTUT-School-VPN-<id> stay readable.
            new Regex(@"[A-Za-z0-9+/_=]{24,}"),
        };
        // "Read error on SSL session: The TLS connection ..." is prose, not a secret.
        // Only a bare "session"/"sess" followed by ": " and a letters-only word is left
        // as is; quoted values, "=", digits, hyphens and every other name stay masked.
        static readonly Regex ProseName = new Regex(@"^(?i:sess|session)$");
        static readonly Regex ProseValue = new Regex(@":\s+[A-Za-z]+$");
        static string MaskPair(Match m) {
            if (m.Groups[3].Value == ":" && ProseName.IsMatch(m.Groups[1].Value) && ProseValue.IsMatch(m.Value)) return m.Value;
            return m.Groups[1].Value + m.Groups[3].Value + "<redacted>";
        }
        // Redaction for OpenConnect output, which can echo server data.
        public static string Redact(string line, string vpnUser) {
            if (line == null) return "";
            string value = line;
            value = Secrets[0].Replace(value, MaskPair);
            value = Secrets[1].Replace(value, "$1: <redacted>");
            value = Secrets[2].Replace(value, "?<redacted>");
            value = Secrets[3].Replace(value, "<redacted>");
            return MaskUser(value, vpnUser);
        }
        // Mask the username only where it stands alone, so digits inside an
        // address or time are never mistaken for it.
        public static string MaskUser(string line, string vpnUser) {
            if (line == null) return "";
            if (string.IsNullOrEmpty(vpnUser)) return line;
            return Regex.Replace(line, @"(?<![A-Za-z0-9])" + Regex.Escape(vpnUser) + @"(?![A-Za-z0-9])", "<user>", RegexOptions.IgnoreCase);
        }
        // Writes this tool's own status message (only the username is masked).
        public static void Write(string message) {
            lock (gate) {
                if (path == null) return;
                try {
                    var file = new System.IO.FileInfo(path);
                    if (file.Exists && file.Length > MaxBytes) {
                        string old = path + ".1";
                        if (System.IO.File.Exists(old)) System.IO.File.Delete(old);
                        System.IO.File.Move(path, old);
                    }
                    using (var stream = new System.IO.FileStream(path, System.IO.FileMode.Append, System.IO.FileAccess.Write, System.IO.FileShare.ReadWrite | System.IO.FileShare.Delete))
                    using (var writer = new System.IO.StreamWriter(stream, new System.Text.UTF8Encoding(false)))
                        writer.WriteLine(DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + MaskUser(message, user));
                } catch (System.IO.IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }
        public static void WriteTail(IEnumerable<string> lines, int count) {
            if (path == null) return;
            var all = new List<string>(lines);
            int start = Math.Max(0, all.Count - count);
            Write("--- last OpenConnect output (redacted) ---");
            for (int i = start; i < all.Count; i++) Write("  " + Redact(all[i], user));
            Write("--- end ---");
        }
    }

    // OpenConnect 9.21 creates its Wintun adapter without a fixed GUID and this tool
    // names it NTUT-School-VPN-<random>, so each session gets a new adapter. After it
    // is removed, Windows leaves an empty key under Tcpip\Parameters\Interfaces and a
    // network profile with its signature in the NetworkList (one of each per
    // reconnect). The GUIDs and names of this tool's own adapters are recorded in a
    // private list, and only their leftovers are deleted, never before a grace time
    // after the session ended and never while an adapter with that GUID or name exists.
    // - The TCP/IP key only while empty, owned by Administrators, and with no IPv6 or
    //   NetBT key left for that GUID.
    // - A profile only if its name is exactly the recorded name, it is unmanaged, has no
    //   subkeys, and Windows does not report it as connected; a signature only if it
    //   points to such a profile, or names the adapter and points to no other profile.
    // Both parts are tried on every sweep until each is finished. Errors are reported
    // and never interrupt the VPN.
    public static class AdapterLeftovers {
        public static string ListPath; // null disables recording and cleanup.
        // Settable only so the regression test can use a scratch registry tree. The
        // 64-bit view, so a 32-bit PowerShell never sees WOW6432Node under SOFTWARE.
        public static RegistryKey Root = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64);
        public static string TcpipPath = @"SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces";
        public static string Tcpip6Path = @"SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters\Interfaces";
        public static string NetBTPath = @"SYSTEM\CurrentControlSet\Services\NetBT\Parameters\Interfaces";
        public static string AdapterClassPath = @"SYSTEM\CurrentControlSet\Control\Network\{4D36E972-E325-11CE-BFC1-08002BE10318}";
        public static string NetworkProfilesPath = @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\NetworkList\Profiles";
        public static string UnmanagedSignaturesPath = @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\NetworkList\Signatures\Unmanaged";
        public static SecurityIdentifier ExpectedOwner = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        // Settable only so the regression test can stand in for Windows' list of
        // connected networks. Returns profile GUIDs; throws when it cannot tell.
        public static Func<IEnumerable<string>> ConnectedProfiles = ConnectedProfileGuids;
        // ID and name of each network adapter present. Settable only so the regression
        // test can stand in for them.
        public static Func<IEnumerable<KeyValuePair<string, string>>> Adapters = PresentAdapters;
        public static int GraceSeconds = 15;
        public static int MaxAgeDays = 7;
        static readonly Regex AdapterName = new Regex(@"^NTUT-School-VPN-[0-9a-f]{12}$");
        static readonly Regex Entry = new Regex(@"^(\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}) ([0-9]{1,18}) ([0-9]{1,18})(?: (NTUT-School-VPN-[0-9a-f]{12}))?$");
        // Name is null for entries written before 1.2.11; those get the TCP/IP part only.
        sealed class Item { public string Guid; public long Recorded; public long Ended; public string Name; }

        // Canonical "{XXXXXXXX-...}" form, or null for anything else.
        public static string Normalize(string id) {
            Guid value;
            if (id == null || !Guid.TryParseExact(id.Trim(), "B", out value)) return null;
            return value.ToString("B").ToUpperInvariant();
        }
        static IEnumerable<KeyValuePair<string, string>> PresentAdapters() {
            var adapters = new List<KeyValuePair<string, string>>();
            foreach (NetworkInterface nic in NetworkInterface.GetAllNetworkInterfaces())
                adapters.Add(new KeyValuePair<string, string>(nic.Id, nic.Name));
            return adapters;
        }
        static void LiveAdapters(HashSet<string> guids, HashSet<string> names) {
            try {
                foreach (KeyValuePair<string, string> adapter in Adapters()) {
                    string guid = Normalize(adapter.Key);
                    if (guid != null) guids.Add(guid);
                    if (adapter.Value != null) names.Add(adapter.Value);
                }
            } catch (NetworkInformationException) { }
        }
        // Records the GUID and name of this session's adapter; returns the GUID, or null
        // if the adapter was not found or the list could not be written (a later call retries).
        public static string Record(string interfaceName) {
            if (ListPath == null) return null;
            string found = null;
            try {
                foreach (KeyValuePair<string, string> adapter in Adapters())
                    if (string.Equals(adapter.Value, interfaceName, StringComparison.OrdinalIgnoreCase)) { found = Normalize(adapter.Key); break; }
            } catch (Exception) { return null; }
            if (found == null) return null;
            string guid = found;
            string name = interfaceName != null && AdapterName.IsMatch(interfaceName) ? interfaceName : null;
            try {
                bool saved = Update(delegate(List<Item> items) {
                    foreach (Item item in items) if (item.Guid == guid) { if (item.Name == null) item.Name = name; return; }
                    items.Add(new Item { Guid = guid, Recorded = DateTime.UtcNow.Ticks, Name = name });
                });
                return saved ? guid : null;
            } catch (Exception) { return null; } // Housekeeping never stops the VPN.
        }
        public static void MarkEnded(string guid) {
            if (ListPath == null || guid == null) return;
            try {
                Update(delegate(List<Item> items) {
                    foreach (Item item in items) if (item.Guid == guid) item.Ended = DateTime.UtcNow.Ticks;
                });
            } catch (Exception) { }
        }
        // Deletes the keys that qualify; returns messages for the console and log.
        public static List<string> Sweep() {
            var messages = new List<string>();
            if (ListPath == null) return messages;
            try {
                var liveGuids = new HashSet<string>();
                var liveNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                LiveAdapters(liveGuids, liveNames);
                long now = DateTime.UtcNow.Ticks;
                // Read at most once per sweep, and only when an entry needs it.
                NetworkList networkList = null;
                Func<NetworkList> loadNetworkList = delegate() {
                    if (networkList == null) {
                        networkList = NetworkList.Load();
                        if (networkList.Error != null)
                            messages.Add("[WARNING] Network list cleanup skipped this time: " + networkList.Error);
                    }
                    return networkList;
                };
                Update(delegate(List<Item> items) {
                    items.RemoveAll(delegate(Item item) { return Decide(item, liveGuids, liveNames, now, loadNetworkList, messages); });
                });
            } catch (Exception error) {
                messages.Add("[WARNING] Adapter registry cleanup skipped: " + error.Message);
            }
            return messages;
        }
        static bool KeyExists(string path) {
            try { using (RegistryKey key = Root.OpenSubKey(path, false)) return key != null; }
            catch (SecurityException) { return true; }
            catch (UnauthorizedAccessException) { return true; }
        }
        // Returns true when the entry is finished with: both parts deleted, gone, or not
        // ours to delete. A part that hit an error keeps the entry for the next sweep.
        static bool Decide(Item item, HashSet<string> liveGuids, HashSet<string> liveNames, long now,
            Func<NetworkList> networkList, List<string> messages) {
            if (now - item.Recorded > TimeSpan.FromDays(MaxAgeDays).Ticks) return true;
            if (liveGuids.Contains(item.Guid) || (item.Name != null && liveNames.Contains(item.Name)) ||
                KeyExists(AdapterClassPath + "\\" + item.Guid)) return false;
            if (item.Ended == 0) { item.Ended = now; return false; } // Ended without notice; wait the grace time.
            // Windows writes these keys around the time the adapter is removed; until the
            // grace time has passed, a missing, non-empty or differently owned key may
            // still change, so nothing is decided yet.
            if (now - item.Ended < TimeSpan.FromSeconds(GraceSeconds).Ticks) return false;
            // Independent: Windows often removes the TCP/IP key itself, and that must not
            // skip the network list, nor the other way round.
            bool tcpipDone = CleanTcpip(item, messages);
            bool listDone = item.Name == null || CleanNetworkList(item, networkList(), messages);
            return tcpipDone && listDone;
        }
        static bool CleanTcpip(Item item, List<string> messages) {
            string label = "TCP/IP registry key of an earlier VPN adapter " + item.Guid;
            try {
                using (RegistryKey key = Root.OpenSubKey(TcpipPath + "\\" + item.Guid, false)) {
                    if (key == null) return true;
                    if (key.ValueCount != 0 || key.SubKeyCount != 0) {
                        messages.Add("[VPN] Kept the " + label + ": it is not empty."); return true;
                    }
                    var owner = key.GetAccessControl(AccessControlSections.Owner).GetOwner(typeof(SecurityIdentifier)) as SecurityIdentifier;
                    if (owner == null || !owner.Equals(ExpectedOwner)) {
                        messages.Add("[VPN] Kept the " + label + ": unexpected owner " + (owner == null ? "(none)" : owner.Value) + "."); return true;
                    }
                }
                if (KeyExists(Tcpip6Path + "\\" + item.Guid) || KeyExists(NetBTPath + "\\Tcpip_" + item.Guid)) {
                    messages.Add("[VPN] Kept the " + label + ": IPv6 or NetBT settings for it still exist."); return true;
                }
                using (RegistryKey parent = Root.OpenSubKey(TcpipPath, true)) {
                    if (parent == null) return true;
                    parent.DeleteSubKey(item.Guid, false); // Not recursive: an empty key only.
                }
                messages.Add("[VPN] Removed the empty " + label + ".");
                return true;
            } catch (Exception error) {
                // Housekeeping must never stop the VPN: report, and try again later
                // until the entry expires.
                messages.Add("[WARNING] Could not check or remove the " + label + ": " + error.Message);
                return false;
            }
        }
        // NetworkList keys are owned by SYSTEM or netprofm, with full control for
        // Administrators, so no owner is checked: the exact name, Managed = 0, no
        // subkeys and "not connected" decide. Signatures go first, so a failure in
        // between never leaves a signature without its profile; the next sweep still
        // finds the rest by profile name or by FirstNetwork.
        static bool CleanNetworkList(Item item, NetworkList list, List<string> messages) {
            if (list.Error != null) return false;
            string label = "network profile of an earlier VPN adapter " + item.Name;
            bool done = true;
            var existing = new HashSet<string>();
            foreach (NetworkProfile profile in list.Profiles) if (profile.Guid != null) existing.Add(profile.Guid);
            var remove = new HashSet<string>(); // Normalized GUIDs of the profiles to delete.
            foreach (NetworkProfile profile in list.Profiles) {
                if (!string.Equals(profile.Name, item.Name, StringComparison.OrdinalIgnoreCase)) continue;
                if (profile.Guid == null) messages.Add("[VPN] Kept a " + label + ": unexpected key name " + profile.Key + ".");
                else if (!profile.Unmanaged) messages.Add("[VPN] Kept the " + label + ": it is a managed network.");
                else if (profile.SubKeys != 0) messages.Add("[VPN] Kept the " + label + ": it has subkeys.");
                else if (list.Connected.Contains(profile.Guid)) {
                    messages.Add("[VPN] Kept the " + label + " for now: Windows reports it as connected.");
                    done = false;
                } else remove.Add(profile.Guid);
            }
            // A signature of a profile to delete that cannot go keeps its profile too.
            foreach (NetworkSignature signature in list.Signatures) {
                if (signature.ProfileGuid != null && remove.Contains(signature.ProfileGuid) && signature.SubKeys != 0) {
                    remove.Remove(signature.ProfileGuid);
                    messages.Add("[VPN] Kept the " + label + ": its network signature has subkeys.");
                }
            }
            var signatures = new List<string>();
            foreach (NetworkSignature signature in list.Signatures) {
                if (signature.SubKeys != 0) continue;
                bool ofProfile = signature.ProfileGuid != null && remove.Contains(signature.ProfileGuid);
                // A signature whose profile is gone, recognised by the adapter name. One
                // that points to any other existing profile, or whose pointer cannot be
                // read, is left alone.
                bool orphan = string.Equals(signature.FirstNetwork, item.Name, StringComparison.OrdinalIgnoreCase) &&
                    (signature.ProfileGuidText == null || (signature.ProfileGuid != null && !existing.Contains(signature.ProfileGuid)));
                if (signature.ProfileGuid != null && list.Connected.Contains(signature.ProfileGuid)) continue;
                if (ofProfile || orphan) signatures.Add(signature.Key);
            }
            if (remove.Count == 0 && signatures.Count == 0) return done;
            try {
                if (signatures.Count != 0) {
                    using (RegistryKey parent = Root.OpenSubKey(UnmanagedSignaturesPath, true)) {
                        if (parent != null) foreach (string key in signatures) parent.DeleteSubKey(key, false); // Not recursive.
                    }
                }
                if (remove.Count != 0) {
                    using (RegistryKey parent = Root.OpenSubKey(NetworkProfilesPath, true)) {
                        if (parent != null) {
                            foreach (NetworkProfile profile in list.Profiles)
                                if (profile.Guid != null && remove.Contains(profile.Guid)) parent.DeleteSubKey(profile.Key, false); // Not recursive.
                        }
                    }
                }
                messages.Add("[VPN] Removed " + remove.Count + " network profile(s) and " + signatures.Count + " signature(s) of an earlier VPN adapter " + item.Name + ".");
                return done;
            } catch (Exception error) {
                messages.Add("[WARNING] Could not remove the " + label + ": " + error.Message);
                return false;
            }
        }
        sealed class NetworkProfile { public string Key, Guid, Name; public bool Unmanaged; public int SubKeys; }
        sealed class NetworkSignature { public string Key, ProfileGuidText, ProfileGuid, FirstNetwork; public int SubKeys; }
        // One read of the profiles, unmanaged signatures and connected networks. Error is
        // set when any of them could not be read; nothing is deleted then.
        sealed class NetworkList {
            public string Error;
            public HashSet<string> Connected = new HashSet<string>();
            public List<NetworkProfile> Profiles = new List<NetworkProfile>();
            public List<NetworkSignature> Signatures = new List<NetworkSignature>();
            public static NetworkList Load() {
                var list = new NetworkList();
                try {
                    IEnumerable<string> connected = ConnectedProfiles();
                    if (connected == null) throw new InvalidOperationException("Windows did not list the connected networks.");
                    foreach (string id in connected) { string guid = Normalize(id); if (guid != null) list.Connected.Add(guid); }
                    using (RegistryKey profiles = Root.OpenSubKey(NetworkProfilesPath, false)) {
                        if (profiles != null) foreach (string key in profiles.GetSubKeyNames()) {
                            using (RegistryKey profile = profiles.OpenSubKey(key, false)) {
                                if (profile == null) continue;
                                object managed = profile.GetValue("Managed");
                                list.Profiles.Add(new NetworkProfile {
                                    Key = key, Guid = Normalize(key), Name = profile.GetValue("ProfileName") as string,
                                    Unmanaged = managed == null || (managed is int && (int)managed == 0),
                                    SubKeys = profile.SubKeyCount });
                            }
                        }
                    }
                    using (RegistryKey signatures = Root.OpenSubKey(UnmanagedSignaturesPath, false)) {
                        if (signatures != null) foreach (string key in signatures.GetSubKeyNames()) {
                            using (RegistryKey signature = signatures.OpenSubKey(key, false)) {
                                if (signature == null) continue;
                                string pointer = signature.GetValue("ProfileGuid") as string;
                                list.Signatures.Add(new NetworkSignature {
                                    Key = key, ProfileGuidText = pointer, ProfileGuid = Normalize(pointer),
                                    FirstNetwork = signature.GetValue("FirstNetwork") as string, SubKeys = signature.SubKeyCount });
                            }
                        }
                    }
                } catch (Exception error) {
                    list.Error = error.Message;
                }
                return list;
            }
        }
        // Profile GUIDs of the networks Windows reports as connected, from the Network
        // List Manager. Typed COM interfaces: GetNetworkId returns a GUID, which late
        // binding through IDispatch cannot return. Every COM object is released here.
        public static IEnumerable<string> ConnectedProfileGuids() {
            const int ConnectedNetworks = 1; // NLM_ENUM_NETWORK_CONNECTED
            var ids = new List<string>();
            object manager = Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("DCB00C01-570F-4A9B-8D69-199FDBA5723B"), true));
            INetworks networks = null;
            try {
                networks = ((INetworkListManager)manager).GetNetworks(ConnectedNetworks);
                while (true) {
                    INetwork network; uint fetched;
                    int result = networks.Next(1, out network, out fetched);
                    if (result < 0) Marshal.ThrowExceptionForHR(result);
                    if (fetched == 0 || network == null) break;
                    try { ids.Add(network.GetNetworkId().ToString("B").ToUpperInvariant()); }
                    finally { Marshal.FinalReleaseComObject(network); }
                }
            } finally {
                if (networks != null) Marshal.FinalReleaseComObject(networks);
                Marshal.FinalReleaseComObject(manager);
            }
            return ids;
        }
        // Only the methods used, in their vtable order after IDispatch.
        [ComImport, Guid("DCB00000-570F-4A9B-8D69-199FDBA5723B"), InterfaceType(ComInterfaceType.InterfaceIsDual)]
        interface INetworkListManager {
            [return: MarshalAs(UnmanagedType.Interface)] INetworks GetNetworks(int flags);
        }
        [ComImport, Guid("DCB00003-570F-4A9B-8D69-199FDBA5723B"), InterfaceType(ComInterfaceType.InterfaceIsDual)]
        interface INetworks { // IEnumNetworks
            [return: MarshalAs(UnmanagedType.IUnknown)] object NewEnum();
            [PreserveSig] int Next(uint count, [MarshalAs(UnmanagedType.Interface)] out INetwork network, out uint fetched);
        }
        [ComImport, Guid("DCB00002-570F-4A9B-8D69-199FDBA5723B"), InterfaceType(ComInterfaceType.InterfaceIsDual)]
        interface INetwork {
            [return: MarshalAs(UnmanagedType.BStr)] string GetName();
            void SetName([MarshalAs(UnmanagedType.BStr)] string name);
            [return: MarshalAs(UnmanagedType.BStr)] string GetDescription();
            void SetDescription([MarshalAs(UnmanagedType.BStr)] string description);
            Guid GetNetworkId();
        }
        // Reads, changes and rewrites the list while holding it exclusively, so two
        // users' instances or a test never interleave. Returns false, leaving the list
        // as is, when it could not be read or written.
        static bool Update(Action<List<Item>> change) { lock (listGate) return UpdateLocked(change); }
        static readonly object listGate = new object(); // Record runs on another thread.
        static bool UpdateLocked(Action<List<Item>> change) {
            for (int attempt = 0; attempt < 20; attempt++) {
                try {
                    using (var stream = new System.IO.FileStream(ListPath, System.IO.FileMode.OpenOrCreate,
                        System.IO.FileAccess.ReadWrite, System.IO.FileShare.None)) {
                        var items = new List<Item>();
                        string text = new System.IO.StreamReader(stream, System.Text.Encoding.ASCII).ReadToEnd();
                        foreach (string raw in text.Split('\n')) {
                            Match m = Entry.Match(raw.Trim());
                            if (m.Success) items.Add(new Item { Guid = m.Groups[1].Value, Recorded = long.Parse(m.Groups[2].Value),
                                Ended = long.Parse(m.Groups[3].Value), Name = m.Groups[4].Success ? m.Groups[4].Value : null });
                        }
                        change(items);
                        var output = new System.Text.StringBuilder();
                        foreach (Item item in items) {
                            output.Append(item.Guid).Append(' ').Append(item.Recorded).Append(' ').Append(item.Ended);
                            if (item.Name != null) output.Append(' ').Append(item.Name);
                            output.Append("\r\n");
                        }
                        byte[] bytes = System.Text.Encoding.ASCII.GetBytes(output.ToString());
                        stream.SetLength(0);
                        stream.Position = 0;
                        stream.Write(bytes, 0, bytes.Length);
                    }
                    return true;
                } catch (System.IO.IOException) { Thread.Sleep(100); }
                catch (UnauthorizedAccessException) { return false; }
                catch (SecurityException) { return false; }
            }
            return false;
        }
    }

    // Private runtime folders. A running instance holds runtime.lock open, so a
    // later start can remove folders left by a crash or power loss without touching
    // one that is still in use.
    public static class RuntimeFolders {
        public const string LockName = "runtime.lock";
        public static System.IO.FileStream Hold(string directory) {
            return new System.IO.FileStream(System.IO.Path.Combine(directory, LockName), System.IO.FileMode.CreateNew,
                System.IO.FileAccess.ReadWrite, System.IO.FileShare.None);
        }
        static bool Busy(string path) {
            if (!System.IO.File.Exists(path)) return false;
            try {
                using (new System.IO.FileStream(path, System.IO.FileMode.Open, System.IO.FileAccess.ReadWrite, System.IO.FileShare.None)) { }
                return false;
            } catch (System.IO.IOException) { return true; }
            catch (UnauthorizedAccessException) { return true; }
        }
        // In use if its lock is held, or if its OpenConnect is running (folders from
        // versions before 1.2.7 have no lock file).
        public static bool InUse(string directory) {
            return Busy(System.IO.Path.Combine(directory, LockName)) || Busy(System.IO.Path.Combine(directory, "openconnect.exe"));
        }
        // Removes folders directly under parent whose name matches pattern, that are
        // older than minAge and not in use. Errors are ignored; returns the count removed.
        public static int CleanStale(string parent, string pattern, TimeSpan minAge) {
            int removed = 0;
            if (string.IsNullOrEmpty(parent) || !System.IO.Directory.Exists(parent)) return 0;
            var name = new Regex(pattern, RegexOptions.IgnoreCase);
            string[] folders;
            try { folders = System.IO.Directory.GetDirectories(parent); }
            catch (System.IO.IOException) { return 0; }
            catch (UnauthorizedAccessException) { return 0; }
            foreach (string folder in folders) {
                try {
                    var info = new System.IO.DirectoryInfo(folder);
                    if (!name.IsMatch(info.Name)) continue;
                    if ((info.Attributes & System.IO.FileAttributes.ReparsePoint) != 0) continue;
                    if (DateTime.UtcNow - info.CreationTimeUtc < minAge) continue;
                    if (InUse(folder)) continue;
                    System.IO.Directory.Delete(folder, true);
                    removed++;
                } catch (System.IO.IOException) { }
                catch (UnauthorizedAccessException) { }
            }
            return removed;
        }
    }

    // Console input helpers for the interactive window.
    public static class ConsoleGuard {
        const int StdInput = -10;
        const uint QuickEdit = 0x0040, ExtendedFlags = 0x0080;
        [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr GetStdHandle(int handle);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetConsoleMode(IntPtr handle, out uint mode);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetConsoleMode(IntPtr handle, uint mode);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool FlushConsoleInputBuffer(IntPtr handle);
        // Quick Edit freezes output while text is selected, and Enter pressed to leave a
        // selection can stay queued. Returns the previous mode, or -1 without a console.
        public static long DisableQuickEdit() {
            IntPtr handle = GetStdHandle(StdInput);
            uint mode;
            if (!GetConsoleMode(handle, out mode)) return -1;
            if (!SetConsoleMode(handle, (mode & ~QuickEdit) | ExtendedFlags)) return -1;
            return mode;
        }
        public static void RestoreMode(long mode) {
            if (mode >= 0) SetConsoleMode(GetStdHandle(StdInput), (uint)mode | ExtendedFlags);
        }
        // Drop every key typed earlier, so a stale Enter cannot answer a later prompt.
        public static bool FlushInput() {
            return FlushConsoleInputBuffer(GetStdHandle(StdInput));
        }
    }
}

namespace NtutVpn {
    internal sealed class ChildJob : IDisposable {
        IntPtr handle;
        [StructLayout(LayoutKind.Sequential)] struct BasicLimits {
            public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass, SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)] struct IoCounters {
            public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
            public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
        }
        [StructLayout(LayoutKind.Sequential)] struct ExtendedLimits {
            public BasicLimits BasicLimitInformation;
            public IoCounters IoInfo;
            public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint length);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
        public ChildJob() {
            handle = CreateJobObject(IntPtr.Zero, null);
            if (handle == IntPtr.Zero) throw new Win32Exception();
            var limits = new ExtendedLimits();
            limits.BasicLimitInformation.LimitFlags = 0x2000; // KILL_ON_JOB_CLOSE, only our child tree.
            int size = Marshal.SizeOf(limits);
            IntPtr ptr = Marshal.AllocHGlobal(size);
            try {
                Marshal.StructureToPtr(limits, ptr, false);
                if (!SetInformationJobObject(handle, 9, ptr, (uint)size)) throw new Win32Exception();
            } catch { Dispose(); throw; }
            finally { Marshal.FreeHGlobal(ptr); }
        }
        public void Assign(Process process) {
            if (!AssignProcessToJobObject(handle, process.Handle)) throw new Win32Exception();
        }
        public void Dispose() {
            if (handle != IntPtr.Zero) { CloseHandle(handle); handle = IntPtr.Zero; }
        }
    }
}
