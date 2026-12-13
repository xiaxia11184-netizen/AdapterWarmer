@echo off
setlocal
set "LOAD_FILE=%~f0"
set "LOAD_CHECK="
if /i "%~1"=="--check" set "LOAD_CHECK=yes"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -Command "$ErrorActionPreference='Stop'; $src=[IO.File]::ReadAllText($env:LOAD_FILE); $code=$src.Substring($src.LastIndexOf('// BEGIN CSHARP')); Add-Type -TypeDefinition $code -ReferencedAssemblies System.Windows.Forms.dll; [ShortAcTest]::Run($env:LOAD_CHECK -eq 'yes')"
if errorlevel 1 (
  if not defined LOAD_CHECK pause
  exit /b 1
)
exit /b 0
// BEGIN CSHARP
using System;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Threading;
using System.Windows.Forms;

public static class ShortAcTest {
    const int LimitMs = 60000;
    static int WorkerCount(int logical) {
        return Math.Min(8, Math.Max(1, logical / 2));
    }
    static readonly int Count = WorkerCount(Environment.ProcessorCount);
    static bool IsAc(PowerLineStatus status) {
        return status == PowerLineStatus.Online;
    }
    static bool Online() {
        return IsAc(SystemInformation.PowerStatus.PowerLineStatus);
    }

    // Temperatures are entered from an external thermometer. Never infer them from CPU data.
    static bool ParseTemp(string s, out double value) {
        return Double.TryParse(s.Replace(',', '.'), System.Globalization.NumberStyles.AllowDecimalPoint,
            System.Globalization.CultureInfo.InvariantCulture, out value)
            && !Double.IsNaN(value) && value >= 0 && value <= 150;
    }

    static double? ReadTemp(string label, double min, double max) {
        while (true) {
            Console.Write("  {0}  ", label);
            string input = Console.ReadLine();
            if (String.IsNullOrWhiteSpace(input)) return null;
            double value;
            if (ParseTemp(input.Trim(), out value) && value >= min && value <= max) return value;
            Console.WriteLine("  请输入 {0} 至 {1} 之间的数字，或直接回车退出。", min, max);
        }
    }

    sealed class Trend {
        readonly double target, initial;
        double last, lastAt;
        public double? Due;
        public Trend(double threshold, double start) {
            target = threshold;
            initial = last = start;
        }
        public string Add(double now, double temp) {
            if (temp >= target) return "实测读数已达到提醒值，测试结束。";
            Due = null;
            if (now >= 10 && temp - initial >= 0.2 - 1e-9 && temp > last) {
                Due = now * (target - initial) / (temp - initial);
            }
            lastAt = now;
            last = temp;
            return null;
        }
        public string Check(double now) {
            if (Due.HasValue && now >= Due.Value) return "已到预测时间，提前结束。请用温度计复测，实际温度未知。";
            if (now - lastAt >= 30) return "已有 30 秒未更新读数，测试结束。";
            return null;
        }
        public string Estimate(double now) {
            if (!Due.HasValue) return "等待读数或升温趋势";
            if (Due.Value > LimitMs / 1000.0) return "预计本轮内达不到";
            return String.Format("预计还需 {0} 秒", Math.Max(0, Math.Ceiling(Due.Value - now)));
        }
    }

    static string Observe(double now, Trend trend, ref string input, ref bool redraw) {
        string reason = trend == null ? null : trend.Check(now);
        if (reason != null) return reason;
        for (int n = 0; n < 16 && Console.KeyAvailable; ++n) {
            ConsoleKeyInfo key = Console.ReadKey(true);
            if (key.Key == ConsoleKey.Escape) return "已手动停止。";
            if (trend == null) continue;
            redraw = true;
            if (key.Key == ConsoleKey.Enter) {
                double temp;
                if (!ParseTemp(input, out temp)) return "读数无效，测试结束。";
                input = "";
                reason = trend.Add(now, temp);
                if (reason != null) return reason;
                Console.WriteLine("\r  第 {0:F1} 秒    已记录 {1:0.##} °C                                  ",now,temp);
            } else if (key.Key == ConsoleKey.Backspace) {
                if (input.Length > 0) input = input.Substring(0, input.Length - 1);
            } else if (key.KeyChar >= ' ' && input.Length < 8) input += key.KeyChar;
        }
        return null;
    }

