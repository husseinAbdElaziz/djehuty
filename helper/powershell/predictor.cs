// The C# part of the PowerShell plugin: it talks to the daemon.
// scripts/predictor.sh compiles it, and the result goes inside djehuty.exe.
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
