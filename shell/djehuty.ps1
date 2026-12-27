# Djehuty for PowerShell 7.4 or newer. "djehuty init" adds it to your profile.
#
#   Right arrow  accept the grey text
#   Alt-F        accept one word of it
#   F2           show the suggestions as a list
#   Ctrl-G       turn what you typed into a command
#
# PSReadLine draws the text. It asks the class below for it on every key press.
if (-not $global:_dj -and $PSVersionTable.PSVersion -ge [version]'7.4' -and (Get-Module PSReadLine) -and
    $ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage' -and
    (Get-Command djehuty -CommandType Application -ErrorAction Ignore)) {

$global:_dj = @{
    Program = @(Get-Command djehuty -CommandType Application)[0].Source
    Prompt  = $function:prompt
    Id      = (Get-History -Count 1).Id   # the last command we saw
    Last    = ''                          # its text and exit code, for "djehuty explain"
    Exit    = 0
    Folder  = ''                          # the folder the next command runs in
}

& {
    $code = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Management.Automation.Subsystem.Prediction;

namespace Djehuty
{
    public sealed class Predictor : ICommandPredictor
    {
        // After this many milliseconds the connection is broken. PSReadLine itself waits 20.
        const int GiveUp = 500;
        const int MaxRows = 10;
        static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);

        readonly string program, socketPath, histfile;
        readonly MethodInfo options;
        // Guards the connection. PSReadLine can ask again before the last answer is there.
        readonly object gate = new object();
        Socket socket;
        StreamReader reader;
        uint seq;
        long retryAt;
        Task jobs = Task.CompletedTask;

        // What the last answer was for, and the counts of this line for "djehuty stats".
        readonly object counts = new object();
        uint shownId;
        string shownInput = "", shownLine = "", shownSource = "";
        readonly Dictionary<string, int> took = new Dictionary<string, int>();

        /// The folder of the shell, with "/".
        public volatile string Folder = "";
        /// True while Ctrl-G waits for the model.
        public volatile bool Paused;

        public Guid Id { get; } = new Guid("6f0c3a52-8f5e-4b0e-9d43-2f1f6f3f7a11");
        public string Name => "Djehuty";
        public string Description => "Suggestions from your history, your files and your tools";

        public Predictor(string program, string socketPath, string histfile, Type readLine)
        {
            this.program = program;
            this.socketPath = socketPath;
            this.histfile = histfile;
            options = readLine.GetMethod("GetOptions");
        }

        public SuggestionPackage GetSuggestion(PredictionClient client, PredictionContext context, CancellationToken token)
        {
            string input = context.InputAst.Extent.Text;
            if (Paused || input.Length == 0 || input.Length > 4000 || input.Contains('\n')) return default;
            string[] f;
            uint id;
            lock (gate)
            {
                // Waited too long for the lock, so nobody reads this answer.
                if (token.IsCancellationRequested) return default;
                id = ++seq;
                f = Ask(id, "s\t" + id + "\t" + Escape(Folder) + "\t" + Escape(input) + "\t\t" + Environment.ProcessId + "\tp");
            }
            if (f == null) return default;

            var rows = new List<PredictiveSuggestion>();
            var seen = new HashSet<string> { input };
            string ghost = Unescape(f[2]);
            if (ghost.Length > 0) Add(rows, seen, input + ghost, "");
            lock (counts)
            {
                shownId = id;
                shownInput = input;
                shownLine = input + ghost;
                shownSource = f[3];
                if (rows.Count > 0) took.TryAdd(f[3], 0);
            }
            // Without the list, PSReadLine shows the first row as grey text, even when it's only a guess.
            if (f.Length > 6 && ShowsList())
            {
                byte[] bytes = Utf8.GetBytes(input);
                int word = int.Parse(f[5]);
                string head = Utf8.GetString(bytes, 0, Math.Max(bytes.Length - word, 0));
                for (int i = 6; i < f.Length && rows.Count < MaxRows; i++)
                {
                    // Kind, text, label and description.
                    string[] row = f[i].Split('\u0002');
                    if (row.Length == 4) Add(rows, seen, head + Unescape(row[1]), Unescape(row[3]));
                }
            }
            return rows.Count > 0 ? new SuggestionPackage(id, rows) : default;
        }

        static void Add(List<PredictiveSuggestion> rows, HashSet<string> seen, string line, string tip)
        {
            if (line.Contains('\n') || !seen.Add(line)) return;
            rows.Add(tip.Length > 0 ? new PredictiveSuggestion(line, tip) : new PredictiveSuggestion(line));
        }

        bool ShowsList()
        {
            object o = options.Invoke(null, null);
            return o.GetType().GetProperty("PredictionViewStyle").GetValue(o).ToString() == "ListView";
        }

        public bool CanAcceptFeedback(PredictionClient client, PredictorFeedbackKind kind) => kind == PredictorFeedbackKind.SuggestionAccepted;

        public void OnSuggestionAccepted(PredictionClient client, uint session, string line)
        {
            lock (counts)
            {
                if (session != shownId || line.Length <= shownInput.Length) return;
                string source = shownLine.StartsWith(line, StringComparison.Ordinal) ? shownSource : "list";
                took.TryGetValue(source, out int before);
                took[source] = before + line.Length - shownInput.Length;
            }
        }

        public void OnSuggestionDisplayed(PredictionClient client, uint session, int countOrIndex) { }
        public void OnCommandLineAccepted(PredictionClient client, IReadOnlyList<string> history) { }
        public void OnCommandLineExecuted(PredictionClient client, string commandLine, bool success) { }

        /// Tells the daemon what ran. In the background, so the prompt doesn't wait.
        public void Record(int exit, string folder, string command)
        {
            var list = new List<string>();
            lock (counts)
            {
                foreach (var t in took) list.Add(t.Key + ":1:" + t.Value);
                took.Clear();
            }
            string text = "k\t" + command.Length + "\t" + string.Join(",", list) + "\n" +
                "x\t" + exit + "\t" + Escape(folder) + "\t" + Escape(command) + "\t" + Environment.ProcessId + "\n";
            // One after the other, so the commands stay in order.
            jobs = jobs.ContinueWith(_ =>
            {
                if (Send(text)) return;
                Start();
                Send(text);
            }, TaskScheduler.Default);
        }

        /// Starts the daemon if there's none, and tells it where the history of PowerShell is.
        public void Start()
        {
            try
            {
                var info = new ProcessStartInfo(program) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
                info.ArgumentList.Add("daemon");
                info.ArgumentList.Add("start");
                info.Environment["DJEHUTY_PS_HISTFILE"] = histfile;
                using (var p = Process.Start(info)) p.WaitForExit(5000);
            }
            catch (Exception) { }
            retryAt = 0;
        }

        public void StartInBackground() => jobs = jobs.ContinueWith(_ => Start(), TaskScheduler.Default);

        /// Waits for the background work. For the tests.
        public void Wait() => jobs.Wait(10000);

        bool Send(string text)
        {
            lock (gate)
            {
                // The daemon remembers the project of a folder per connection, so take a new one after each command.
                Close();
                retryAt = 0;
                return Write(text);
            }
        }

        /// The fields of the answer, or null.
        string[] Ask(uint id, string line)
        {
            if (!Write(line + "\n")) return null;
            try
            {
                string start = "s\t" + id + "\t";
                while (true)
                {
                    string answer = reader.ReadLine();
                    if (answer == null) break;
                    // An older line can still get a late answer from the model. Skip it.
                    if (!answer.StartsWith(start, StringComparison.Ordinal)) continue;
                    string[] f = answer.Split('\t');
                    return f.Length >= 5 ? f : null;
                }
            }
            catch (IOException) { }
            Close();
            return null;
        }

        bool Write(string text)
        {
            try
            {
                if (socket == null)
                {
                    if (Environment.TickCount64 < retryAt) return false;
                    var s = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified) { ReceiveTimeout = GiveUp, SendTimeout = GiveUp };
                    try { s.Connect(new UnixDomainSocketEndPoint(socketPath)); }
                    catch { s.Dispose(); throw; }
                    socket = s;
                    reader = new StreamReader(new NetworkStream(s), Utf8);
                }
                byte[] bytes = Utf8.GetBytes(text);
                for (int sent = 0; sent < bytes.Length;) sent += socket.Send(bytes, sent, bytes.Length - sent, SocketFlags.None);
                return true;
            }
            catch (SocketException)
            {
                Close();
                // Don't try again on every key press.
                retryAt = Environment.TickCount64 + 1000;
                return false;
            }
        }

        void Close()
        {
            if (socket != null) socket.Dispose();
            socket = null;
            reader = null;
        }

        // The same rules as in src/wire.zig.
        static string Escape(string s) => s.Replace("\\", "\\\\").Replace("\t", "\\t").Replace("\r", "").Replace("\n", "\\n");

        static string Unescape(string s)
        {
            if (!s.Contains('\\')) return s;
            var b = new StringBuilder(s.Length);
            for (int i = 0; i < s.Length; i++)
            {
                if (s[i] != '\\' || i + 1 == s.Length) { b.Append(s[i]); continue; }
                char c = s[++i];
                if (c == 't') b.Append('\t');
                else if (c == 'n') b.Append('\n');
                else if (c == '\\') b.Append('\\');
                else b.Append('\\').Append(c);
            }
            return b.ToString();
        }
    }
}
'@
    # Keep the folder the same as in src/paths.zig.
    $dir = "$env:LOCALAPPDATA/djehuty"
    # Compiling takes a second, so do it once and keep the file.
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($code))).Substring(0, 12)
    $name = "predictor-$($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)-"
    $dll = "$dir/$name$hash.dll"
    try {
        if (-not (Test-Path -LiteralPath $dll)) {
            $null = New-Item -ItemType Directory -Force $dir
            # Files of older versions. One that's still in use stays.
            Remove-Item "$dir/$name*.dll" -ErrorAction Ignore
            # Under another name first, because two shells can start at the same time.
            $new = "$dir/$name$hash-$PID.dll"
            Add-Type -TypeDefinition $code -OutputAssembly $new -OutputType Library
            Move-Item -LiteralPath $new $dll -Force -ErrorAction Ignore
        }
        Add-Type -LiteralPath $dll
        $global:_dj.Predictor = [Djehuty.Predictor]::new($global:_dj.Program, [IO.Path]::GetFullPath("$dir/daemon.sock"),
            (Get-PSReadLineOption).HistorySavePath, [Microsoft.PowerShell.PSConsoleReadLine])
        [System.Management.Automation.Subsystem.SubsystemManager]::RegisterSubsystem(
            [System.Management.Automation.Subsystem.SubsystemKind]::CommandPredictor, $global:_dj.Predictor)
        # Only "Plugin", because our history already has the lines of PSReadLine.
        # A program that reads the output of PowerShell has no terminal, so there's nothing to draw.
        if (-not [Console]::IsOutputRedirected) { Set-PSReadLineOption -PredictionSource Plugin }
    } catch {
        Write-Warning "djehuty: no suggestions in this window: $_"
    }
}