    static string Test(int duration, bool simulate, Func<bool> plugged, Func<bool> cancel, Trend trend = null, bool load = true) {
        if (!plugged()) return "未检测到外接电源，测试未启动。";
        Stopwatch timer = Stopwatch.StartNew();
        int stop = 0, failed = 0, heartbeat = 0;
        Thread[] workers = new Thread[load ? Count : 0];
        string result = "测试完成。";
        try {
            for (int i = 0; i < workers.Length; ++i) {
                Thread t = new Thread(delegate() {
                    try {
                        byte[] block = new byte[65536];
                        using (SHA256 hash = SHA256.Create()) {
                            while (Volatile.Read(ref stop) == 0 && timer.ElapsedMilliseconds < duration) {
                                if (timer.ElapsedMilliseconds - Volatile.Read(ref heartbeat) > 1500) {
                                    Interlocked.Exchange(ref failed, 1);
                                    break;
                                }
                                if (simulate) Thread.Sleep(10);
                                else hash.ComputeHash(block);
                            }
                        }
                    } catch (Exception) {
                        Interlocked.Exchange(ref failed, 1);
                    }
                });
                t.IsBackground = true;
                t.Priority = ThreadPriority.BelowNormal;
                t.Start();
                workers[i] = t;
            }
            int last = -1;
            string input = "";
            while (timer.ElapsedMilliseconds < duration) {
                if (!plugged()) { result = "外接供电中断或状态未知，已停止。"; break; }
                if (cancel()) { result = "已手动停止。"; break; }
                if (Volatile.Read(ref failed) != 0) break;
                int elapsed = (int)timer.ElapsedMilliseconds;
                Volatile.Write(ref heartbeat, elapsed);
                int left = (duration - elapsed + 999) / 1000;
                if (!simulate) {
                    bool repaint = left != last;
                    double now = elapsed / 1000.0;
                    string reason = Observe(now,trend,ref input,ref repaint);
                    if (reason != null) { result = reason; break; }
                    if (repaint) {
                        string status = trend == null ? "" : trend.Estimate(now) + "    读数 > " + input;
                        Console.Write("\r  余 {0,2} 秒   Esc 停止   {1}            ",left,status);
                        last = left;
                    }
                }
                Thread.Sleep(100);
            }
        } finally {
            Interlocked.Exchange(ref stop, 1);
            foreach (Thread t in workers) if (t != null) t.Join();
        }
        return Volatile.Read(ref failed) == 0 ? result : "运行异常，已停止。";
    }

    static void Interactive() {
        Console.WriteLine("\n  AdapterWarmer  |  电源「暖手宝」温升实验  |  最长 60 秒\n");
        Console.WriteLine("  请勿用电源贴肤取暖。保持通风，勿覆盖，异常发烫或有异味请停止使用。");
        Console.WriteLine("  本程序无法直接测温或恒温。模式 1、2 需要外部温度计。\n");
        if (!Online()) { Console.WriteLine("  未检测到外接电源，测试未启动。"); return; }
        Console.WriteLine("  [1] 只观察温升      [2] 观察 + CPU 负载      [3] 仅短时负载");
        Console.Write("  按数字选择，其他键退出。  ");
        char mode = Console.ReadKey(true).KeyChar;
        Console.WriteLine(mode);
        if (mode != '1' && mode != '2' && mode != '3') return;
        bool load = mode != '1';
        if (load) Console.WriteLine("  本轮将启动 {0} 个 CPU 计算线程。",Count);
        else Console.WriteLine("  本轮不增加计算负载。");
        double? target = null;
        if (mode != '3') {
            target = ReadTemp("目标提醒温度（10 至 35 °C，直接回车退出）",10,35);
            if (!target.HasValue) return;
            Console.WriteLine("  每隔 10 至 20 秒测量同一位置，输入读数并回车。30 秒未更新就停止。");
            Console.WriteLine("  估算仅供参考。实测达到提醒值或到预测时间都会停止本轮。");
        }
        Console.WriteLine("  运行中按 Esc 停止。按 Enter 确认，其他键退出。");
        if (Console.ReadKey(true).Key != ConsoleKey.Enter) return;
        Trend trend = null;
        if (target.HasValue) {
            double? start = ReadTemp("输入初始实测温度（°C）并回车开始，留空退出。",0,150);
            if (!start.HasValue) return;
            if (start.Value >= target.Value) { Console.WriteLine("  初温已达到提醒值，未启动。"); return; }
            trend = new Trend(target.Value,start.Value);
            Console.WriteLine("  提醒值 {0} °C    初温 {1} °C",target,start);
        }
        string result = Test(LimitMs,false,Online,()=>false,trend,load);
        Console.WriteLine("\n\n  " + result);
    }

