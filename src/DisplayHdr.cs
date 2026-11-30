using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class DisplayHdr
{
    private const uint GetAdvancedColorInfo2 = 15;
    private const uint SetWindowsHdrState = 16;
    private const uint HdrSupportedFlag = 1u << 4;
    // The user setting can be enabled while ActiveMode is SDR.
    private const uint HdrUserEnabledFlag = 1u << 5;

    private const uint ProcessQueryLimitedInformation = 0x1000;
    private const uint ProcessSynchronize = 0x00100000;
    private const uint StillActive = 259;
    private const uint WaitTimeout = 258;

    private static readonly Regex StartedRegex = new Regex(
        @"^\[F (?<time>\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] ===== Parsec: Started =====$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly byte[] BytesConnected = Encoding.ASCII.GetBytes("connected.");
    private static readonly byte[] BytesDisconnected = Encoding.ASCII.GetBytes("disconnected.");
    private static readonly byte[] BytesOwner = Encoding.ASCII.GetBytes("hosting: Initial Username ");
    private static readonly byte[] BytesStartedMarker = Encoding.ASCII.GetBytes("===== Parsec: Started =====");
    private static readonly byte[] BytesFps = Encoding.ASCII.GetBytes("] FPS:");
    private static readonly byte[] BytesDxgi = Encoding.ASCII.GetBytes("dxgi");
    private static readonly byte[] BytesNetBud = Encoding.ASCII.GetBytes("= BUD|");

    // Sizes and fields from the Windows SDK (winuser.h and wingdi.h).
    [StructLayout(LayoutKind.Explicit, Size = 72)]
    private struct DisplayPath
    {
        [FieldOffset(0)] public long SourceAdapter;
        [FieldOffset(8)] public uint SourceId;
        [FieldOffset(20)] public long TargetAdapter;
        [FieldOffset(28)] public uint TargetId;
        [FieldOffset(36)] public int Technology;
        [FieldOffset(60)] public int Available;
    }

    [StructLayout(LayoutKind.Explicit, Size = 64)]
    private struct DisplayMode { [FieldOffset(0)] public uint InfoType; }

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct Header
    {
        public uint Type, Size;
        public long Adapter;
        public uint Id;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 4)]
    private struct TargetName
    {
        public Header Header;
        public uint Flags;
        public int Technology;
        public ushort Manufacturer, Product;
        public uint Connector;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DevicePath;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct ColorInfo
    {
        public Header Header;
        public uint Flags, Encoding, BitsPerChannel, ActiveMode;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    private struct HdrState
    {
        public Header Header;
        public uint Enable;
    }

    private static readonly uint TargetNameSize = (uint)Marshal.SizeOf(typeof(TargetName));
    private static readonly uint ColorInfoSize = (uint)Marshal.SizeOf(typeof(ColorInfo));
    private static readonly uint HdrStateSize = (uint)Marshal.SizeOf(typeof(HdrState));

    internal sealed class SafeNativeProcessHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        private SafeNativeProcessHandle() : base(true) { }

        protected override bool ReleaseHandle()
        {
            return CloseHandle(handle);
        }
    }

    [DllImport("user32.dll")]
    private static extern int GetDisplayConfigBufferSizes(uint flags, out uint paths, out uint modes);
    [DllImport("user32.dll")]
    private static extern int QueryDisplayConfig(uint flags, ref uint pathCount, [Out] DisplayPath[] paths,
        ref uint modeCount, [Out] DisplayMode[] modes, IntPtr topology);
    [DllImport("user32.dll", EntryPoint = "DisplayConfigGetDeviceInfo")]
    private static extern int GetTargetName(ref TargetName packet);
    [DllImport("user32.dll", EntryPoint = "DisplayConfigGetDeviceInfo")]
    private static extern int GetColorInfo(ref ColorInfo packet);
    [DllImport("user32.dll", EntryPoint = "DisplayConfigSetDeviceInfo")]
    private static extern int SetHdrState(ref HdrState packet);
    [DllImport("kernel32.dll")]
    public static extern uint WTSGetActiveConsoleSessionId();

    [StructLayout(LayoutKind.Explicit, Size = 52)]
    private struct FileInfo
    {
        [FieldOffset(28)] public uint Volume;
        [FieldOffset(44)] public uint IndexHigh;
        [FieldOffset(48)] public uint IndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfo info);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeNativeProcessHandle OpenProcess(uint desiredAccess, bool inheritHandle, int processId);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessTimes(SafeNativeProcessHandle handle, out long creation, out long exit, out long kernel, out long user);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(SafeNativeProcessHandle handle, out uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(SafeNativeProcessHandle handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ProcessIdToSessionId(uint processId, out uint sessionId);

    public static string FileIdentity(SafeFileHandle file)
    {
        FileInfo info;
        if (!GetFileInformationByHandle(file, out info))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        return String.Format("{0}:{1}:{2}", info.Volume, info.IndexHigh, info.IndexLow);
    }

    public sealed class Target
    {
        public string Name, DevicePath;
        public long SourceAdapter, TargetAdapter;
        public uint SourceId, TargetId, ActiveColorMode, Connector;
        public ushort Manufacturer, Product;
        public int Technology, ColorError;
        public bool Available, HdrSupported, WindowsUseHdr, LimitedByPolicy;

        public string StableKey
        {
            get
            {
                return String.Format(CultureInfo.InvariantCulture, "{0}|{1:X4}:{2:X4}|{3}|{4}",
                    DevicePath ?? String.Empty, Manufacturer, Product, Connector, Technology);
            }
        }

        public string TopologyKey
        {
            get
            {
                return String.Format(CultureInfo.InvariantCulture, "{0}|{1}:{2}|{3}:{4}|{5}|{6}",
                    DevicePath ?? String.Empty, SourceAdapter, SourceId, TargetAdapter, TargetId, Technology, Available);
            }
        }
    }

    public sealed class HostProcessHandle : IDisposable
    {
        private SafeNativeProcessHandle handle;
        private readonly bool hasSynchronize;
        public readonly int ProcessId;
        public readonly uint SessionId;
        public readonly DateTime CreationTimeLocal;
        public readonly DateTime CreationTimeUtc;

        internal HostProcessHandle(SafeNativeProcessHandle handle, bool hasSynchronize, int processId, uint sessionId, DateTime creationUtc)
        {
            this.handle = handle;
            this.hasSynchronize = hasSynchronize;
            this.ProcessId = processId;
            this.SessionId = sessionId;
            this.CreationTimeUtc = creationUtc;
            this.CreationTimeLocal = creationUtc.ToLocalTime();
        }

        public bool IsAlive()
        {
            if (handle == null || handle.IsInvalid || handle.IsClosed) return false;
            if (hasSynchronize)
            {
                return WaitForSingleObject(handle, 0) == WaitTimeout;
            }
            uint code;
            return GetExitCodeProcess(handle, out code) && code == StillActive;
        }

        public void Dispose()
        {
            if (handle != null)
            {
                handle.Dispose();
                handle = null;
            }
        }
    }

    public static HostProcessHandle TryFindHostProcess(string processName, uint sessionId)
    {
        Process[] procs = Process.GetProcessesByName(processName);
        HostProcessHandle earliest = null;
        try
        {
            for (int i = 0; i < procs.Length; i++)
            {
                Process p = procs[i];
                int pid;
                try { pid = p.Id; } catch { continue; }
                uint procSession;
                if (!ProcessIdToSessionId((uint)pid, out procSession) || procSession != sessionId) continue;

                bool hasSync = true;
                SafeNativeProcessHandle h = OpenProcess(ProcessQueryLimitedInformation | ProcessSynchronize, false, pid);
                if (h == null || h.IsInvalid)
                {
                    if (h != null) h.Dispose();
                    hasSync = false;
                    h = OpenProcess(ProcessQueryLimitedInformation, false, pid);
                }
                if (h == null || h.IsInvalid)
                {
                    if (h != null) h.Dispose();
                    continue;
                }

                long created, exit, kernel, user;
                if (!GetProcessTimes(h, out created, out exit, out kernel, out user))
                {
                    h.Dispose();
                    continue;
                }
                DateTime createdUtc = DateTime.FromFileTimeUtc(created);
                var candidate = new HostProcessHandle(h, hasSync, pid, procSession, createdUtc);
                if (!candidate.IsAlive())
                {
                    candidate.Dispose();
                    continue;
                }
                if (earliest == null || candidate.CreationTimeUtc < earliest.CreationTimeUtc)
                {
                    if (earliest != null) earliest.Dispose();
                    earliest = candidate;
                }
                else
                {
                    candidate.Dispose();
                }
            }
            return earliest;
        }
        finally
        {
            for (int i = 0; i < procs.Length; i++)
            {
                try { procs[i].Dispose(); } catch { }
            }
        }
    }

    public static bool HasHostProcess(string processName, uint sessionId)
    {
        using (HostProcessHandle h = TryFindHostProcess(processName, sessionId))
        {
            return h != null;
        }
    }

    public sealed class LogSignalWaiter : IDisposable
    {
        private readonly AutoResetEvent signal = new AutoResetEvent(false);
        private FileSystemWatcher logWatcher;
        private FileSystemWatcher stopWatcher;
        private int disposed;

        public LogSignalWaiter(string logPath, string stopPath)
        {
            logWatcher = TryCreateWatcher(logPath);
            if (!String.IsNullOrEmpty(stopPath))
            {
                string logDir = SafeDirectory(logPath);
                string stopDir = SafeDirectory(stopPath);
                if (!String.Equals(logDir, stopDir, StringComparison.OrdinalIgnoreCase) ||
                    !String.Equals(Path.GetFileName(logPath), Path.GetFileName(stopPath), StringComparison.OrdinalIgnoreCase))
                {
                    stopWatcher = TryCreateWatcher(stopPath);
                }
            }
        }

        private static string SafeDirectory(string filePath)
        {
            if (String.IsNullOrEmpty(filePath)) return null;
            try { return Path.GetDirectoryName(filePath); } catch { return null; }
        }

        private FileSystemWatcher TryCreateWatcher(string filePath)
        {
            string dir = SafeDirectory(filePath);
            string file = String.IsNullOrEmpty(filePath) ? null : Path.GetFileName(filePath);
            if (String.IsNullOrEmpty(dir) || String.IsNullOrEmpty(file) || !Directory.Exists(dir)) return null;
            try
            {
                var w = new FileSystemWatcher(dir, file);
                w.NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.Size | NotifyFilters.FileName | NotifyFilters.CreationTime;
                w.IncludeSubdirectories = false;
                w.Changed += OnFsEvent;
                w.Created += OnFsEvent;
                w.Deleted += OnFsEvent;
                w.Renamed += OnRenamedEvent;
                w.Error += OnErrorEvent;
                w.EnableRaisingEvents = true;
                return w;
            }
            catch
            {
                return null;
            }
        }

        private void Signal()
        {
            if (Thread.VolatileRead(ref disposed) != 0) return;
            try { signal.Set(); } catch (ObjectDisposedException) { }
        }

        private void OnFsEvent(object sender, FileSystemEventArgs e) { Signal(); }
        private void OnRenamedEvent(object sender, RenamedEventArgs e) { Signal(); }
        private void OnErrorEvent(object sender, ErrorEventArgs e) { Signal(); }

        public bool Wait(int timeoutMs)
        {
            if (Thread.VolatileRead(ref disposed) != 0) return false;
            if (timeoutMs < 0) timeoutMs = 0;
            return signal.WaitOne(timeoutMs);
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref disposed, 1) != 0) return;
            if (logWatcher != null)
            {
                try { logWatcher.EnableRaisingEvents = false; } catch { }
                logWatcher.Dispose();
                logWatcher = null;
            }
            if (stopWatcher != null)
            {
                try { stopWatcher.EnableRaisingEvents = false; } catch { }
                stopWatcher.Dispose();
                stopWatcher = null;
            }
            signal.Dispose();
        }
    }

    public sealed class LogPollResult
    {
        public static readonly LogPollResult Empty = new LogPollResult
        {
            Changed = false,
            Rotated = false,
            Restarted = false,
            HasMore = false,
            Lines = new string[0]
        };

        public bool Changed;
        public bool Rotated;
        public bool Restarted;
        public bool HasMore;
        public DateTime? StartTime;
        public string[] Lines;
    }

    public sealed class LogOpenResult
    {
        public string Identity;
        public long Offset;
        public bool HasStartMarker;
        public DateTime? StartTime;
        public string[] RelevantLines;
        public LogTailer Tailer;
    }

    public sealed class LogTailer
    {
        private const int FingerprintSize = 32;
        private const int PollBufferSize = 65536; // < 85KB .NET 4.x LOH threshold
        private const int MaxLineBytes = 65536;

        public readonly string Path;
        public string Identity { get; private set; }
        public long Offset { get; private set; }
        public DateTime? StartTime { get; private set; }
        public bool HasStartMarker { get; private set; }
        private byte[] tailFingerprint;
        private readonly byte[] pollBuffer = new byte[PollBufferSize];
        private readonly byte[] fpVerifyBuf = new byte[FingerprintSize];

        private LogTailer(string path, string identity, long offset, byte[] fingerprint, bool hasStartMarker, DateTime? startTime)
        {
            this.Path = path;
            this.Identity = identity;
            this.Offset = offset;
            this.tailFingerprint = fingerprint;
            this.HasStartMarker = hasStartMarker;
            this.StartTime = startTime;
        }

        private static bool EndsWithAscii(byte[] buf, int start, int len, byte[] suffix)
        {
            int slen = suffix.Length;
            if (len < slen) return false;
            int offset = start + len - slen;
            for (int i = 0; i < slen; i++)
            {
                if (buf[offset + i] != suffix[i]) return false;
            }
            return true;
        }

        private static bool ContainsAscii(byte[] buf, int start, int len, byte[] needle)
        {
            int nlen = needle.Length;
            if (len < nlen) return false;
            int last = start + len - nlen;
            byte first = needle[0];
            for (int i = start; i <= last; i++)
            {
                if (buf[i] != first) continue;
                bool match = true;
                for (int j = 1; j < nlen; j++)
                {
                    if (buf[i + j] != needle[j]) { match = false; break; }
                }
                if (match) return true;
            }
            return false;
        }

        private static bool IsStartedCandidate(byte[] buf, int start, int len)
        {
            return len >= 40 && buf[start] == (byte)'[' && buf[start + 1] == (byte)'F' &&
                   ContainsAscii(buf, start, len, BytesStartedMarker);
        }

        // Open() only needs lines required to rebuild active client state and console owner (no historical FPS/dxgi/net).
        private static bool IsStartupLifecycleBytes(byte[] buf, int start, int len)
        {
            if (len < 25 || buf[start] != (byte)'[') return false;
            if (buf[start + 1] == (byte)'I')
            {
                return EndsWithAscii(buf, start, len, BytesConnected) ||
                       EndsWithAscii(buf, start, len, BytesDisconnected);
            }
            if (buf[start + 1] == (byte)'D')
            {
                return ContainsAscii(buf, start, len, BytesOwner);
            }
            return false;
        }

        // Poll() pre-filters in C# before UTF-8 decoding: keeps lifecycle events, owner, and live stream heartbeats.
        private static bool IsPollRelevantBytes(byte[] buf, int start, int len)
        {
            if (len < 25 || buf[start] != (byte)'[') return false;
            byte level = buf[start + 1];
            if (level == (byte)'I')
            {
                return EndsWithAscii(buf, start, len, BytesConnected) ||
                       EndsWithAscii(buf, start, len, BytesDisconnected) ||
                       ContainsAscii(buf, start, len, BytesFps);
            }
            if (level == (byte)'D')
            {
                return ContainsAscii(buf, start, len, BytesFps) ||
                       ContainsAscii(buf, start, len, BytesOwner) ||
                       ContainsAscii(buf, start, len, BytesDxgi) ||
                       ContainsAscii(buf, start, len, BytesNetBud);
            }
            return false;
        }

        private static byte[] ReadFingerprint(FileStream fs, long offset)
        {
            int fpLen = (int)Math.Min(FingerprintSize, offset);
            if (fpLen <= 0) return new byte[0];
            byte[] fp = new byte[fpLen];
            fs.Seek(offset - fpLen, SeekOrigin.Begin);
            int total = 0;
            while (total < fpLen)
            {
                int n = fs.Read(fp, total, fpLen - total);
                if (n <= 0) break;
                total += n;
            }
            if (total != fpLen)
            {
                byte[] trimmed = new byte[total];
                Buffer.BlockCopy(fp, 0, trimmed, 0, total);
                return trimmed;
            }
            return fp;
        }

        private bool VerifyFingerprint(FileStream fs, long offset)
        {
            byte[] expected = tailFingerprint;
            if (expected == null || expected.Length == 0) return true;
            if (offset < expected.Length) return false;
            fs.Seek(offset - expected.Length, SeekOrigin.Begin);
            int total = 0;
            while (total < expected.Length)
            {
                int n = fs.Read(fpVerifyBuf, total, expected.Length - total);
                if (n <= 0) return false;
                total += n;
            }
            for (int i = 0; i < expected.Length; i++)
            {
                if (fpVerifyBuf[i] != expected[i]) return false;
            }
            return true;
        }

        private void UpdateFingerprintFromBuffer(byte[] buf, int consumed)
        {
            if (consumed >= FingerprintSize)
            {
                if (tailFingerprint == null || tailFingerprint.Length != FingerprintSize)
                {
                    tailFingerprint = new byte[FingerprintSize];
                }
                Buffer.BlockCopy(buf, consumed - FingerprintSize, tailFingerprint, 0, FingerprintSize);
                return;
            }
            int oldLen = tailFingerprint == null ? 0 : tailFingerprint.Length;
            int newLen = Math.Min(FingerprintSize, oldLen + consumed);
            int keepOld = newLen - consumed;
            byte[] updated = (tailFingerprint != null && tailFingerprint.Length == newLen) ? tailFingerprint : new byte[newLen];
            if (keepOld > 0)
            {
                Buffer.BlockCopy(tailFingerprint, oldLen - keepOld, updated, 0, keepOld);
            }
            Buffer.BlockCopy(buf, 0, updated, keepOld, consumed);
            tailFingerprint = updated;
        }

        public static LogOpenResult Open(string path)
        {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 16384))
            {
                string identity = FileIdentity(fs.SafeFileHandle);
                byte[] chunk = new byte[16384];
                var lineBuf = new MemoryStream(512);
                var relevant = new List<string>();
                bool hasStart = false;
                DateTime? startTime = null;
                long chunkStart = 0;
                long lastNewlineEnd = 0;
                int read;

                while ((read = fs.Read(chunk, 0, chunk.Length)) > 0)
                {
                    int segStart = 0;
                    for (int i = 0; i < read; i++)
                    {
                        if (chunk[i] == (byte)'\n')
                        {
                            byte[] rawBuf;
                            int rawStart;
                            int rawLen;
                            if (lineBuf.Length == 0)
                            {
                                rawBuf = chunk;
                                rawStart = segStart;
                                rawLen = i - segStart;
                            }
                            else
                            {
                                int segLen = i - segStart;
                                if (segLen > 0 && lineBuf.Length < MaxLineBytes)
                                {
                                    int take = (int)Math.Min(segLen, MaxLineBytes - lineBuf.Length);
                                    lineBuf.Write(chunk, segStart, take);
                                }
                                rawBuf = lineBuf.GetBuffer();
                                rawStart = 0;
                                rawLen = (int)lineBuf.Length;
                            }
                            if (rawLen > 0 && rawBuf[rawStart + rawLen - 1] == (byte)'\r') rawLen--;
                            lastNewlineEnd = chunkStart + i + 1;
                            segStart = i + 1;

                            if (IsStartedCandidate(rawBuf, rawStart, rawLen))
                            {
                                string line = Encoding.UTF8.GetString(rawBuf, rawStart, rawLen);
                                Match m = StartedRegex.Match(line);
                                if (m.Success)
                                {
                                    hasStart = true;
                                    startTime = DateTime.ParseExact(m.Groups["time"].Value,
                                        "yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
                                    relevant.Clear();
                                    lineBuf.SetLength(0);
                                    continue;
                                }
                            }
                            if (IsStartupLifecycleBytes(rawBuf, rawStart, rawLen))
                            {
                                relevant.Add(Encoding.UTF8.GetString(rawBuf, rawStart, rawLen));
                            }
                            lineBuf.SetLength(0);
                        }
                    }
                    if (segStart < read && lineBuf.Length < MaxLineBytes)
                    {
                        int rem = read - segStart;
                        int take = (int)Math.Min(rem, MaxLineBytes - lineBuf.Length);
                        lineBuf.Write(chunk, segStart, take);
                    }
                    chunkStart += read;
                }

                byte[] fp = ReadFingerprint(fs, lastNewlineEnd);
                var tailer = new LogTailer(path, identity, lastNewlineEnd, fp, hasStart, startTime);
                return new LogOpenResult
                {
                    Identity = identity,
                    Offset = lastNewlineEnd,
                    HasStartMarker = hasStart,
                    StartTime = startTime,
                    RelevantLines = relevant.ToArray(),
                    Tailer = tailer
                };
            }
        }

        public LogPollResult Poll()
        {
            using (var fs = new FileStream(Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 4096))
            {
                string currentIdentity = FileIdentity(fs.SafeFileHandle);
                long length = fs.Length;
                if (String.Equals(currentIdentity, Identity, StringComparison.Ordinal) && length == Offset)
                {
                    return LogPollResult.Empty;
                }
                if (!String.Equals(currentIdentity, Identity, StringComparison.Ordinal) || length < Offset)
                {
                    return new LogPollResult { Changed = true, Rotated = true, Lines = new string[0] };
                }
                if (!VerifyFingerprint(fs, Offset))
                {
                    return new LogPollResult { Changed = true, Rotated = true, Lines = new string[0] };
                }

                int toRead = (int)Math.Min(length - Offset, PollBufferSize);
                fs.Seek(Offset, SeekOrigin.Begin);
                int total = 0;
                while (total < toRead)
                {
                    int n = fs.Read(pollBuffer, total, toRead - total);
                    if (n <= 0) break;
                    total += n;
                }
                if (total <= 0) return LogPollResult.Empty;

                int lastNl = Array.LastIndexOf(pollBuffer, (byte)'\n', total - 1);
                if (lastNl < 0)
                {
                    // Guard against an unusually long single line exceeding 64KB without stalling Offset.
                    if (total < PollBufferSize) return LogPollResult.Empty;
                    Offset += total;
                    UpdateFingerprintFromBuffer(pollBuffer, total);
                    return new LogPollResult { Changed = true, HasMore = length > Offset, Lines = new string[0] };
                }

                int consumed = lastNl + 1;
                Offset += consumed;
                UpdateFingerprintFromBuffer(pollBuffer, consumed);

                List<string> lines = null;
                bool restarted = false;
                DateTime? newStart = null;
                int lineStart = 0;
                for (int i = 0; i < consumed; i++)
                {
                    if (pollBuffer[i] == (byte)'\n')
                    {
                        int lineEnd = i;
                        if (lineEnd > lineStart && pollBuffer[lineEnd - 1] == (byte)'\r') lineEnd--;
                        int lineLen = lineEnd - lineStart;
                        if (IsStartedCandidate(pollBuffer, lineStart, lineLen))
                        {
                            string line = Encoding.UTF8.GetString(pollBuffer, lineStart, lineLen);
                            Match m = StartedRegex.Match(line);
                            if (m.Success)
                            {
                                restarted = true;
                                newStart = DateTime.ParseExact(m.Groups["time"].Value,
                                    "yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
                                HasStartMarker = true;
                                StartTime = newStart;
                                if (lines != null) lines.Clear();
                                lineStart = i + 1;
                                continue;
                            }
                        }
                        if (IsPollRelevantBytes(pollBuffer, lineStart, lineLen))
                        {
                            if (lines == null) lines = new List<string>(4);
                            lines.Add(Encoding.UTF8.GetString(pollBuffer, lineStart, lineLen));
                        }
                        lineStart = i + 1;
                    }
                }

                bool hasMore = length > Offset;
                if (!restarted && !hasMore && (lines == null || lines.Count == 0))
                {
                    return LogPollResult.Empty;
                }
                return new LogPollResult
                {
                    Changed = true,
                    Rotated = false,
                    Restarted = restarted,
                    HasMore = hasMore,
                    StartTime = newStart,
                    Lines = lines == null ? new string[0] : lines.ToArray()
                };
            }
        }
    }

    private static void Check(int error, string operation)
    {
        if (error != 0) throw new Win32Exception(error, operation + " failed (" + error + ")");
    }

    private static Header Packet(uint type, uint size, long adapter, uint id)
    {
        return new Header { Type = type, Size = size, Adapter = adapter, Id = id };
    }

    public static Target[] Read()
    {
        const uint activePaths = 2;
        for (int attempt = 0; attempt < 4; attempt++)
        {
            uint pathCount, modeCount;
            Check(GetDisplayConfigBufferSizes(activePaths, out pathCount, out modeCount), "GetDisplayConfigBufferSizes");
            var paths = new DisplayPath[pathCount];
            var modes = new DisplayMode[modeCount];
            int error = QueryDisplayConfig(activePaths, ref pathCount, paths, ref modeCount, modes, IntPtr.Zero);
            if (error == 122) continue;
            Check(error, "QueryDisplayConfig");
            var targets = new Target[pathCount];
            for (int index = 0; index < pathCount; index++)
            {
                DisplayPath path = paths[index];
                var name = new TargetName { Header = Packet(2, TargetNameSize, path.TargetAdapter, path.TargetId) };
                Check(GetTargetName(ref name), "DISPLAYCONFIG_TARGET_DEVICE_NAME");
                var color = new ColorInfo { Header = Packet(GetAdvancedColorInfo2, ColorInfoSize, path.TargetAdapter, path.TargetId) };
                int colorError = GetColorInfo(ref color);
                targets[index] = new Target
                {
                    Name = name.Name,
                    DevicePath = name.DevicePath,
                    Manufacturer = name.Manufacturer,
                    Product = name.Product,
                    Connector = name.Connector,
                    SourceAdapter = path.SourceAdapter,
                    SourceId = path.SourceId,
                    TargetAdapter = path.TargetAdapter,
                    TargetId = path.TargetId,
                    Technology = path.Technology,
                    Available = path.Available != 0,
                    ColorError = colorError,
                    ActiveColorMode = color.ActiveMode,
                    HdrSupported = (color.Flags & HdrSupportedFlag) != 0,
                    WindowsUseHdr = (color.Flags & HdrUserEnabledFlag) != 0,
                    LimitedByPolicy = (color.Flags & 8) != 0
                };
            }
            return targets;
        }
        throw new InvalidOperationException("Display paths changed during enumeration.");
    }

    public static bool MatchesKey(Target target, string stableKey, string legacyTopologyKey)
    {
        if (target == null) return false;
        if (!String.IsNullOrEmpty(stableKey))
        {
            return String.Equals(target.StableKey, stableKey, StringComparison.OrdinalIgnoreCase);
        }
        if (String.IsNullOrEmpty(legacyTopologyKey)) return false;
        if (String.Equals(target.TopologyKey, legacyTopologyKey, StringComparison.OrdinalIgnoreCase)) return true;
        // Legacy v1 fallback: DevicePath|SourceAdapter:SourceId|TargetAdapter:TargetId|Technology|Available
        string[] parts = legacyTopologyKey.Split('|');
        if (parts.Length >= 4 && !String.IsNullOrEmpty(parts[0]))
        {
            int tech;
            if (Int32.TryParse(parts[3], NumberStyles.Integer, CultureInfo.InvariantCulture, out tech))
            {
                return String.Equals(target.DevicePath, parts[0], StringComparison.OrdinalIgnoreCase) &&
                       target.Technology == tech;
            }
        }
        return false;
    }

    public static Target ResolveTarget(string stableKey, string legacyTopologyKey, bool requireOnlyDisplay)
    {
        Target[] targets = Read();
        if (requireOnlyDisplay && targets.Length != 1)
            throw new InvalidOperationException("Active display paths changed before switching.");
        Target match = null;
        for (int i = 0; i < targets.Length; i++)
        {
            if (!MatchesKey(targets[i], stableKey, legacyTopologyKey)) continue;
            if (match != null) throw new InvalidOperationException("Display path is ambiguous.");
            match = targets[i];
        }
        if (match == null || !match.Available || match.ColorError != 0 || !match.HdrSupported || match.LimitedByPolicy)
            throw new InvalidOperationException("The original HDR display path is unavailable.");
        return match;
    }

    public static void ApplyHdrState(long targetAdapter, uint targetId, bool enabled)
    {
        var packet = new HdrState
        {
            Header = Packet(SetWindowsHdrState, HdrStateSize, targetAdapter, targetId),
            Enable = enabled ? 1u : 0u
        };
        Check(SetHdrState(ref packet), "DISPLAYCONFIG_SET_HDR_STATE");
    }

    public static void Set(string stableKey, bool enabled, bool requireOnlyDisplay)
    {
        Target match = ResolveTarget(stableKey, null, requireOnlyDisplay);
        if (match.WindowsUseHdr == enabled) return;
        ApplyHdrState(match.TargetAdapter, match.TargetId, enabled);
    }

    public static void SetLegacy(string stableKey, string legacyTopologyKey, bool enabled, bool requireOnlyDisplay)
    {
        Target match = ResolveTarget(stableKey, legacyTopologyKey, requireOnlyDisplay);
        if (match.WindowsUseHdr == enabled) return;
        ApplyHdrState(match.TargetAdapter, match.TargetId, enabled);
    }
}
