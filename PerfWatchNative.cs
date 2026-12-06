using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace PerfWatch
{
    public class ProcAgg
    {
        public string Name;
        public int Count;
        public double Cpu;        // % du processeur total
        public double IoMBs;      // Mo/s lus + écrits
        public double HardFaults; // défauts de page "durs" par seconde (lectures depuis le disque)
        public double WsMB;       // mémoire physique utilisée
        public double PrivMB;     // mémoire privée engagée
        public double Gpu;        // % moteur 3D
    }

    public static class Native
    {
        [DllImport("ntdll.dll")] public static extern int NtQuerySystemInformation(int cls, IntPtr buf, int len, out int retLen);
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] public static extern bool IsHungAppWindow(IntPtr hwnd);
        [DllImport("user32.dll")] public static extern IntPtr HungWindowFromGhostWindow(IntPtr hwnd);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hwnd, StringBuilder sb, int max);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
        [DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
        [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint mode);
        [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint mode);
        [DllImport("pdh.dll", CharSet = CharSet.Unicode)] public static extern uint PdhOpenQuery(string src, IntPtr user, out IntPtr q);
        [DllImport("pdh.dll", CharSet = CharSet.Unicode)] public static extern uint PdhAddEnglishCounter(IntPtr q, string path, IntPtr user, out IntPtr c);
        [DllImport("pdh.dll")] public static extern uint PdhCollectQueryData(IntPtr q);
        [DllImport("pdh.dll", CharSet = CharSet.Unicode)] public static extern uint PdhGetFormattedCounterArray(IntPtr c, uint fmt, ref uint size, out uint count, IntPtr buf);

        public static void DisableQuickEdit()
        {
            try
            {
                IntPtr h = GetStdHandle(-10); uint m;
                if (GetConsoleMode(h, out m)) SetConsoleMode(h, (m & ~0x0040u) | 0x0080u);
            }
            catch { }
        }

        // Nom du processus dont la fenêtre au premier plan ne répond plus (null si tout va bien)
        public static string HungForeground()
        {
            IntPtr h = GetForegroundWindow();
            if (h == IntPtr.Zero) return null;
            var sb = new StringBuilder(64);
            GetClassName(h, sb, 64);
            if (sb.ToString() == "Ghost")
            {
                IntPtr real = HungWindowFromGhostWindow(h);
                if (real != IntPtr.Zero) h = real;
            }
            else if (!IsHungAppWindow(h)) return null;
            uint pid; GetWindowThreadProcessId(h, out pid);
            try { return Process.GetProcessById((int)pid).ProcessName; } catch { return "pid " + pid; }
        }
    }

    // Compteurs de performance via PDH, avec les noms anglais (indépendant de la langue de Windows)
    public class Pdh
    {
        IntPtr q;
        Dictionary<string, IntPtr> ctrs = new Dictionary<string, IntPtr>();
        public List<string> Failed = new List<string>();

        public Pdh()
        {
            uint r = Native.PdhOpenQuery(null, IntPtr.Zero, out q);
            if (r != 0) throw new Exception("PdhOpenQuery 0x" + r.ToString("X"));
        }

        public bool Add(string alias, string path)
        {
            IntPtr c;
            uint r = Native.PdhAddEnglishCounter(q, path, IntPtr.Zero, out c);
            if (r != 0) { Failed.Add(alias); return false; }
            ctrs[alias] = c; return true;
        }

        public void Collect() { Native.PdhCollectQueryData(q); }

        public Dictionary<string, double> Get(string alias)
        {
            var res = new Dictionary<string, double>();
            IntPtr c;
            if (!ctrs.TryGetValue(alias, out c)) return res;
            uint size = 0, count = 0;
            const uint fmt = 0x8200; // DOUBLE | NOCAP100
            uint r = Native.PdhGetFormattedCounterArray(c, fmt, ref size, out count, IntPtr.Zero);
            if (r != 0x800007D2 || size == 0) return res;
            IntPtr buf = Marshal.AllocHGlobal((int)size);
            try
            {
                r = Native.PdhGetFormattedCounterArray(c, fmt, ref size, out count, buf);
                if (r != 0) return res;
                for (int i = 0; i < count; i++)
                {
                    IntPtr item = new IntPtr(buf.ToInt64() + i * 24);
                    IntPtr namePtr = Marshal.ReadIntPtr(item);
                    int status = Marshal.ReadInt32(item, 8);
                    if (status != 0 && status != 1) continue;
                    double v = BitConverter.Int64BitsToDouble(Marshal.ReadInt64(item, 16));
                    string name = namePtr == IntPtr.Zero ? "" : Marshal.PtrToStringUni(namePtr);
                    double old;
                    res[name] = res.TryGetValue(name, out old) ? old + v : v;
                }
            }
            finally { Marshal.FreeHGlobal(buf); }
            return res;
        }

        public double One(string alias)
        {
            foreach (var kv in Get(alias)) return kv.Value;
            return double.NaN;
        }

        // Utilisation 3D globale (max des moteurs 3D) + répartition par PID
        public static double GpuSummary(Dictionary<string, double> eng, Dictionary<int, double> byPid)
        {
            var perEngine = new Dictionary<string, double>();
            foreach (var kv in eng)
            {
                string n = kv.Key;
                int e = n.IndexOf("_engtype_", StringComparison.OrdinalIgnoreCase);
                if (e < 0) continue;
                if (!n.Substring(e + 9).Equals("3D", StringComparison.OrdinalIgnoreCase)) continue;
                int l = n.IndexOf("_luid_", StringComparison.OrdinalIgnoreCase);
                if (l < 0) continue;
                string key = n.Substring(l, e - l);
                double v; perEngine.TryGetValue(key, out v); perEngine[key] = v + kv.Value;
                int pid;
                if (n.StartsWith("pid_") && int.TryParse(n.Substring(4, l - 4), out pid))
                {
                    double pv; byPid.TryGetValue(pid, out pv); byPid[pid] = pv + kv.Value;
                }
            }
            double max = 0;
            foreach (var v in perEngine.Values) if (v > max) max = v;
            return Math.Min(max, 100);
        }
    }

    // Tous les processus en un seul appel système (aucun droit administrateur requis)
    public static class Procs
    {
        static Dictionary<string, long[]> prev = new Dictionary<string, long[]>();
        static long prevTicks = 0;
        static IntPtr buf = IntPtr.Zero;
        static int bufLen = 0;

        public static List<ProcAgg> Sample(Dictionary<int, double> gpuByPid)
        {
            var list = new Dictionary<string, ProcAgg>(StringComparer.OrdinalIgnoreCase);
            if (IntPtr.Size != 8) return new List<ProcAgg>();
            if (buf == IntPtr.Zero) { bufLen = 1 << 20; buf = Marshal.AllocHGlobal(bufLen); }
            int ret, st;
            while (true)
            {
                st = Native.NtQuerySystemInformation(5, buf, bufLen, out ret);
                if (st == unchecked((int)0xC0000004))
                {
                    Marshal.FreeHGlobal(buf);
                    bufLen = Math.Max(bufLen * 2, ret + 65536);
                    buf = Marshal.AllocHGlobal(bufLen);
                    continue;
                }
                break;
            }
            if (st != 0) return new List<ProcAgg>();

            long now = Stopwatch.GetTimestamp();
            double dt = prevTicks == 0 ? 0 : (now - prevTicks) / (double)Stopwatch.Frequency;
            int ncpu = Environment.ProcessorCount;
            var cur = new Dictionary<string, long[]>();
            long off = 0;
            while (true)
            {
                IntPtr p = new IntPtr(buf.ToInt64() + off);
                int next = Marshal.ReadInt32(p, 0);
                long hard = (uint)Marshal.ReadInt32(p, 16);
                long create = Marshal.ReadInt64(p, 32);
                long cpu = Marshal.ReadInt64(p, 40) + Marshal.ReadInt64(p, 48);
                int nameLen = Marshal.ReadInt16(p, 56) & 0xFFFF;
                IntPtr nameBuf = Marshal.ReadIntPtr(p, 64);
                long pid = Marshal.ReadInt64(p, 80);
                long ws = Marshal.ReadInt64(p, 144);
                long priv = Marshal.ReadInt64(p, 200);
                long io = Marshal.ReadInt64(p, 232) + Marshal.ReadInt64(p, 240);

                if (pid != 0)
                {
                    string name = (nameBuf == IntPtr.Zero || nameLen == 0) ? "System" : Marshal.PtrToStringUni(nameBuf, nameLen / 2);
                    if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) name = name.Substring(0, name.Length - 4);
                    string key = pid + ":" + create;
                    cur[key] = new long[] { cpu, io, hard };
                    ProcAgg a;
                    if (!list.TryGetValue(name, out a)) { a = new ProcAgg(); a.Name = name; list[name] = a; }
                    a.Count++;
                    a.WsMB += ws / 1048576.0;
                    a.PrivMB += priv / 1048576.0;
                    long[] pv;
                    if (dt > 0 && prev.TryGetValue(key, out pv))
                    {
                        a.Cpu += Math.Max(0, cpu - pv[0]) / (dt * 1e7 * ncpu) * 100.0;
                        a.IoMBs += Math.Max(0, io - pv[1]) / dt / 1048576.0;
                        a.HardFaults += Math.Max(0, hard - pv[2]) / dt;
                    }
                    double g;
                    if (gpuByPid != null && gpuByPid.TryGetValue((int)pid, out g)) a.Gpu += g;
                }
                if (next == 0) break;
                off += next;
            }
            prev = cur; prevTicks = now;
            return new List<ProcAgg>(list.Values);
        }
    }

    // Thread haute priorité qui se réveille toutes les 50 ms : s'il se réveille en retard, le système a "gelé"
    public static class Heartbeat
    {
        static Thread th;
        static volatile bool running;
        static long maxLate;

        public static void Start()
        {
            if (running) return;
            running = true;
            th = new Thread(Loop);
            th.IsBackground = true;
            th.Priority = ThreadPriority.Highest;
            th.Start();
        }

        public static void Stop() { running = false; }

        static void Loop()
        {
            var sw = Stopwatch.StartNew();
            long last = sw.ElapsedMilliseconds;
            while (running)
            {
                Thread.Sleep(50);
                long now = sw.ElapsedMilliseconds;
                long late = now - last - 50;
                last = now;
                while (true)
                {
                    long cur = Interlocked.Read(ref maxLate);
                    if (late <= cur) break;
                    if (Interlocked.CompareExchange(ref maxLate, late, cur) == cur) break;
                }
            }
        }

        public static long TakeMax() { return Interlocked.Exchange(ref maxLate, 0); }
    }
}
