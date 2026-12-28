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

        // The menu of the newest answer.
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

        /// The grey text after this line.
        internal string Ghost(string input)
        {
            lock (counts) return shownLine.Length > input.Length && shownLine.StartsWith(input, StringComparison.Ordinal) ? shownLine.Substring(input.Length) : "";
        }

        /// Where that text came from.
        internal string Source()
        {
            lock (counts) return shownSource;
        }

        /// The menu of one answer.
        internal sealed class Rows
        {
            /// The line, and its part before the word that a row replaces.
            public readonly string Input, Head;
            /// suggest.tab in the config is "suggest", or "word".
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

    /// The menu under the line, the same one as in zsh.
    /// PSReadLine has no place for it, so we draw it right after PSReadLine drew the line.
    public sealed class Menu
    {
        /// PSReadLine does all its reading and writing through one object. This one sits in front of it.
        public class Hook : DispatchProxy
        {
            internal object Real;
            internal Menu Menu;

            protected override object Invoke(MethodInfo m, object[] args)
            {
                // The last thing PSReadLine does after it drew the line.
                if (m.Name == "set_CursorVisible" && (bool)args[0]) Menu.Draw();
                object result = m.Invoke(Real, BindingFlags.DoNotWrapExceptions, null, args, null);
                return m.Name == "ReadKey" ? Menu.Key((ConsoleKeyInfo)result) : result;
            }
        }

        delegate void GetLine(out string text, out int cursor);

        // The keys of the open menu. PSReadLine gets Ctrl-Alt-Shift-F20 to F24 for them, and runs "Press".
        // With a closed menu your own keys stay as they are.
        static readonly ConsoleKey[] Keys = { ConsoleKey.Tab, ConsoleKey.Enter, ConsoleKey.DownArrow, ConsoleKey.UpArrow, ConsoleKey.Escape };
        static readonly string[] Usual = { "TabCompleteNext", "AcceptLine", "NextHistory", "PreviousHistory", null };

        readonly Predictor predictor;
        readonly Type readLine;
        readonly object line;
        readonly FieldInfo firstRow;
        readonly GetLine getLine;
        readonly MethodInfo replace, setKeys;

        // What's on the screen now.
        Predictor.Rows rows;
        int drawn, top, left, below;
        int picked;                 // 0 means none
        int nameWidth, aboutWidth;  // the box doesn't get narrower while you type a word
        // Esc closed it, until the next command line.
        bool hidden;
        // PSReadLine shows something else, like Ctrl-R. It's over when it asks for suggestions again.
        volatile bool away;
        // The last key was Enter or Ctrl-C, or it moved in the history.
        volatile bool leaves, walks;
        bool broken;

        readonly int maxRows = Number("DJEHUTY_MENU_ROWS", 8);
        readonly int back = Number("DJEHUTY_MENU_BG", 236), fore = Number("DJEHUTY_MENU_FG", 252), dim = Number("DJEHUTY_MENU_DIM", 245);
        readonly int match = Number("DJEHUTY_MENU_MATCH", 222);
        readonly int pickedBack = Number("DJEHUTY_MENU_SELECTED_BG", 61), pickedFore = Number("DJEHUTY_MENU_SELECTED_FG", 255);

        static int Number(string name, int usual) => int.TryParse(Environment.GetEnvironmentVariable(name), out int n) && n >= 0 && n < 256 ? n : usual;

        /// Null when this PSReadLine is different inside. Then there's still the grey text, and the list on F2.
        public static Menu Open(Predictor predictor, Type readLine)
        {
            const BindingFlags hidden = BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance;
            object line = readLine.GetField("_singleton", hidden)?.GetValue(null);
            FieldInfo console = readLine.GetField("_console", hidden), firstRow = readLine.GetField("_initialY", hidden);
            if (line == null || console == null || firstRow?.FieldType != typeof(int) || !console.FieldType.IsInterface) return null;
            var menu = new Menu(predictor, readLine, line, firstRow);
            menu.NewLine();
            var hook = (Hook)DispatchProxy.Create(console.FieldType, typeof(Hook));
            hook.Real = console.GetValue(line);
            hook.Menu = menu;
            console.SetValue(line, hook);
            predictor.Menu = menu;
            return menu;
        }

        Menu(Predictor predictor, Type readLine, object line, FieldInfo firstRow)
        {
            this.predictor = predictor;
            this.readLine = readLine;
            this.line = line;
            this.firstRow = firstRow;
            getLine = readLine.GetMethod("GetBufferState", new[] { typeof(string).MakeByRefType(), typeof(int).MakeByRefType() }).CreateDelegate<GetLine>();
            replace = readLine.GetMethod("Replace");
            setKeys = readLine.GetMethod("SetKeyHandler", new[] { typeof(string[]), typeof(Action<ConsoleKeyInfo?, object>), typeof(string), typeof(string) });
        }

        /// Call it before each prompt.
        public void NewLine()
        {
            predictor.ForgetRows();
            rows = null;
            drawn = picked = top = 0;
            hidden = away = leaves = walks = false;
            // Each time, because "Set-PSReadLineOption -EditMode" throws our keys away.
            var chords = new string[Keys.Length];
            for (int i = 0; i < chords.Length; i++) chords[i] = "Ctrl+Alt+Shift+F" + (20 + i);
            setKeys.Invoke(null, new object[] { chords, (Action<ConsoleKeyInfo?, object>)Press, "DjehutyMenu", "Keys of the djehuty menu" });
        }

        /// PSReadLine asked for suggestions, so it's back at the line.
        internal void Back() => away = false;

        /// Sees each key before PSReadLine does.
        ConsoleKeyInfo Key(ConsoleKeyInfo k)
        {
            if (broken) return k;
            bool plain = k.Modifiers == 0;
            var mods = k.Modifiers & (ConsoleModifiers.Control | ConsoleModifiers.Alt);
            leaves = walks = false;
            if (plain && drawn > 0)
            {
                int i = Array.IndexOf(Keys, k.Key);
                // Enter and Tab only pick a row after you moved to one. Up on the first row goes back to typing.
                if (i >= 0 && (picked > 0 || !NeedsPick(k.Key)))
                    return new ConsoleKeyInfo('\0', ConsoleKey.F20 + i, true, true, true);
            }
            // AltGr is Ctrl and Alt together, and it types letters like "@".
            bool types = k.KeyChar >= ' ' && k.KeyChar != '\x7f' && (mods == 0 || mods == (ConsoleModifiers.Control | ConsoleModifiers.Alt));
            bool accepts = plain && (k.Key == ConsoleKey.RightArrow || k.Key == ConsoleKey.End) || k.Key == ConsoleKey.F && mods == ConsoleModifiers.Alt;
            // The menu stays, and changes after PSReadLine drew the new line.
            if (types || accepts || plain && k.Key == ConsoleKey.Backspace) return k;
            leaves = k.Key == ConsoleKey.Enter || k.Key == ConsoleKey.C && mods == ConsoleModifiers.Control;
            walks = plain && (k.Key == ConsoleKey.UpArrow || k.Key == ConsoleKey.DownArrow);
            // These only move the cursor or change the line. Any other key can open something else.
            bool edits = plain && (k.Key == ConsoleKey.LeftArrow || k.Key == ConsoleKey.Home || k.Key == ConsoleKey.Delete) ||
                mods == ConsoleModifiers.Control && (k.Key == ConsoleKey.Backspace || "AEFHKLUVWXYZ".Contains((char)k.Key));
            if (!walks && !edits) away = true;
            Safely(Erase);
            return k;
        }

        /// True for a key that does its usual job until you moved to a row.
        bool NeedsPick(ConsoleKey k) => k == ConsoleKey.Enter || k == ConsoleKey.UpArrow || k == ConsoleKey.Tab && rows?.TabSuggests != true && rows?.TabWord != true;

        /// Runs a key of the open menu.
        void Press(ConsoleKeyInfo? key, object arg)
        {
            int i = key.HasValue ? key.Value.Key - ConsoleKey.F20 : -1;
            if (i < 0 || i >= Keys.Length) return;
            ConsoleKey k = Keys[i];
            if (drawn == 0 || picked == 0 && NeedsPick(k))
            {
                // You typed fast, and the menu closed before this key had its turn.
                if (Usual[i] != null) readLine.GetMethod(Usual[i]).Invoke(null, new object[] { null, null });
                return;
            }
            if (k == ConsoleKey.Tab && picked == 0 && rows.TabWord)
            {
                if (rows.Next.Length > 0)
                {
                    predictor.Count(predictor.Ghost(rows.Input).Length > 0 ? predictor.Source() : "list", rows.Next.TrimEnd().Length);
                    replace.Invoke(null, new object[] { rows.Input.Length, 0, rows.Next, null, null });
                    return;
                }
                // No word yet, so go to the first row. The next Tab takes it.
                picked = 1;
                Safely(Paint);
                return;
            }
            if (k == ConsoleKey.Tab || k == ConsoleKey.Enter)
            {
                int word = rows.Input.Length - rows.Head.Length;
                int row = Math.Max(picked, 1) - 1;
                string ghost = predictor.Ghost(rows.Input);
                if (picked == 0 && ghost.Length > 0)
                {
                    // Take the grey text.
                    // When a row says the same, take the row: it also adds the space.
                    string whole = rows.Input.Substring(rows.Head.Length) + ghost;
                    row = rows.List.FindIndex(r => r[1] == whole);
                    if (row < 0)
                    {
                        predictor.Count(predictor.Source(), ghost.Length);
                        replace.Invoke(null, new object[] { rows.Input.Length, 0, ghost, null, null });
                        return;
                    }
                }
                string text = rows.List[row][1];
                predictor.Count("list", text.Length - word);
                // No space after a folder or "--flag=", because more text comes right after it.
                if (!text.EndsWith('/') && !text.EndsWith('\\') && !text.EndsWith('=')) text += " ";
                replace.Invoke(null, new object[] { rows.Head.Length, word, text, null, null });
                return;
            }
            if (k == ConsoleKey.Escape) hidden = true;
            else picked = k == ConsoleKey.DownArrow ? picked % rows.List.Count + 1 : picked - 1;
            Safely(hidden ? Erase : Paint);
        }

        /// Shows the menu for the line that PSReadLine just drew.
        void Draw() => Safely(() =>
        {
            getLine(out string text, out int cursor);
            bool wanted = !hidden && !away && !leaves && !walks && !predictor.Paused && cursor == text.Length && cursor <= 4000 &&
                text.Trim().Length > 0 && !text.Contains('\n') && !predictor.ShowsList();
            Predictor.Rows now = wanted ? predictor.RowsFor(text) : null;
            if (now == null && drawn == 0) return;
            if (now != rows)
            {
                // A new word, so the box can change its size.
                if (now?.Head != rows?.Head) nameWidth = aboutWidth = 0;
                rows = now;
                picked = top = 0;
            }
            Paint();
        });

        /// One row looks like this:   ▌▸ src/        folder ▐
        ///                            | |  |           |     +- scroll bar
        ///                            | |  name        description
        ///                            | icon
        ///                            mark of the picked row
        void Paint()
        {
            (int x, int y) = Console.GetCursorPosition();
            int width = Math.Min(Console.BufferWidth, Console.WindowWidth), height = Console.BufferHeight;
            int first = (int)firstRow.GetValue(line);
            // Long grey text goes on in the next lines, and the menu comes after it.
            int end = x + (rows == null ? 0 : Cells(predictor.Ghost(rows.Input)));
            left = x;
            below = end / width;

            int count = rows == null ? 0 : rows.List.Count;
            // Keep the start of the line on the screen.
            int n = Math.Min(Math.Min(count, maxRows), Math.Min(Console.WindowHeight - 3, height - 1 - (y + below - first)));
            int room = width - 2;
            if (n < 1 || room < 16) { Erase(); return; }

            if (picked > 0 && picked <= top) top = picked - 1;
            if (picked > top + n) top = picked - n;
            top = Math.Min(top, count - n);
            for (int i = top; i < top + n; i++)
            {
                nameWidth = Math.Max(nameWidth, Cells(Label(rows.List[i])));
                aboutWidth = Math.Max(aboutWidth, Cells(rows.List[i][3]));
            }
            nameWidth = Math.Min(nameWidth, Math.Min(44, room - 5));
            // 3 cells in front of the name, 2 after it, and the scroll bar.
            aboutWidth = Math.Min(aboutWidth, room - nameWidth - 6);
            if (aboutWidth < 4) aboutWidth = 0;
            int gap = aboutWidth > 0 ? 2 : 0;
            int box = 3 + nameWidth + gap + aboutWidth + 1;
            string word = rows.Input.Substring(rows.Head.Length);
            // Under the word you type.
            int indent = Math.Max(Math.Min(x - Cells(word) - 3, width - 1 - box), 0);

            // The scroll bar shows where we are in the whole list.
            int size = Math.Max(n * n / count, 1);
            int bar = count > n ? top * (n - size) / (count - n) : -size;

            var b = new StringBuilder("\x1b[?25l");
            GoToEnd(b, end, width, y > first);
            for (int i = top; i < top + n; i++)
            {
                string[] row = rows.List[i];
                bool on = i + 1 == picked;
                string color = "\x1b[0;48;5;" + (on ? pickedBack : back) + ";38;5;";
                string text = color + (on ? pickedFore : fore) + "m";
                string label = Fit(Label(row), nameWidth);
                int typed = Matches(label, row[0], word);
                (char icon, int iconColor) = Icon(row[0]);
                b.Append("\n\r").Append(' ', indent);
                b.Append(color).Append(match).Append('m').Append(on ? '▌' : ' ');
                // Some terminals draw some icons two cells wide, so go to the right place after it.
                b.Append(color).Append(iconColor).Append('m').Append(icon).Append("\x1b[").Append(indent + 3).Append('G').Append(text).Append(' ');
                b.Append(color).Append(match).Append(";1m").Append(label, 0, typed).Append(text).Append(label, typed, label.Length - typed);
                b.Append(color).Append(on ? pickedFore : dim).Append('m').Append(' ', gap).Append(Fit(row[3], aboutWidth));
                b.Append(i - top >= bar && i - top < bar + size ? '▐' : ' ').Append("\x1b[0m\x1b[K");
            }
            // Rows of a longer menu before this one.
            b.Append("\x1b[J");
            GoBack(b, below + n);
            Write(b);
            drawn = n;
            // The new lines moved everything up, and PSReadLine must know.
            int up = y + below + n - (height - 1);
            if (up > 0) firstRow.SetValue(line, first - up);
        }

        /// Takes the menu off the screen.
        void Erase()
        {
            if (drawn == 0) return;
            drawn = picked = top = 0;
            var b = new StringBuilder("\x1b[?25l");
            b.Append("\x1b[").Append(below + 1).Append("B\r\x1b[J");
            GoBack(b, below + 1);
            Write(b);
        }

        /// To the end of the grey text. PSReadLine can leave a piece of an old row after it.
        void GoToEnd(StringBuilder b, int end, int width, bool wrapped)
        {
            if (below > 0) b.Append("\x1b[").Append(below).Append('B');
            if (below > 0 || wrapped) b.Append("\x1b[").Append(end % width + 1).Append("G\x1b[K");
        }

        void GoBack(StringBuilder b, int lines) => b.Append("\x1b[").Append(lines).Append("A\x1b[").Append(left + 1).Append("G\x1b[?25h");

        static void Write(StringBuilder b)
        {
            // PSReadLine sets the old encoding while it runs a script of yours, and that one has no icons.
            Encoding before = Console.OutputEncoding;
            bool change = before.CodePage != Encoding.UTF8.CodePage;
            if (change) Console.OutputEncoding = Encoding.UTF8;
            Console.Write(b.ToString());
            if (change) Console.OutputEncoding = before;
        }

        /// An error here must never break your typing. No more menu in this window then.
        void Safely(Action draw)
        {
            if (broken) return;
            try { draw(); }
            catch (Exception e)
            {
                broken = true;
                Error = e.Message;
            }
        }

        /// Why there's no menu, for "djehuty doctor".
        public string Error { get; private set; } = "";

        static string Label(string[] row) => row[2].Length > 0 ? row[2] : row[1];

        /// How many letters of the label you already typed.
        int Matches(string label, string kind, string word)
        {
            string tail = word.Substring(word.LastIndexOfAny(new[] { '/', '\\' }) + 1);
            if (label.StartsWith(word, StringComparison.Ordinal)) return word.Length;
            if (label.StartsWith(tail, StringComparison.OrdinalIgnoreCase)) return tail.Length;
            return kind == "h" && label.StartsWith(rows.Input, StringComparison.Ordinal) ? rows.Input.Length : 0;
        }

        /// The same icons as in shell/djehuty.zsh.
        static (char, int) Icon(string kind) => kind switch
        {
            "c" => ('$', 81), "s" => ('›', 141), "f" => ('-', 179), "F" => ('·', 250), "d" => ('▸', 75), "b" => ('*', 114), "B" => ('●', 114),
            "r" => ('@', 209), "x" => ('▶', 150), "o" => ('@', 209), "h" => ('↺', 245), "w" => ('↺', 245), "j" => ('↗', 75), _ => (' ', 245),
        };

        /// Exactly this many cells: cut with "…", or filled with spaces.
        static string Fit(string s, int width)
        {
            int cells = Cells(s);
            if (cells <= width) return s + new string(' ', width - cells);
            if (width < 1) return "";
            int used = 0, i = 0;
            while (used + Cells(s[i]) < width) used += Cells(s[i++]);
            // Don't cut an emoji in two.
            if (i > 0 && char.IsHighSurrogate(s[i - 1])) used -= Cells(s[--i]);
            return s.Substring(0, i) + "…" + new string(' ', width - used - 1);
        }

        static int Cells(string s)
        {
            int n = 0;
            foreach (char c in s) n += Cells(c);
            return n;
        }

        /// Asian letters and emoji take two cells on the screen.
        static int Cells(char c)
        {
            if (c < '\u0300') return 1;
            if (char.IsLowSurrogate(c) || CharUnicodeInfo.GetUnicodeCategory(c) == UnicodeCategory.NonSpacingMark) return 0;
            return c >= '\u1100' && c <= '\u115f' || c >= '\u2e80' && c <= '\ua4cf' || c >= '\uac00' && c <= '\ud7a3' || char.IsHighSurrogate(c) ||
                c >= '\uf900' && c <= '\ufaff' || c >= '\ufe30' && c <= '\ufe6f' || c >= '\uff00' && c <= '\uff60' || c >= '\uffe0' && c <= '\uffe6' ? 2 : 1;
        }
    }
}