# Runs before each prompt. Sends the last command to the daemon.
function global:prompt {
    $ok = $?
    $dj = $global:_dj
    $last = Get-History -Count 1
    if ($last -and $last.Id -ne $dj.Id) {
        $dj.Id = $last.Id
        $dj.Last = $last.CommandLine
        $dj.Exit = if ($ok) { 0 } elseif ($global:LASTEXITCODE) { $global:LASTEXITCODE } else { 1 }
        $err = if (-not $ok -and $global:Error.Count) { $global:Error[0] }
        # The daemon forgets 127, a typo.
        if ($err.FullyQualifiedErrorId -eq 'CommandNotFoundException' -and $err.InvocationInfo.HistoryId -eq $last.Id) { $dj.Exit = 127 }
        # PSReadLine doesn't save a line with a password in it, and neither do we.
        $saves = (Get-PSReadLineOption).AddToHistoryHandler
        if ($dj.Predictor -and (-not $saves -or "$($saves.Invoke($dj.Last))" -in 'True', 'MemoryAndFile')) {
            $dj.Predictor.Record($dj.Exit, $dj.Folder, $dj.Last)
        }
    }
    # Not in places like the registry (HKLM:), because they have no files.
    $here = $ExecutionContext.SessionState.Path.CurrentLocation
    $dj.Folder = if ($here.Provider.Name -eq 'FileSystem') { $here.ProviderPath.Replace('\', '/') } else { '' }
    if ($dj.Predictor) { $dj.Predictor.Folder = $dj.Folder }
    # Your own prompt can look at $?, so set it back.
    if (-not $ok) { Write-Error 'failed' -ErrorAction Ignore }
    & $dj.Prompt
}

# Tells djehuty the last command.
function global:djehuty {
    $env:DJEHUTY_LAST_CMD = $global:_dj.Last
    $env:DJEHUTY_LAST_EXIT = $global:_dj.Exit
    $env:DJEHUTY_PWSH = [Environment]::ProcessPath
    try {
        if ($MyInvocation.ExpectingInput) { $input | & $global:_dj.Program @args } else { & $global:_dj.Program @args }
    } finally {
        Remove-Item Env:DJEHUTY_LAST_CMD, Env:DJEHUTY_LAST_EXIT, Env:DJEHUTY_PWSH -ErrorAction Ignore
    }
}

# Ctrl-G. Puts the command on the line, but never runs it.
Set-PSReadLineKeyHandler -Chord ($env:DJEHUTY_TRANSLATE_KEY ? $env:DJEHUTY_TRANSLATE_KEY : 'Ctrl+g') `
    -BriefDescription DjehutyTranslate -Description 'Turn what you typed into a command' -ScriptBlock {
    $line = ''
    $at = 0
    [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$at)
    if (-not $line.Trim()) { return }
    $dj = $global:_dj
    $code = $global:LASTEXITCODE
    $encoding = [Console]::OutputEncoding
    if ($dj.Predictor) { $dj.Predictor.Paused = $true }
    try {
        [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $line.Length, "$line   # djehuty: thinking...")
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        # Piped, because other users can see the arguments of a program.
        $out = ($line | & $dj.Program cmd 2>&1 | Out-String).Trim()
        $worked = $global:LASTEXITCODE -eq 0
        # Drop the keys typed while waiting. An Enter would run a command you didn't read.
        while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) }
    } finally {
        [Console]::OutputEncoding = $encoding
        $global:LASTEXITCODE = $code
        if ($dj.Predictor) { $dj.Predictor.Paused = $false }
        $now = ''
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$now, [ref]$at)
        [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $now.Length, $(if ($worked) { $out } else { $line }))
    }
    if (-not $worked) {
        [Console]::Write("`n" + $(if ($out) { $out } else { 'djehuty: no answer' }) + "`n")
        # A new prompt under the message.
        [Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt($null, [Console]::CursorTop)
    }
}

# With the Emacs keys, Alt-F already does this.
if (-not (Get-PSReadLineKeyHandler -Chord 'Alt+f')) { Set-PSReadLineKeyHandler -Chord 'Alt+f' -Function AcceptNextSuggestionWord }

if ($global:_dj.Predictor) { $global:_dj.Predictor.StartInBackground() }

}
