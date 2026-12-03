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
    private readonly string _assDir;
    private readonly string _outputDir;
    private readonly string _logDir;
    private readonly string _configDir;
    private readonly object _logLock = new object();
    private TcpListener _listener;
    private volatile bool _running;
    public int Port { get; private set; }

    public MiniAssServer(string rootDir, string appDir)
    {
        _rootDir   = rootDir;
        _appDir    = appDir;
        _videoDir  = Path.Combine(rootDir, "video");
        _assDir    = Path.Combine(rootDir, "ass");
        _outputDir = Path.Combine(rootDir, "output");
        _logDir    = Path.Combine(_outputDir, "logs");
        _configDir = Path.Combine(rootDir, "config");
        if (!Directory.Exists(_outputDir)) Directory.CreateDirectory(_outputDir);
        if (!Directory.Exists(_logDir)) Directory.CreateDirectory(_logDir);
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
    }

    private void HandleClient(TcpClient client)
    {
        using (client)
        {
            client.ReceiveTimeout = 15000;
            client.SendTimeout = 30000;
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
        if (req.Method == "GET" && req.Path == "/api/config")
        {
            string mdPath = Path.Combine(_configDir, "bayley_4_gross_motor_subtest_ko.md");
            if (!File.Exists(mdPath) && Directory.Exists(_configDir))
            {
                string[] koMds = Directory.GetFiles(_configDir, "*_ko.md");
                if (koMds.Length > 0) mdPath = koMds[0];
                else
                {
                    string[] anyMds = Directory.GetFiles(_configDir, "*.md");
                    if (anyMds.Length > 0) mdPath = anyMds[0];
                }
            }
            string mdText = File.Exists(mdPath) ? File.ReadAllText(mdPath, Encoding.UTF8) : "";
            string mdFile = File.Exists(mdPath) ? Path.GetFileName(mdPath) : "";

            string agPath = Path.Combine(_configDir, "action_group.json");
            string mkPath = Path.Combine(_configDir, "motion_ko.json");
            string ag = File.Exists(agPath) ? File.ReadAllText(agPath, Encoding.UTF8) : "{\"actions\":{},\"clusters\":{}}";
            string mk = File.Exists(mkPath) ? File.ReadAllText(mkPath, Encoding.UTF8) : "{}";
            SendText(ns, 200, "OK", "application/json; charset=utf-8",
                "{\"markdown_file\":" + JsonStr(mdFile) + ",\"markdown\":" + JsonStr(mdText) + ",\"action_group\":" + ag + ",\"motion_ko\":" + mk + "}");
            return;
        }
        if (req.Method == "GET" && req.Path == "/api/videos")
        {
            SendVideosJson(ns);
            return;
        }
        if (req.Method == "GET" && req.Path == "/api/ass")
        {
            string name = SafeName(req.Query.ContainsKey("name") ? req.Query["name"] : null);
            string source = req.Query.ContainsKey("source") ? req.Query["source"] : "auto";
            if (name == null) { SendText(ns, 400, "Bad Request", "application/json; charset=utf-8", "{\"error\":\"Invalid file name\"}"); return; }

            string outPath = Path.Combine(_outputDir, name);
            string refPath = Path.Combine(_assDir, name);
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
            string name = SafeName(req.Query.ContainsKey("name") ? req.Query["name"] : null);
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
            string full = Path.Combine(_outputDir, name);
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
            string name = SafeName(req.Path.Substring(7));
            if (name == null) { SendText(ns, 400, "Bad Request", "text/plain", "Invalid name"); return; }
            string full = Path.Combine(_videoDir, name);
            if (!File.Exists(full)) { SendText(ns, 404, "Not Found", "text/plain", "Video not found"); return; }
            SendVideo(req, ns, full);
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
        if (list.Contains(stem + ".ass")) return stem + ".ass";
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
        foreach (var af in list)
        {
            if (af.StartsWith(stem, StringComparison.OrdinalIgnoreCase)) return af;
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

    private void SendVideosJson(NetworkStream ns)
    {
        var exts = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".mp4", ".webm", ".mov", ".mkv", ".avi", ".m4v" };
        var outAss = new List<string>();
        var refAss = new List<string>();
        if (Directory.Exists(_outputDir))
            foreach (var f in Directory.GetFiles(_outputDir, "*.ass")) outAss.Add(Path.GetFileName(f));
        if (Directory.Exists(_assDir))
            foreach (var f in Directory.GetFiles(_assDir, "*.ass")) refAss.Add(Path.GetFileName(f));
        outAss.Sort(StringComparer.OrdinalIgnoreCase);
        refAss.Sort(StringComparer.OrdinalIgnoreCase);

        var sb = new StringBuilder();
        sb.Append("{\"videos\":[");
        if (Directory.Exists(_videoDir))
        {
            var files = new List<FileInfo>();
            foreach (var f in Directory.GetFiles(_videoDir))
            {
                var fi = new FileInfo(f);
                if (exts.Contains(fi.Extension)) files.Add(fi);
            }
            files.Sort((a, b) => string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase));

            bool first = true;
            foreach (var fi in files)
            {
                string stem = Path.GetFileNameWithoutExtension(fi.Name);
                double fps = DetectMp4Fps(fi.FullName);
                string outMatch = MatchAssFile(outAss, stem, fps);
                string refMatch = MatchAssFile(refAss, stem, fps);
                string loadFile = outMatch ?? refMatch;
                string loadSource = outMatch != null ? "output" : (refMatch != null ? "ass" : "none");
                string defAss = outMatch ?? refMatch ?? (stem + ".ass");

                if (!first) sb.Append(',');
                first = false;
                sb.Append("{")
                  .Append("\"name\":").Append(JsonStr(fi.Name)).Append(",")
                  .Append("\"stem\":").Append(JsonStr(stem)).Append(",")
                  .Append("\"size\":").Append(fi.Length).Append(",")
                  .Append("\"fps\":").Append(fps.ToString(System.Globalization.CultureInfo.InvariantCulture)).Append(",")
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
Write-Host " Bayley Gross Motor ASS Annotator" -ForegroundColor Green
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
