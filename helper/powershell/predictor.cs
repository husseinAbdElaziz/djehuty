// The C# part of the PowerShell plugin: it talks to the daemon.
// scripts/predictor.sh compiles it, and the result goes inside djehuty.exe.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Management.Automation.Subsystem.Prediction;

[assembly: AssemblyTitle("Djehuty suggestions for PowerShell")]
[assembly: AssemblyProduct("Djehuty")]
[assembly: AssemblyCompany("The Djehuty authors")]
[assembly: AssemblyCopyright("Copyright (c) 2026 The Djehuty authors. MIT License.")]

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
        string lastError = "";
        Task jobs = Task.CompletedTask;

        // What the last answer was for, and the counts of this line for "djehuty stats".
        readonly object counts = new object();
        uint shownId;
        string shownInput = "", shownLine = "", shownSource = "";
        readonly Dictionary<string, int> took = new Dictionary<string, int>();

        volatile Rows rows;

        /// The folder of the shell, with "/".
        public volatile string Folder = "";
        /// True while Ctrl-G waits for the model.
        public volatile bool Paused;
        internal Menu Menu;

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
            Menu?.Back();
            string[] f = AskFor(input, token, out uint id);
            if (f == null) return default;

            var list = new List<PredictiveSuggestion>();
            var seen = new HashSet<string> { input };
            string ghost = Unescape(f[2]);
            if (ghost.Length > 0) Add(list, seen, input + ghost, "");
            lock (counts)
            {
                shownId = id;
                shownInput = input;
                shownLine = input + ghost;
                shownSource = f[3];
                if (list.Count > 0) took.TryAdd(f[3], 0);
            }
            // Without the list, PSReadLine shows the first row as grey text, even when it's only a guess.
            Rows menu = rows;
            if (menu != null && menu.Input == input && ShowsList())
            {
                foreach (string[] row in menu.List)
                {
                    if (list.Count == MaxRows) break;
                    Add(list, seen, menu.Head + row[1], row[3]);
                }
            }
            return list.Count > 0 ? new SuggestionPackage(id, list) : default;
        }

        /// Asks the daemon about this line, and keeps the menu.
        string[] AskFor(string input, CancellationToken token, out uint id)
        {
            lock (gate)
            {
                id = ++seq;
                // Waited too long for the lock, so nobody reads this answer.
                if (token.IsCancellationRequested) return null;
                string[] f = Ask(id, "s\t" + id + "\t" + Escape(Folder) + "\t" + Escape(input) + "\t\t" + Environment.ProcessId + "\tpt");
                if (f != null) rows = new Rows(input, f);
                return f;
            }
        }

        /// The menu for this line, or null.
        internal Rows RowsFor(string input)
        {
            if (rows?.Input != input)
            {
                // PSReadLine doesn't ask again while you type along with the grey text.
                Task.Run(() =>
                {
                    lock (gate) { if (rows?.Input != input) AskFor(input, default, out _); }
                }).Wait(20);
            }
            Rows found = rows;
            return found?.Input == input && found.List.Count > 0 ? found : null;
        }

        internal void ForgetRows() => rows = null;

        internal string Ghost(string input)
        {
            lock (counts) return shownLine.Length > input.Length && shownLine.StartsWith(input, StringComparison.Ordinal) ? shownLine.Substring(input.Length) : "";
        }

        internal string Source()
        {
            lock (counts) return shownSource;
        }

        internal sealed class Rows
        {
            /// The line, and its part before the word that a row replaces.
            public readonly string Input, Head;
            public readonly bool TabSuggests, TabWord;
            /// What Tab adds with "word": the rest of the word.
            public readonly string Next = "";
            /// Kind, text, label and description of each row.
            public readonly List<string[]> List = new List<string[]>();

            public Rows(string input, string[] f)
            {
                Input = Head = input;
                TabSuggests = f.Length > 4 && f[4] == "pt";
                TabWord = f.Length > 4 && f[4].StartsWith("pw", StringComparison.Ordinal);
                if (TabWord) Next = Unescape(f[4].Substring(2));
                if (f.Length < 7) return;
                // The daemon counts bytes.
                byte[] bytes = Utf8.GetBytes(input);
                Head = Utf8.GetString(bytes, 0, Math.Max(bytes.Length - int.Parse(f[5]), 0));
                for (int i = 6; i < f.Length; i++)
                {
                    string[] row = f[i].Split('\u0002');
                    if (row.Length != 4) continue;
                    for (int j = 0; j < 4; j++) row[j] = Unescape(row[j]);
                    if (!row[1].Contains('\n')) List.Add(row);
                }
            }
        }

        static void Add(List<PredictiveSuggestion> list, HashSet<string> seen, string line, string tip)
        {
            if (line.Contains('\n') || !seen.Add(line)) return;
            list.Add(tip.Length > 0 ? new PredictiveSuggestion(line, tip) : new PredictiveSuggestion(line));
        }

        /// True after F2, when PSReadLine shows its own list.
        internal bool ShowsList()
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
                Count(shownLine.StartsWith(line, StringComparison.Ordinal) ? shownSource : "list", line.Length - shownInput.Length);
            }
        }

        /// Counts the letters you didn't have to type.
        internal void Count(string source, int letters)
        {
            lock (counts)
            {
                took.TryGetValue(source, out int before);
                took[source] = before + Math.Max(letters, 0);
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

        /// Why this window gets no suggestions, for "djehuty doctor". Empty when it does.
        public string Check()
        {
            Start();
            long ms = 0;
            // The first answer can be slow, so only the last one counts.
            for (int i = 0; i < 3; i++)
            {
                var watch = Stopwatch.StartNew();
                if (AskFor("git ", default, out _) == null) return "No answer from the daemon" + lastError;
                ms = watch.ElapsedMilliseconds;
            }
            return ms < 20 ? "" : "An answer takes " + ms + " ms, and PowerShell waits only 20.";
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
            catch (SocketException e)
            {
                Close();
                lastError = ": " + e.Message;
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