    public static void Run(bool check) {
        if (check) {
            int[] inputs = {1, 2, 4, 6, 8, 12, 16, 24, 32, 64};
            int[] expected = {1, 1, 2, 3, 4, 6, 8, 8, 8, 8};
            for (int i=0; i<inputs.Length; ++i)
                if (WorkerCount(inputs[i]) != expected[i]) throw new Exception("CPU check failed");
            if (IsAc(PowerLineStatus.Unknown) || IsAc(PowerLineStatus.Offline) ||
                !IsAc(PowerLineStatus.Online)) throw new Exception("AC check failed");
            Console.WriteLine("PASS: 10 CPU configurations, AC online/offline/unknown");
            Trend probe = new Trend(30,27);
            double v;
            if (probe.Add(5,27.5) != null || probe.Due.HasValue ||
                probe.Add(20,28) != null || probe.Due != 60 || probe.Check(45) != null ||
                probe.Add(40,29) != null || probe.Check(60) == null ||
                probe.Add(41,30) == null || !ParseTemp("27,5",out v) || v != 27.5 ||
                ParseTemp("NaN",out v) || ParseTemp("-2",out v)) throw new Exception("ETA check failed");
            probe = new Trend(32,25);
            probe.Add(10,25.1);
            if (probe.Due.HasValue) throw new Exception("Noise check failed");
            probe.Add(15,26);
            if (!probe.Estimate(15).Contains("达不到")) throw new Exception("Horizon check failed");
            probe.Add(20,25.9);
            if (probe.Due.HasValue || probe.Check(50) == null) throw new Exception("Stale check failed");
            Console.WriteLine("PASS: ETA, target, forecast stop, stale input, noise, cooling, numeric input");
            int polls = 0;
            if (!Test(300,true,()=>false,()=>false).Contains("未启动") ||
                !Test(500,true,()=>++polls < 3,()=>false).Contains("中断") ||
                !Test(500,true,()=>true,()=>true).Contains("手动") ||
                !Test(300,true,()=>true,()=>false).Contains("完成"))
                throw new Exception("Check failed");
            Console.WriteLine("PASS: offline, unplug, cancel, timeout. AC={0}, threads={1}",Online(),Count);
            return;
        }
        if (Console.IsInputRedirected || Console.IsOutputRedirected) return;
        Console.OutputEncoding = new System.Text.UTF8Encoding(false);
        using (Mutex gate = new Mutex(false, @"Local\ShortAcLoadTest_SingleInstance")) {
            bool acquired;
            try { acquired = gate.WaitOne(0); } catch (AbandonedMutexException) { acquired = true; }
            if (!acquired) { Console.WriteLine("已有一个测试窗口。"); Thread.Sleep(2000); return; }
            try {
                Interactive();
                Console.WriteLine("  按任意键退出。");
                Console.ReadKey(true);
            } finally { gate.ReleaseMutex(); }
        }
    }
}
