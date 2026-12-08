param(
    [int]$Port = 8765,
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'

$RootDir = Split-Path -Parent $PSScriptRoot
$AppDir  = $PSScriptRoot

$csCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public class MiniAssServer
{
    private readonly string _rootDir;
    private readonly string _appDir;
    private readonly string _videoDir;
    private readonly string _cacheDir;
    private readonly string _assDir;
    private readonly string _outputDir;
    private readonly string _logDir;
    private readonly string _configDir;
    private readonly string _ffmpegPath;
    private readonly string _ffprobePath;
    private readonly object _logLock = new object();
    private readonly object _transcodeLock = new object();
    private readonly Dictionary<string, TranscodeJob> _jobs = new Dictionary<string, TranscodeJob>(StringComparer.OrdinalIgnoreCase);
    private readonly List<TranscodeJob> _queue = new List<TranscodeJob>();
    private bool _workerRunning = false;
    private Process _activeFfmpeg = null;

    private class TranscodeJob
    {
        public string VideoName = "";
        public string SrcPath = "";
        public string CachePath = "";
        public string CacheName = "";
        public VideoProbe Probe = null;
        public string State = "idle"; // queued | running | done | error
        public double Percent = 0;
        public double OutSec = 0;
        public double TotalSec = 0;
        public string Speed = "";
        public string Url = "";
        public bool Cached = false;
        public bool Transcoded = true;
        public string Mode = "transcode"; // remux | transcode
        public string Codec = "h264 (yuv420p)";
        public string Error = null;
        public DateTime StartedUtc = DateTime.UtcNow;
    }

    private class VideoFileEntry
    {
        public string RelName;
        public FileInfo Info;
        public string Stem;
        public string RelStem;
        public string FlatStem;
    }
    private TcpListener _listener;
    private volatile bool _running;
    public int Port { get; private set; }
    public bool HasFfmpeg { get { return !string.IsNullOrEmpty(_ffmpegPath); } }

    public MiniAssServer(string rootDir, string appDir)
    {
        _rootDir   = rootDir;
        _appDir    = appDir;
        _videoDir  = Path.Combine(rootDir, "video");
        _cacheDir  = Path.Combine(_videoDir, ".web_cache");
        _assDir    = Path.Combine(rootDir, "ass");
        _outputDir = Path.Combine(rootDir, "output");
        _logDir    = Path.Combine(_outputDir, "logs");
        _configDir = Path.Combine(rootDir, "bayley_ref");
        if (!Directory.Exists(_outputDir)) Directory.CreateDirectory(_outputDir);
        if (!Directory.Exists(_logDir)) Directory.CreateDirectory(_logDir);
        _ffmpegPath  = FindExecutable("ffmpeg.exe");
        _ffprobePath = FindExecutable("ffprobe.exe");
    }

    private static string FindExecutable(string exeName)
    {
        string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (string rawDir in pathEnv.Split(';'))
        {
            string dir = rawDir.Trim().Trim('"');
            if (string.IsNullOrEmpty(dir)) continue;
            try
            {
                string cand = Path.Combine(dir, exeName);
                if (File.Exists(cand)) return cand;
            }
            catch { }
        }
        // Check common Windows install locations (WinGet Gyan.FFmpeg, C:\ffmpeg\bin)
        var extraRoots = new List<string>();
        string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (!string.IsNullOrEmpty(localApp))
        {
            string wg = Path.Combine(localApp, "Microsoft\\WinGet\\Packages");
            if (Directory.Exists(wg))
            {
                try
                {
                    foreach (string pkg in Directory.GetDirectories(wg, "*FFmpeg*"))
                    {
                        foreach (string found in Directory.GetFiles(pkg, exeName, SearchOption.AllDirectories))
                            return found;
                    }
                }
                catch { }
            }
        }
        extraRoots.Add(@"C:\ffmpeg\bin");
        extraRoots.Add(@"C:\Program Files\ffmpeg\bin");
        foreach (string r in extraRoots)
        {
            try
            {
                string cand = Path.Combine(r, exeName);
                if (File.Exists(cand)) return cand;
            }
            catch { }
        }
        return null;
    }

    private string CurrentLogPath()
    {
        return Path.Combine(_logDir, "annotator_" + DateTime.Now.ToString("yyyyMMdd") + ".log");
    }

    public void WriteLog(string level, string action, string detail)
    {
        string ts = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss");
        string line = string.Format("[{0}] [{1,-5}] [{2,-8}] {3}", ts, level, action, detail);
        lock (_logLock)
        {
            Console.WriteLine(line);
            try
            {
                File.AppendAllText(CurrentLogPath(), line + Environment.NewLine, new UTF8Encoding(false));
            }
            catch { }
        }
    }

    public bool Start(int startPort)
    {
        for (int p = startPort; p < startPort + 20; p++)
        {
            try
            {
                var l = new TcpListener(IPAddress.Loopback, p);
                l.Start();
                _listener = l;
                Port = p;
                _running = true;
                WriteLog("INFO", "SERVER", "Started on http://127.0.0.1:" + p + "/ (output=" + _outputDir + ")");
                return true;
            }
            catch { }
        }
        return false;
    }

    public void RunLoop()
    {
        while (_running)
        {
            try
            {
                var client = _listener.AcceptTcpClient();
                ThreadPool.QueueUserWorkItem(_ => HandleClient(client));
            }
            catch (SocketException)
            {
                if (!_running) break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
        }
    }

    public void Stop()
    {
        if (!_running) return;
        _running = false;
        WriteLog("INFO", "SERVER", "Stopped cleanly.");
        try { if (_listener != null) _listener.Stop(); } catch { }
        lock (_transcodeLock)
        {
            _queue.Clear();
            try { if (_activeFfmpeg != null && !_activeFfmpeg.HasExited) _activeFfmpeg.Kill(); } catch { }
        }
    }

    private void HandleClient(TcpClient client)
    {
        using (client)
        {
            client.ReceiveTimeout = 15000;
            client.SendTimeout = 600000;
            try
            {
                using (var ns = client.GetStream())
                {
                    var req = ReadRequest(ns);
                    if (req == null) return;
                    Route(req, ns);
                }
            }
            catch { }
        }
    }

    private class HttpReq
    {
        public string Method;
        public string Path;
        public Dictionary<string, string> Query = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public Dictionary<string, string> Headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public byte[] Body = new byte[0];
    }

    private HttpReq ReadRequest(NetworkStream ns)
    {
        var ms = new MemoryStream();
        var buf = new byte[4096];
        int headerEnd = -1;
        while (headerEnd < 0)
        {
            int n = ns.Read(buf, 0, buf.Length);
            if (n <= 0) return null;
            ms.Write(buf, 0, n);
            if (ms.Length > 65536) return null;
            headerEnd = FindHeaderEnd(ms.GetBuffer(), (int)ms.Length);
        }

        byte[] all = ms.ToArray();
        string headerText = Encoding.ASCII.GetString(all, 0, headerEnd);
        string[] lines = headerText.Split(new[] { "\r\n" }, StringSplitOptions.None);
        if (lines.Length == 0) return null;
        string[] parts = lines[0].Split(' ');
        if (parts.Length < 2) return null;

        var req = new HttpReq { Method = parts[0].ToUpperInvariant() };
        string rawUrl = parts[1];
        int qIdx = rawUrl.IndexOf('?');
        if (qIdx >= 0)
        {
            req.Path = Uri.UnescapeDataString(rawUrl.Substring(0, qIdx));
            string qs = rawUrl.Substring(qIdx + 1);
            foreach (var pair in qs.Split('&'))
            {
                if (string.IsNullOrEmpty(pair)) continue;
                int eq = pair.IndexOf('=');
                if (eq >= 0)
                    req.Query[Uri.UnescapeDataString(pair.Substring(0, eq))] = Uri.UnescapeDataString(pair.Substring(eq + 1).Replace("+", " "));
                else
                    req.Query[Uri.UnescapeDataString(pair)] = "";
            }
        }
        else
        {
            req.Path = Uri.UnescapeDataString(rawUrl);
        }

        for (int i = 1; i < lines.Length; i++)
        {
            int c = lines[i].IndexOf(':');
            if (c > 0)
                req.Headers[lines[i].Substring(0, c).Trim()] = lines[i].Substring(c + 1).Trim();
        }

        int contentLen = 0;
        string clStr;
        if (req.Headers.TryGetValue("Content-Length", out clStr))
            int.TryParse(clStr, out contentLen);

        if (contentLen > 0)
        {
            int bodyStart = headerEnd + 4;
            int already = all.Length - bodyStart;
            var body = new byte[contentLen];
            int copied = Math.Min(already, contentLen);
            if (copied > 0) Buffer.BlockCopy(all, bodyStart, body, 0, copied);
            while (copied < contentLen)
            {
                int n = ns.Read(body, copied, contentLen - copied);
                if (n <= 0) break;
                copied += n;
            }
            req.Body = body;
        }
        return req;
    }

    private static int FindHeaderEnd(byte[] b, int len)
    {
        for (int i = 0; i <= len - 4; i++)
            if (b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10)
                return i;
        return -1;
    }

    private void Route(HttpReq req, NetworkStream ns)
    {
        if (req.Method == "GET" && (req.Path == "/" || req.Path == "/index.html"))
        {
            byte[] html = File.ReadAllBytes(Path.Combine(_appDir, "index.html"));
            SendBytes(ns, 200, "OK", "text/html; charset=utf-8", html);
            return;
        }
        if (req.Method == "GET" && (req.Path == "/guide" || req.Path == "/guide.html"))
        {
            string gPath = Path.Combine(_appDir, "guide.html");
            if (!File.Exists(gPath)) { SendText(ns, 404, "Not Found", "text/plain", "Guide not found"); return; }
            byte[] html = File.ReadAllBytes(gPath);
            SendBytes(ns, 200, "OK", "text/html; charset=utf-8", html);
            return;
        }
        if (req.Method == "GET" && req.Path == "/api/config")
        {
            string gmFile = "bayley_4th.json";
            string fmFile = "bayley_4_fine_motor_subtest_ko.json";
            string cgFile = "bayley_4_cognitive_scale_ko.json";

            string gmPath = Path.Combine(_configDir, gmFile);
            string fmPath = Path.Combine(_configDir, fmFile);
            string cgPath = Path.Combine(_configDir, cgFile);

            string gmJson = File.Exists(gmPath) ? File.ReadAllText(gmPath, Encoding.UTF8) : "{}";
            string fmJson = File.Exists(fmPath) ? File.ReadAllText(fmPath, Encoding.UTF8) : "{}";
            string cgJson = File.Exists(cgPath) ? File.ReadAllText(cgPath, Encoding.UTF8) : "{}";

            var sb = new StringBuilder();
            sb.Append("{\"source_file\":").Append(JsonStr(File.Exists(gmPath) ? gmFile : ""));
            sb.Append(",\"bayley_4th\":").Append(gmJson);
            sb.Append(",\"domains\":{");
            sb.Append("\"GM\":{\"code\":\"GM\",\"label\":\"대동작 (GM)\",\"name_en\":\"Gross Motor\",\"source_file\":").Append(JsonStr(File.Exists(gmPath) ? gmFile : "")).Append(",\"data\":").Append(gmJson).Append("},");
            sb.Append("\"FM\":{\"code\":\"FM\",\"label\":\"소동작 (FM)\",\"name_en\":\"Fine Motor\",\"source_file\":").Append(JsonStr(File.Exists(fmPath) ? fmFile : "")).Append(",\"data\":").Append(fmJson).Append("},");
            sb.Append("\"CG\":{\"code\":\"CG\",\"label\":\"인지 (CG)\",\"name_en\":\"Cognitive Scale\",\"source_file\":").Append(JsonStr(File.Exists(cgPath) ? cgFile : "")).Append(",\"data\":").Append(cgJson).Append("}");
            sb.Append("},\"action_group\":{\"actions\":{},\"clusters\":{}},\"motion_ko\":{}}");

            SendText(ns, 200, "OK", "application/json; charset=utf-8", sb.ToString());
            return;
        }
        if (req.Method == "GET" && req.Path == "/api/videos")
        {
            SendVideosJson(ns);
            return;
        }
        if (req.Method == "GET" && req.Path == "/api/ass")
        {
            string rawName = req.Query.ContainsKey("name") ? req.Query["name"] : null;
            string source = req.Query.ContainsKey("source") ? req.Query["source"] : "auto";
            string outPath, refPath;
            string name = SafeRelativePath(_outputDir, rawName, out outPath);
            string refName = SafeRelativePath(_assDir, rawName, out refPath);
            if (name == null || refName == null) { SendText(ns, 400, "Bad Request", "application/json; charset=utf-8", "{\"error\":\"Invalid file name\"}"); return; }

            string chosenPath = null;
            string chosenSource = "none";

            if (source == "output" && File.Exists(outPath)) { chosenPath = outPath; chosenSource = "output"; }
            else if (source == "ass" && File.Exists(refPath)) { chosenPath = refPath; chosenSource = "ass"; }
            else if (source == "auto")
            {
                if (File.Exists(outPath)) { chosenPath = outPath; chosenSource = "output"; }
                else if (File.Exists(refPath)) { chosenPath = refPath; chosenSource = "ass"; }
            }

            if (chosenPath != null)
            {
                string content = File.ReadAllText(chosenPath, Encoding.UTF8);
                WriteLog("INFO", "LOAD", string.Format("Loaded {0}/{1} ({2} bytes)", chosenSource, name, content.Length));
                SendText(ns, 200, "OK", "application/json; charset=utf-8",
                    "{\"exists\":true,\"source\":" + JsonStr(chosenSource) + ",\"name\":" + JsonStr(name) + ",\"content\":" + JsonStr(content) + "}");
            }
            else
            {
                SendText(ns, 200, "OK", "application/json; charset=utf-8",
                    "{\"exists\":false,\"source\":\"none\",\"name\":" + JsonStr(name) + ",\"content\":\"\"}");
            }
            return;
        }
        if (req.Method == "POST" && req.Path == "/api/ass")
        {
            string full;
            string name = SafeRelativePath(_outputDir, req.Query.ContainsKey("name") ? req.Query["name"] : null, out full);
            string videoName = req.Query.ContainsKey("video") ? req.Query["video"] : "";
            string segCount = req.Query.ContainsKey("segments") ? req.Query["segments"] : "?";
            string fpsStr = req.Query.ContainsKey("fps") ? req.Query["fps"] : "";
            string summary = req.Query.ContainsKey("summary") ? req.Query["summary"] : "";

            if (name == null || !name.EndsWith(".ass", StringComparison.OrdinalIgnoreCase))
            {
                SendText(ns, 400, "Bad Request", "application/json; charset=utf-8", "{\"error\":\"File name must end with .ass\"}");
                return;
            }
            string text = Encoding.UTF8.GetString(req.Body);
            string parentDir = Path.GetDirectoryName(full);
            if (!string.IsNullOrEmpty(parentDir) && !Directory.Exists(parentDir))
                Directory.CreateDirectory(parentDir);
            File.WriteAllText(full, text, new UTF8Encoding(false));

            string detail = string.Format("output/{0} | video={1} | fps={2} | segments={3} | {4}",
                name, videoName, string.IsNullOrEmpty(fpsStr) ? "?" : fpsStr, segCount, string.IsNullOrEmpty(summary) ? "no labels" : summary);
            WriteLog("INFO", "SAVE", detail);

            SendText(ns, 200, "OK", "application/json; charset=utf-8",
                "{\"ok\":true,\"name\":" + JsonStr(name) + ",\"dir\":\"output\"}");
            return;
        }
        if (req.Method == "GET" && req.Path == "/api/logs")
        {
            string logPath = CurrentLogPath();
            string content = File.Exists(logPath) ? File.ReadAllText(logPath, Encoding.UTF8) : "";
            string[] lines = content.Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries);
            int start = Math.Max(0, lines.Length - 200);
            var sb = new StringBuilder();
            sb.Append("{\"file\":").Append(JsonStr(Path.GetFileName(logPath))).Append(",\"lines\":[");
            for (int i = start; i < lines.Length; i++)
            {
                if (i > start) sb.Append(',');
                sb.Append(JsonStr(lines[i]));
            }
            sb.Append("]}");
            SendText(ns, 200, "OK", "application/json; charset=utf-8", sb.ToString());
            return;
        }
        if (req.Method == "POST" && req.Path == "/api/log")
        {
            string action = req.Query.ContainsKey("action") ? req.Query["action"] : "EVENT";
            string msg = Encoding.UTF8.GetString(req.Body).Trim();
            if (!string.IsNullOrEmpty(msg)) WriteLog("INFO", action.ToUpperInvariant(), msg);
            SendText(ns, 200, "OK", "application/json; charset=utf-8", "{\"ok\":true}");
            return;
        }
        if (req.Method == "GET" && req.Path.StartsWith("/video/"))
        {
            string full;
            string rel = SafeRelativeVideoPath(req.Path.Substring(7), out full);
            if (rel == null) { SendText(ns, 400, "Bad Request", "text/plain", "Invalid name"); return; }
            if (!File.Exists(full)) { SendText(ns, 404, "Not Found", "text/plain", "Video not found"); return; }
            SendVideo(req, ns, full);
            return;
        }
        if (req.Method == "GET" && req.Path.StartsWith("/video-cache/"))
        {
            string name = SafeName(req.Path.Substring(13));
            if (name == null) { SendText(ns, 400, "Bad Request", "text/plain", "Invalid name"); return; }
            string full = Path.Combine(_cacheDir, name);
            if (!File.Exists(full)) { SendText(ns, 404, "Not Found", "text/plain", "Cached video not found"); return; }
            SendVideo(req, ns, full);
            return;
        }
        if ((req.Method == "GET" || req.Method == "POST") && req.Path == "/api/ensure-playable")
        {
            string full;
            string rel = SafeRelativeVideoPath(req.Query.ContainsKey("name") ? req.Query["name"] : null, out full);
            bool force = req.Query.ContainsKey("force") && (req.Query["force"] == "1" || req.Query["force"].Equals("true", StringComparison.OrdinalIgnoreCase));
            bool isAsync = req.Query.ContainsKey("async") && (req.Query["async"] == "1" || req.Query["async"].Equals("true", StringComparison.OrdinalIgnoreCase));
            HandleEnsurePlayable(ns, rel, full, force, isAsync);
            return;
        }
        if (req.Method == "GET" && req.Path == "/api/transcode-status")
        {
            string full;
            string rel = SafeRelativeVideoPath(req.Query.ContainsKey("name") ? req.Query["name"] : null, out full);
            HandleTranscodeStatus(ns, rel);
            return;
        }
        if (req.Method == "GET" && req.Path == "/api/precache-status")
        {
            HandlePrecacheStatus(ns);
            return;
        }
        if (req.Method == "POST" && req.Path == "/api/shutdown")
        {
            SendText(ns, 200, "OK", "application/json; charset=utf-8", "{\"ok\":true}");
            ThreadPool.QueueUserWorkItem(_ => { Thread.Sleep(150); Stop(); });
            return;
        }
        SendText(ns, 404, "Not Found", "text/plain", "Not Found");
    }

    private static string MatchAssFile(List<string> list, string stem, double fps)
    {
        foreach (var af in list)
            if (af.Equals(stem + ".ass", StringComparison.OrdinalIgnoreCase)) return af;
        if (fps > 0)
        {
            string fpsTag = stem + "_" + Math.Round(fps) + "fps.ass";
            foreach (var af in list)
                if (af.Equals(fpsTag, StringComparison.OrdinalIgnoreCase)) return af;
        }
        foreach (var af in list)
        {
            if (Regex.IsMatch(af, "^" + Regex.Escape(stem) + @"_\d+(?:\.\d+)?fps\.ass$", RegexOptions.IgnoreCase))
                return af;
        }
        return null;
    }

    private static uint ReadBE32(Stream s)
    {
        int b0 = s.ReadByte(), b1 = s.ReadByte(), b2 = s.ReadByte(), b3 = s.ReadByte();
        if (b3 < 0) return 0;
        return ((uint)b0 << 24) | ((uint)b1 << 16) | ((uint)b2 << 8) | (uint)b3;
    }

    private static ulong ReadBE64(Stream s)
    {
        ulong hi = ReadBE32(s);
        ulong lo = ReadBE32(s);
        return (hi << 32) | lo;
    }

    private static string ReadFourCC(Stream s)
    {
        var b = new byte[4];
        if (s.Read(b, 0, 4) < 4) return "";
        return Encoding.ASCII.GetString(b);
    }

    private static bool ReadBoxHeader(Stream s, long limit, out string type, out long dataStart, out long boxEnd)
    {
        type = ""; dataStart = 0; boxEnd = 0;
        if (s.Position + 8 > limit) return false;
        long pos = s.Position;
        uint sz32 = ReadBE32(s);
        type = ReadFourCC(s);
        long size = sz32;
        if (sz32 == 1)
        {
            if (s.Position + 8 > limit) return false;
            size = (long)ReadBE64(s);
        }
        else if (sz32 == 0)
        {
            size = limit - pos;
        }
        if (size < 8 || pos + size > limit) return false;
        dataStart = s.Position;
        boxEnd = pos + size;
        return true;
    }

    public static double DetectMp4Fps(string filePath)
    {
        string ext = Path.GetExtension(filePath).ToLowerInvariant();
        if (ext != ".mp4" && ext != ".mov" && ext != ".m4v") return 0;
        try
        {
            using (var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            {
                long fileLen = fs.Length;
                string t; long ds, be;
                while (ReadBoxHeader(fs, fileLen, out t, out ds, out be))
                {
                    if (t == "moov")
                    {
                        double fps = ParseMoovForVideoFps(fs, be);
                        if (fps > 0) return Math.Round(fps, 3);
                    }
                    fs.Seek(be, SeekOrigin.Begin);
                }
            }
        }
        catch { }
        return 0;
    }

    private static double ParseMoovForVideoFps(Stream s, long moovEnd)
    {
        string t; long ds, be;
        while (ReadBoxHeader(s, moovEnd, out t, out ds, out be))
        {
            if (t == "trak")
            {
                double fps = ParseTrakForVideoFps(s, be);
                if (fps > 0) return fps;
            }
            s.Seek(be, SeekOrigin.Begin);
        }
        return 0;
    }

    private static double ParseTrakForVideoFps(Stream s, long trakEnd)
    {
        string t; long ds, be;
        while (ReadBoxHeader(s, trakEnd, out t, out ds, out be))
        {
            if (t == "mdia")
            {
                double fps = ParseMdiaForVideoFps(s, be);
                if (fps > 0) return fps;
            }
            s.Seek(be, SeekOrigin.Begin);
        }
        return 0;
    }

    private static double ParseMdiaForVideoFps(Stream s, long mdiaEnd)
    {
        bool isVideo = false;
        uint timescale = 0;
        long sttsDataStart = -1, sttsEnd = -1;
        string t; long ds, be;
        while (ReadBoxHeader(s, mdiaEnd, out t, out ds, out be))
        {
            if (t == "mdhd")
            {
                int ver = s.ReadByte();
                s.Seek(3, SeekOrigin.Current); // flags
                if (ver == 1) { s.Seek(16, SeekOrigin.Current); timescale = ReadBE32(s); }
                else { s.Seek(8, SeekOrigin.Current); timescale = ReadBE32(s); }
            }
            else if (t == "hdlr")
            {
                s.Seek(8, SeekOrigin.Current); // version+flags+pre_defined
                string hType = ReadFourCC(s);
                if (hType == "vide") isVideo = true;
            }
            else if (t == "minf")
            {
                FindStts(s, be, out sttsDataStart, out sttsEnd);
            }
            s.Seek(be, SeekOrigin.Begin);
        }
        if (!isVideo || timescale == 0 || sttsDataStart < 0) return 0;

        s.Seek(sttsDataStart + 4, SeekOrigin.Begin); // skip version+flags
        uint entryCount = ReadBE32(s);
        double totalSamples = 0, totalDelta = 0;
        for (uint i = 0; i < entryCount && s.Position + 8 <= sttsEnd; i++)
        {
            uint count = ReadBE32(s);
            uint delta = ReadBE32(s);
            totalSamples += count;
            totalDelta += (double)count * delta;
        }
        if (totalSamples > 0 && totalDelta > 0)
            return (timescale * totalSamples) / totalDelta;
        return 0;
    }

    private static void FindStts(Stream s, long parentEnd, out long sttsDataStart, out long sttsEnd)
    {
        sttsDataStart = -1; sttsEnd = -1;
        string t; long ds, be;
        while (ReadBoxHeader(s, parentEnd, out t, out ds, out be))
        {
            if (t == "stbl")
            {
                string t2; long ds2, be2;
                while (ReadBoxHeader(s, be, out t2, out ds2, out be2))
                {
                    if (t2 == "stts") { sttsDataStart = ds2; sttsEnd = be2; return; }
                    s.Seek(be2, SeekOrigin.Begin);
                }
            }
            s.Seek(be, SeekOrigin.Begin);
        }
    }

    private class VideoProbe
    {
        public string Codec = "";
        public string PixFmt = "";
        public string AudioCodec = "";
        public double Fps = 0;
        public double Duration = 0;
        public bool Compatible = true;
        public bool TryDirect = false;
        public bool CanRemux = false;
        public bool AudioCompatible = true;
    }

    private static double ParseRational(string s)
    {
        if (string.IsNullOrWhiteSpace(s)) return 0;
        string[] p = s.Trim().Split('/');
        double num, den;
        if (p.Length == 2 &&
            double.TryParse(p[0], NumberStyles.Float, CultureInfo.InvariantCulture, out num) &&
            double.TryParse(p[1], NumberStyles.Float, CultureInfo.InvariantCulture, out den) &&
            den > 0 && num > 0)
        {
            return num / den;
        }
        if (double.TryParse(s.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out num) && num > 0)
            return num;
        return 0;
    }

    private static void ClassifyPlayback(string ext, VideoProbe info)
    {
        string vc = (info.Codec ?? "").ToLowerInvariant();
        string pf = (info.PixFmt ?? "").ToLowerInvariant();
        string ac = (info.AudioCodec ?? "").ToLowerInvariant();
        bool audioOk = string.IsNullOrEmpty(ac) || ac == "aac" || ac == "mp3" || ac == "opus";
        bool h264PixOk = string.IsNullOrEmpty(pf) || pf == "yuv420p" || pf == "yuvj420p";

        info.AudioCompatible = audioOk;
        info.TryDirect = false;
        info.CanRemux = false;

        if (ext == ".mp4" || ext == ".m4v")
        {
            if (vc == "h264" && h264PixOk && audioOk)
            {
                info.Compatible = true;
                return;
            }
            if ((vc == "hevc" || vc == "h265" || vc == "av1" || vc == "vp9") && audioOk)
            {
                info.Compatible = true;
                info.TryDirect = true;
                return;
            }
            if (vc == "h264" && h264PixOk && !audioOk)
            {
                info.Compatible = false;
                info.CanRemux = true;
                return;
            }
            info.Compatible = false;
            return;
        }
        if (ext == ".mov")
        {
            if ((vc == "h264" && h264PixOk) || vc == "hevc" || vc == "h265")
            {
                if (audioOk)
                {
                    info.Compatible = true;
                    info.TryDirect = true;
                    info.CanRemux = (vc == "h264" && h264PixOk);
                    return;
                }
                if (vc == "h264" && h264PixOk)
                {
                    info.Compatible = false;
                    info.CanRemux = true;
                    return;
                }
            }
            info.Compatible = false;
            return;
        }
        if (ext == ".webm")
        {
            bool wAudioOk = string.IsNullOrEmpty(ac) || ac == "opus" || ac == "vorbis";
            info.AudioCompatible = wAudioOk;
            info.Compatible = (vc == "vp8" || vc == "vp9" || vc == "av1") && wAudioOk;
            return;
        }
        if (vc == "h264" && h264PixOk)
        {
            info.Compatible = false;
            info.CanRemux = true;
            return;
        }
        info.Compatible = false;
    }

    private VideoProbe ProbeVideo(string filePath)
    {
        var info = new VideoProbe();
        string ext = Path.GetExtension(filePath).ToLowerInvariant();
        double mp4Fps = DetectMp4Fps(filePath);
        if (mp4Fps > 0) info.Fps = mp4Fps;

        if (!string.IsNullOrEmpty(_ffprobePath))
        {
            try
            {
                var psi = new ProcessStartInfo();
                psi.FileName = _ffprobePath;
                psi.Arguments = "-v error -show_entries format=duration:stream=codec_type,codec_name,pix_fmt,avg_frame_rate,r_frame_rate -of default=noprint_wrappers=1 \"" + filePath + "\"";
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.CreateNoWindow = true;
                using (var proc = Process.Start(psi))
                {
                    string stdout = proc.StandardOutput.ReadToEnd();
                    proc.WaitForExit(10000);
                    string curType = "", curCodec = "", curPix = "", curAvg = "", curR = "";
                    string[] lines = (stdout + "\n[END]").Split(new[] { "\r\n", "\n" }, StringSplitOptions.None);
                    Action flushStream = () =>
                    {
                        if (curType == "video" && string.IsNullOrEmpty(info.Codec))
                        {
                            info.Codec = curCodec;
                            info.PixFmt = curPix;
                            double f = ParseRational(curAvg);
                            if (f <= 0 || f > 240) f = ParseRational(curR);
                            if (f > 0 && f <= 240) info.Fps = Math.Round(f, 3);
                        }
                        else if (curType == "audio" && string.IsNullOrEmpty(info.AudioCodec))
                        {
                            info.AudioCodec = curCodec;
                        }
                        curType = ""; curCodec = ""; curPix = ""; curAvg = ""; curR = "";
                    };
                    foreach (string raw in lines)
                    {
                        string l = raw.Trim();
                        if (l == "[END]") { flushStream(); break; }
                        int eq = l.IndexOf('=');
                        if (eq <= 0) continue;
                        string k = l.Substring(0, eq).Trim();
                        string v = l.Substring(eq + 1).Trim();
                        if (k == "codec_name" && !string.IsNullOrEmpty(curCodec)) flushStream();
                        if (k == "codec_type") curType = v;
                        else if (k == "codec_name") curCodec = v;
                        else if (k == "pix_fmt") curPix = v;
                        else if (k == "avg_frame_rate") curAvg = v;
                        else if (k == "r_frame_rate") curR = v;
                        else if (k == "duration" && info.Duration <= 0)
                        {
                            double durVal;
                            if (double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out durVal) && durVal > 0)
                                info.Duration = durVal;
                        }
                    }
                }
            }
            catch { }
        }

        if (!string.IsNullOrEmpty(info.Codec))
            ClassifyPlayback(ext, info);
        else
            info.Compatible = (ext == ".mp4" || ext == ".webm" || ext == ".m4v" || ext == ".mov");

        return info;
    }

    private static string SafeRelativePath(string baseDir, string rawRel, out string fullPath)
    {
        fullPath = null;
        if (string.IsNullOrWhiteSpace(rawRel)) return null;
        string norm = rawRel.Replace('\\', '/').TrimStart('/');
        string[] segs = norm.Split('/');
        if (segs.Length == 0) return null;
        char[] badChars = Path.GetInvalidFileNameChars();
        for (int i = 0; i < segs.Length; i++)
        {
            string s = segs[i];
            if (string.IsNullOrWhiteSpace(s) || s == "." || s == ".." || s.StartsWith(".")) return null;
            if (s.IndexOfAny(badChars) >= 0) return null;
        }
        string cleanRel = string.Join("/", segs);
        string rootFull = Path.GetFullPath(baseDir);
        if (!rootFull.EndsWith(Path.DirectorySeparatorChar.ToString())) rootFull += Path.DirectorySeparatorChar;
        string cand = Path.GetFullPath(Path.Combine(baseDir, cleanRel.Replace('/', Path.DirectorySeparatorChar)));
        if (!cand.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase)) return null;
        fullPath = cand;
        return cleanRel;
    }

    private string SafeRelativeVideoPath(string rawRel, out string fullPath)
    {
        return SafeRelativePath(_videoDir, rawRel, out fullPath);
    }

    private string FormatJobJson(TranscodeJob job, int queuePos)
    {
        double elapsed = job.State == "running" ? Math.Max(0, (DateTime.UtcNow - job.StartedUtc).TotalSeconds) : 0;
        return "{\"ok\":" + (job.State == "error" ? "false" : "true")
            + ",\"state\":" + JsonStr(job.State)
            + ",\"queuePos\":" + queuePos
            + ",\"percent\":" + job.Percent.ToString("0.0", CultureInfo.InvariantCulture)
            + ",\"outSec\":" + job.OutSec.ToString("0.00", CultureInfo.InvariantCulture)
            + ",\"totalSec\":" + job.TotalSec.ToString("0.00", CultureInfo.InvariantCulture)
            + ",\"speed\":" + JsonStr(job.Speed)
            + ",\"elapsedSec\":" + elapsed.ToString("0.0", CultureInfo.InvariantCulture)
            + ",\"transcoded\":" + (job.Transcoded ? "true" : "false")
            + ",\"mode\":" + JsonStr(job.Mode)
            + ",\"cached\":" + (job.Cached ? "true" : "false")
            + ",\"url\":" + JsonStr(job.Url)
            + ",\"codec\":" + JsonStr(job.Codec)
            + ",\"error\":" + (job.Error == null ? "null" : JsonStr(job.Error))
            + "}";
    }

    private void HandleTranscodeStatus(NetworkStream ns, string name)
    {
        if (name == null)
        {
            SendText(ns, 400, "Bad Request", "application/json; charset=utf-8", "{\"ok\":false,\"state\":\"error\",\"error\":\"Invalid video name\"}");
            return;
        }
        TranscodeJob job = null;
        int qPos = 0;
        lock (_transcodeLock)
        {
            _jobs.TryGetValue(name, out job);
            if (job != null && job.State == "queued")
            {
                int idx = _queue.IndexOf(job);
                qPos = idx >= 0 ? (idx + 1) : 1;
            }
        }
        if (job == null)
        {
            SendText(ns, 200, "OK", "application/json; charset=utf-8", "{\"ok\":true,\"state\":\"idle\",\"queuePos\":0,\"percent\":0}");
            return;
        }
        SendText(ns, 200, "OK", "application/json; charset=utf-8", FormatJobJson(job, qPos));
    }

    private void HandlePrecacheStatus(NetworkStream ns)
    {
        TranscodeJob active = null;
        int queued = 0, done = 0, errored = 0;
        lock (_transcodeLock)
        {
            foreach (var kv in _jobs)
            {
                var j = kv.Value;
                if (j.State == "running") active = j;
                else if (j.State == "queued") queued++;
                else if (j.State == "done") done++;
                else if (j.State == "error") errored++;
            }
        }
        int total = done + queued + (active != null ? 1 : 0);
        string json = "{"
            + "\"active\":" + (active == null ? "null" : JsonStr(active.VideoName))
            + ",\"percent\":" + (active == null ? "0" : active.Percent.ToString("0.0", CultureInfo.InvariantCulture))
            + ",\"speed\":" + JsonStr(active == null ? "" : active.Speed)
            + ",\"queued\":" + queued
            + ",\"done\":" + done
            + ",\"errored\":" + errored
            + ",\"total\":" + total
            + "}";
        SendText(ns, 200, "OK", "application/json; charset=utf-8", json);
    }

    private TranscodeJob EnqueueTranscode(string relName, string srcPath, VideoProbe probe, bool priority, out int queuePos)
    {
        var fi = new FileInfo(srcPath);
        string safeKey = Regex.Replace(relName, @"[^A-Za-z0-9._-]", "_");
        string cacheName = string.Format("{0}_{1}_{2}.mp4", safeKey, fi.Length, fi.LastWriteTimeUtc.Ticks);
        string cachePath = Path.Combine(_cacheDir, cacheName);

        queuePos = 0;
        lock (_transcodeLock)
        {
            if (File.Exists(cachePath) && new FileInfo(cachePath).Length > 0)
            {
                var doneJob = new TranscodeJob
                {
                    VideoName = relName,
                    SrcPath = srcPath,
                    CachePath = cachePath,
                    CacheName = cacheName,
                    Probe = probe,
                    State = "done",
                    Percent = 100.0,
                    OutSec = probe.Duration,
                    TotalSec = probe.Duration,
                    Transcoded = true,
                    Cached = true,
                    Url = "/video-cache/" + Uri.EscapeDataString(cacheName),
                    Codec = "h264 (yuv420p)"
                };
                _jobs[relName] = doneJob;
                return doneJob;
            }

            TranscodeJob existing;
            if (_jobs.TryGetValue(relName, out existing))
            {
                if (existing.State == "running") return existing;
                if (existing.State == "queued")
                {
                    if (priority)
                    {
                        _queue.Remove(existing);
                        _queue.Insert(0, existing);
                    }
                    queuePos = _queue.IndexOf(existing) + 1;
                    return existing;
                }
            }

            var job = new TranscodeJob
            {
                VideoName = relName,
                SrcPath = srcPath,
                CachePath = cachePath,
                CacheName = cacheName,
                Probe = probe,
                State = "queued",
                Percent = 0,
                OutSec = 0,
                TotalSec = probe.Duration,
                Speed = "",
                Transcoded = true,
                Mode = probe.CanRemux ? "remux" : "transcode",
                Cached = false,
                Codec = probe.CanRemux ? "h264 (copy)" : "h264 (yuv420p)",
                StartedUtc = DateTime.UtcNow
            };
            _jobs[relName] = job;
            if (priority) _queue.Insert(0, job);
            else _queue.Add(job);
            queuePos = _queue.IndexOf(job) + 1;

            if (!_workerRunning)
            {
                _workerRunning = true;
                ThreadPool.QueueUserWorkItem(_ => TranscodeWorkerLoop());
            }
            return job;
        }
    }

    private void TranscodeWorkerLoop()
    {
        while (_running)
        {
            TranscodeJob job = null;
            lock (_transcodeLock)
            {
                if (_queue.Count == 0)
                {
                    _workerRunning = false;
                    return;
                }
                job = _queue[0];
                _queue.RemoveAt(0);
                job.State = "running";
                job.StartedUtc = DateTime.UtcNow;
            }
            RunTranscodeJob(job);
        }
        lock (_transcodeLock) { _workerRunning = false; }
    }

    private bool ExecuteFfmpeg(TranscodeJob job, string args, string tmpPath, out string stderrOut, out int exitCode)
    {
        stderrOut = "";
        exitCode = -1;
        var psi = new ProcessStartInfo();
        psi.FileName = _ffmpegPath;
        psi.Arguments = args;
        psi.UseShellExecute = false;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.CreateNoWindow = true;

        var errBuf = new StringBuilder();
        using (var proc = Process.Start(psi))
        {
            lock (_transcodeLock) { _activeFfmpeg = proc; }
            proc.ErrorDataReceived += (s, ev) =>
            {
                if (ev.Data != null && errBuf.Length < 4000)
                    errBuf.AppendLine(ev.Data);
            };
            proc.BeginErrorReadLine();

            string line;
            while ((line = proc.StandardOutput.ReadLine()) != null)
            {
                int eq = line.IndexOf('=');
                if (eq <= 0) continue;
                string k = line.Substring(0, eq).Trim();
                string v = line.Substring(eq + 1).Trim();
                if (k == "out_time_us" || k == "out_time_ms")
                {
                    long us;
                    if (long.TryParse(v, out us) && us >= 0)
                    {
                        double sec = us / 1000000.0;
                        job.OutSec = sec;
                        if (job.TotalSec > 0)
                        {
                            double pct = (sec / job.TotalSec) * 100.0;
                            if (pct > 99.5) pct = 99.5;
                            if (pct < 0) pct = 0;
                            job.Percent = pct;
                        }
                    }
                }
                else if (k == "speed")
                {
                    if (v != "N/A") job.Speed = v;
                }
                else if (k == "progress" && v == "end")
                {
                    job.Percent = 99.5;
                }
            }
            proc.WaitForExit();
            lock (_transcodeLock) { if (_activeFfmpeg == proc) _activeFfmpeg = null; }
            exitCode = proc.ExitCode;
            stderrOut = errBuf.ToString();
            return _running && exitCode == 0 && File.Exists(tmpPath) && new FileInfo(tmpPath).Length > 0;
        }
    }

    private void RunTranscodeJob(TranscodeJob job)
    {
        if (File.Exists(job.CachePath) && new FileInfo(job.CachePath).Length > 0)
        {
            job.Percent = 100.0;
            job.Cached = true;
            job.Url = "/video-cache/" + Uri.EscapeDataString(job.CacheName);
            job.State = "done";
            return;
        }
        string tmpPath = job.CachePath + ".tmp.mp4";
        var sw = Stopwatch.StartNew();
        try
        {
            if (!Directory.Exists(_cacheDir)) Directory.CreateDirectory(_cacheDir);
            if (File.Exists(tmpPath)) File.Delete(tmpPath);

            bool ok = false;
            string stderr = "";
            int exitCode = -1;

            if (job.Probe != null && job.Probe.CanRemux)
            {
                job.Mode = "remux";
                job.Codec = "h264 (copy)";
                string audioArgs = job.Probe.AudioCompatible ? "-c:a copy" : "-c:a aac -b:a 128k";
                string remuxArgs = "-y -i \"" + job.SrcPath + "\" -map 0:v:0 -map 0:a:0? -c:v copy " + audioArgs + " -movflags +faststart -progress pipe:1 -nostats \"" + tmpPath + "\"";
                WriteLog("INFO", "REMUX", string.Format("Start {0} ({1}/{2}, audio={3}, {4:0.1}s) -> MP4 copy", job.VideoName, job.Probe.Codec, job.Probe.PixFmt, job.Probe.AudioCodec, job.Probe.Duration));
                ok = ExecuteFfmpeg(job, remuxArgs, tmpPath, out stderr, out exitCode);
                if (!ok && _running)
                {
                    WriteLog("WARN", "REMUX", string.Format("Remux failed for {0} (code {1}), falling back to H.264 re-encode", job.VideoName, exitCode));
                    try { if (File.Exists(tmpPath)) File.Delete(tmpPath); } catch { }
                    job.Percent = 0;
                    job.OutSec = 0;
                    job.Speed = "";
                }
            }

            if (!ok && _running)
            {
                job.Mode = "transcode";
                job.Codec = "h264 (yuv420p)";
                string transcodeArgs = "-y -i \"" + job.SrcPath + "\" -map 0:v:0 -map 0:a:0? -vf \"scale=trunc(iw/2)*2:trunc(ih/2)*2\" -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p -g 30 -keyint_min 15 -movflags +faststart -c:a aac -b:a 128k -progress pipe:1 -nostats \"" + tmpPath + "\"";
                WriteLog("INFO", "TRANSCODE", string.Format("Start {0} ({1}/{2}, {3:0.1}s) -> H.264 yuv420p", job.VideoName, job.Probe.Codec, job.Probe.PixFmt, job.Probe.Duration));
                ok = ExecuteFfmpeg(job, transcodeArgs, tmpPath, out stderr, out exitCode);
            }

            if (!_running)
            {
                job.Error = "서버 종료로 변환이 중단되었습니다.";
                job.State = "error";
            }
            else if (!ok)
            {
                job.Error = "ffmpeg 변환 실패 (code " + exitCode + ")";
                job.State = "error";
                WriteLog("ERROR", "TRANSCODE", job.Error + ": " + (stderr.Length > 300 ? stderr.Substring(stderr.Length - 300) : stderr));
            }
            else
            {
                if (File.Exists(job.CachePath)) File.Delete(job.CachePath);
                File.Move(tmpPath, job.CachePath);
                job.Percent = 100.0;
                if (job.TotalSec > 0) job.OutSec = job.TotalSec;
                job.Url = "/video-cache/" + Uri.EscapeDataString(job.CacheName);
                job.State = "done";
                string tag = job.Mode == "remux" ? "REMUX" : "TRANSCODE";
                WriteLog("INFO", tag, string.Format("Done {0} -> .web_cache/{1} ({2:0.1}s)", job.VideoName, job.CacheName, sw.Elapsed.TotalSeconds));
            }
        }
        catch (Exception ex)
        {
            lock (_transcodeLock) { _activeFfmpeg = null; }
            job.Error = "ffmpeg 실행 오류: " + ex.Message;
            job.State = "error";
            WriteLog("ERROR", "TRANSCODE", job.Error);
        }
        finally
        {
            try { if (File.Exists(tmpPath)) File.Delete(tmpPath); } catch { }
        }
    }

    private void HandleEnsurePlayable(NetworkStream ns, string relName, string srcPath, bool force, bool isAsync)
    {
        if (relName == null || srcPath == null)
        {
            SendText(ns, 400, "Bad Request", "application/json; charset=utf-8", "{\"ok\":false,\"state\":\"error\",\"error\":\"Invalid video name\"}");
            return;
        }
        if (!File.Exists(srcPath))
        {
            SendText(ns, 404, "Not Found", "application/json; charset=utf-8", "{\"ok\":false,\"state\":\"error\",\"error\":\"Video not found\"}");
            return;
        }

        var probe = ProbeVideo(srcPath);
        if (!force && probe.Compatible)
        {
            string[] parts = relName.Split('/');
            for (int i = 0; i < parts.Length; i++) parts[i] = Uri.EscapeDataString(parts[i]);
            SendText(ns, 200, "OK", "application/json; charset=utf-8",
                "{\"ok\":true,\"state\":\"done\",\"queuePos\":0,\"percent\":100,\"transcoded\":false,\"cached\":false,\"url\":" + JsonStr("/video/" + string.Join("/", parts)) + ",\"codec\":" + JsonStr(probe.Codec) + "}");
            return;
        }

        if (string.IsNullOrEmpty(_ffmpegPath))
        {
            SendText(ns, 500, "Internal Server Error", "application/json; charset=utf-8",
                "{\"ok\":false,\"state\":\"error\",\"error\":\"ffmpeg가 설치되어 있지 않아 자동 코덱 변환을 할 수 없습니다.\"}");
            return;
        }

        int qPos;
        var job = EnqueueTranscode(relName, srcPath, probe, true, out qPos);

        if (isAsync)
        {
            SendText(ns, 200, "OK", "application/json; charset=utf-8", FormatJobJson(job, qPos));
            return;
        }

        while (job.State == "queued" || job.State == "running") Thread.Sleep(200);
        int code = job.State == "error" ? 500 : 200;
        string reason = job.State == "error" ? "Internal Server Error" : "OK";
        SendText(ns, code, reason, "application/json; charset=utf-8", FormatJobJson(job, 0));
    }

    private void CollectVideosRecursive(string dir, string relPrefix, HashSet<string> exts, List<VideoFileEntry> list)
    {
        try
        {
            foreach (var f in Directory.GetFiles(dir))
            {
                var fi = new FileInfo(f);
                if (!exts.Contains(fi.Extension)) continue;
                string rel = string.IsNullOrEmpty(relPrefix) ? fi.Name : (relPrefix + "/" + fi.Name);
                string stem = Path.GetFileNameWithoutExtension(fi.Name);
                string relNoExt = string.IsNullOrEmpty(relPrefix) ? stem : (relPrefix + "/" + stem);
                string flatStem = Regex.Replace(relNoExt, @"[/\\]+", "_");
                list.Add(new VideoFileEntry { RelName = rel, Info = fi, Stem = stem, RelStem = relNoExt, FlatStem = flatStem });
            }
            foreach (var sub in Directory.GetDirectories(dir))
            {
                string subName = Path.GetFileName(sub);
                if (string.IsNullOrEmpty(subName) || subName.StartsWith(".")) continue;
                string nextPrefix = string.IsNullOrEmpty(relPrefix) ? subName : (relPrefix + "/" + subName);
                CollectVideosRecursive(sub, nextPrefix, exts, list);
            }
        }
        catch { }
    }

    private void CollectAssRecursive(string dir, string relPrefix, List<string> list, bool skipLogs)
    {
        try
        {
            foreach (var f in Directory.GetFiles(dir, "*.ass"))
            {
                string name = Path.GetFileName(f);
                string rel = string.IsNullOrEmpty(relPrefix) ? name : (relPrefix + "/" + name);
                list.Add(rel);
            }
            foreach (var sub in Directory.GetDirectories(dir))
            {
                string subName = Path.GetFileName(sub);
                if (string.IsNullOrEmpty(subName) || subName.StartsWith(".")) continue;
                if (skipLogs && string.IsNullOrEmpty(relPrefix) && subName.Equals("logs", StringComparison.OrdinalIgnoreCase)) continue;
                string nextPrefix = string.IsNullOrEmpty(relPrefix) ? subName : (relPrefix + "/" + subName);
                CollectAssRecursive(sub, nextPrefix, list, skipLogs);
            }
        }
        catch { }
    }

    private void SendVideosJson(NetworkStream ns)
    {
        var exts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".mp4", ".webm", ".mov", ".mkv", ".avi", ".m4v", ".ts", ".mts", ".wmv", ".flv", ".3gp", ".mpg", ".mpeg" };
        var outAss = new List<string>();
        var refAss = new List<string>();
        if (Directory.Exists(_outputDir)) CollectAssRecursive(_outputDir, "", outAss, true);
        if (Directory.Exists(_assDir)) CollectAssRecursive(_assDir, "", refAss, false);
        outAss.Sort(StringComparer.OrdinalIgnoreCase);
        refAss.Sort(StringComparer.OrdinalIgnoreCase);

        var sb = new StringBuilder();
        sb.Append("{\"ffmpeg\":").Append(HasFfmpeg ? "true" : "false").Append(",\"videos\":[");
        if (Directory.Exists(_videoDir))
        {
            var files = new List<VideoFileEntry>();
            CollectVideosRecursive(_videoDir, "", exts, files);
            files.Sort((a, b) => string.Compare(a.RelName, b.RelName, StringComparison.OrdinalIgnoreCase));

            var stemCounts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            foreach (var e in files)
            {
                int c;
                stemCounts.TryGetValue(e.Stem, out c);
                stemCounts[e.Stem] = c + 1;
            }

            bool first = true;
            foreach (var entry in files)
            {
                var fi = entry.Info;
                var probe = ProbeVideo(fi.FullName);
                double fps = probe.Fps;
                bool dupStem = stemCounts[entry.Stem] > 1;

                // Prefer mirrored folder path (e.g. raw/p07_gross_motor_1.ass), fall back to legacy flat/root match
                string outMatch = MatchAssFile(outAss, entry.RelStem, fps)
                    ?? MatchAssFile(outAss, entry.FlatStem, fps)
                    ?? (!dupStem ? MatchAssFile(outAss, entry.Stem, fps) : null);
                string refMatch = MatchAssFile(refAss, entry.RelStem, fps)
                    ?? MatchAssFile(refAss, entry.FlatStem, fps)
                    ?? (!dupStem ? MatchAssFile(refAss, entry.Stem, fps) : null);
                string loadFile = outMatch ?? refMatch;
                string loadSource = outMatch != null ? "output" : (refMatch != null ? "ass" : "none");
                string defAss = outMatch ?? (entry.RelStem + ".ass");

                // Automatically enqueue incompatible videos for background sequential pre-transcoding
                if (!probe.Compatible && HasFfmpeg)
                {
                    int dummyPos;
                    EnqueueTranscode(entry.RelName, fi.FullName, probe, false, out dummyPos);
                }

                if (!first) sb.Append(',');
                first = false;
                sb.Append("{")
                  .Append("\"name\":").Append(JsonStr(entry.RelName)).Append(",")
                  .Append("\"stem\":").Append(JsonStr(entry.RelStem)).Append(",")
                  .Append("\"size\":").Append(fi.Length).Append(",")
                  .Append("\"fps\":").Append(fps.ToString(CultureInfo.InvariantCulture)).Append(",")
                  .Append("\"codec\":").Append(JsonStr(probe.Codec)).Append(",")
                  .Append("\"pixFmt\":").Append(JsonStr(probe.PixFmt)).Append(",")
                  .Append("\"compatible\":").Append(probe.Compatible ? "true" : "false").Append(",")
                  .Append("\"tryDirect\":").Append(probe.TryDirect ? "true" : "false").Append(",")
                  .Append("\"canRemux\":").Append(probe.CanRemux ? "true" : "false").Append(",")
                  .Append("\"outputAss\":").Append(outMatch == null ? "null" : JsonStr(outMatch)).Append(",")
                  .Append("\"refAss\":").Append(refMatch == null ? "null" : JsonStr(refMatch)).Append(",")
                  .Append("\"loadFile\":").Append(loadFile == null ? "null" : JsonStr(loadFile)).Append(",")
                  .Append("\"loadSource\":").Append(JsonStr(loadSource)).Append(",")
                  .Append("\"defaultAss\":").Append(JsonStr(defAss))
                  .Append("}");
            }
        }
        sb.Append("]}");
        SendText(ns, 200, "OK", "application/json; charset=utf-8", sb.ToString());
    }

    private void SendVideo(HttpReq req, NetworkStream ns, string filePath)
    {
        var fi = new FileInfo(filePath);
        long total = fi.Length;
        long start = 0, end = total - 1;
        bool isRange = false;

        string rangeHeader;
        if (req.Headers.TryGetValue("Range", out rangeHeader))
        {
            var m = Regex.Match(rangeHeader, @"^bytes=(\d*)-(\d*)$");
            if (m.Success)
            {
                isRange = true;
                if (!string.IsNullOrEmpty(m.Groups[1].Value)) start = long.Parse(m.Groups[1].Value);
                if (!string.IsNullOrEmpty(m.Groups[2].Value)) end = long.Parse(m.Groups[2].Value);
                if (end >= total) end = total - 1;
            }
        }

        if (start < 0 || start > end)
        {
            string h416 = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */" + total + "\r\nConnection: close\r\n\r\n";
            byte[] b416 = Encoding.ASCII.GetBytes(h416);
            ns.Write(b416, 0, b416.Length);
            return;
        }

        long chunkLen = end - start + 1;
        string mime = GetMime(filePath);
        var hdr = new StringBuilder();
        hdr.Append(isRange ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n");
        hdr.Append("Content-Type: ").Append(mime).Append("\r\n");
        hdr.Append("Accept-Ranges: bytes\r\n");
        if (isRange) hdr.Append("Content-Range: bytes ").Append(start).Append('-').Append(end).Append('/').Append(total).Append("\r\n");
        hdr.Append("Content-Length: ").Append(chunkLen).Append("\r\n");
        hdr.Append("Cache-Control: no-store\r\n");
        hdr.Append("Connection: close\r\n\r\n");

        byte[] hdrBytes = Encoding.ASCII.GetBytes(hdr.ToString());
        ns.Write(hdrBytes, 0, hdrBytes.Length);

        using (var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        {
            fs.Seek(start, SeekOrigin.Begin);
            var buf = new byte[262144];
            long rem = chunkLen;
            while (rem > 0)
            {
                int toRead = (int)Math.Min(buf.Length, rem);
                int r = fs.Read(buf, 0, toRead);
                if (r <= 0) break;
                ns.Write(buf, 0, r);
                rem -= r;
            }
        }
    }

    private static void SendText(NetworkStream ns, int code, string reason, string contentType, string text)
    {
        SendBytes(ns, code, reason, contentType, Encoding.UTF8.GetBytes(text));
    }

    private static void SendBytes(NetworkStream ns, int code, string reason, string contentType, byte[] data)
    {
        string hdr = "HTTP/1.1 " + code + " " + reason + "\r\n"
                   + "Content-Type: " + contentType + "\r\n"
                   + "Content-Length: " + data.Length + "\r\n"
                   + "Cache-Control: no-store\r\n"
                   + "Connection: close\r\n\r\n";
        byte[] hb = Encoding.ASCII.GetBytes(hdr);
        ns.Write(hb, 0, hb.Length);
        ns.Write(data, 0, data.Length);
    }

    private static string SafeName(string name)
    {
        if (string.IsNullOrWhiteSpace(name)) return null;
        string leaf = Path.GetFileName(name);
        if (leaf != name || name.Contains("..") || name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0) return null;
        return leaf;
    }

    private static string GetMime(string path)
    {
        switch (Path.GetExtension(path).ToLowerInvariant())
        {
            case ".mp4":  return "video/mp4";
            case ".webm": return "video/webm";
            case ".mov":  return "video/quicktime";
            case ".mkv":  return "video/x-matroska";
            case ".avi":  return "video/x-msvideo";
            default:      return "application/octet-stream";
        }
    }

    private static string JsonStr(string s)
    {
        if (s == null) return "null";
        var sb = new StringBuilder(s.Length + 8);
        sb.Append('"');
        foreach (char c in s)
        {
            switch (c)
            {
                case '"':  sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\b': sb.Append("\\b"); break;
                case '\f': sb.Append("\\f"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                default:
                    if (c < 32) sb.AppendFormat("\\u{0:x4}", (int)c);
                    else sb.Append(c);
                    break;
            }
        }
        sb.Append('"');
        return sb.ToString();
    }
}
'@

Add-Type -TypeDefinition $csCode -Language CSharp

$server = New-Object MiniAssServer($RootDir, $AppDir)
if (-not $server.Start($Port)) {
    Write-Error "Failed to bind any port starting at $Port"
    exit 1
}

$url = "http://127.0.0.1:$($server.Port)/"
Write-Host "=====================================================" -ForegroundColor Cyan
Write-Host " Bayley-4 ASS Annotator (GM / FM / CG)" -ForegroundColor Green
Write-Host " URL    : $url" -ForegroundColor Yellow
Write-Host " Output : $(Join-Path $RootDir 'output')"
Write-Host " Logs   : $(Join-Path $RootDir 'output\logs')"
Write-Host " Close this window (or press Ctrl+C) to stop."
Write-Host "=====================================================" -ForegroundColor Cyan

if (-not $NoBrowser) {
    Start-Process $url
}

try {
    $server.RunLoop()
} finally {
    $server.Stop()
}
