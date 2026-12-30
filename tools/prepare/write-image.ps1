<#
.SYNOPSIS
Scrive pectin.img.gz su una scheda SD o un disco USB da Windows, saltando lo spazio vuoto.
.DESCRIPTION
Write an image made by image.sh from Windows without writing its free space. Needs only Windows PowerShell 5.1.

Every nonzero part of the image is written. Zeros are left out only where the APFS allocation bitmaps of the image say
that the space is free. Everywhere else they are written, because the drive may hold old data. If the bitmaps cannot be
read and checked, all zeros are written. Parts that the drive already holds are read and not written again.
The partition table goes last, after the SHA-256 of the image and the read-back check.
.PARAMETER Image
The compressed image. By default pectin.img.gz next to this script.
.PARAMETER SkipVerify
Do not read the drive back. Write errors may go undetected.
.PARAMETER AllowVirtualDisk
Also accept an attached VHD, for tests.
#>
param(
    [string]$Image,
    [switch]$SkipVerify,
    [switch]$AllowVirtualDisk
)
$ErrorActionPreference = 'Stop'

# C# 5 only: this is what the compiler in Windows PowerShell 5.1 understands. Keep this file in ASCII.
$source = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace PectinWriter {

public class ImageInfo {
    public long Size, ApfsStart, ApfsEnd;
}

// Hashes the compressed file while it is being unpacked.
class HashingStream : Stream {
    readonly Stream input;
    readonly HashAlgorithm hash = Writer.NewHash();
    public HashingStream(Stream input) { this.input = input; }
    public override int Read(byte[] buffer, int offset, int count) {
        int n = input.Read(buffer, offset, count);
        if (n > 0) hash.TransformBlock(buffer, offset, n, null, 0);
        return n;
    }
    public string Finish() {
        byte[] rest = new byte[1 << 16];
        while (Read(rest, 0, rest.Length) > 0) { }
        hash.TransformFinalBlock(rest, 0, 0);
        return BitConverter.ToString(hash.Hash).Replace("-", "").ToLowerInvariant();
    }
    protected override void Dispose(bool disposing) { if (disposing) input.Dispose(); base.Dispose(disposing); }
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return false; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
    public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
}

public class Writer {
    public const int Chunk = 4 << 20;
    const int Block = 4096;
    static readonly byte[] Apfs = new Guid("7C3457EF-0000-11AA-AA11-00306543ECAC").ToByteArray();

    readonly Stream target;
    readonly ImageInfo info;
    readonly int chunks;
    readonly bool[] free;       // All zero in the image, and inside the APFS partition
    readonly byte[][] hashes;   // SHA-256 of every chunk that the drive has to hold
    readonly HashAlgorithm hash = NewHash();
    readonly byte[] scratch = new byte[Chunk];
    readonly byte[] zeros = new byte[Chunk];
    readonly Stopwatch clock = Stopwatch.StartNew();
    long lastPrint = -1000;
    public long Written, Same, Skipped;
    public bool MapUsed;

    public static HashAlgorithm NewHash() { return new SHA256CryptoServiceProvider(); }

    static uint U32(byte[] b, long at) { return BitConverter.ToUInt32(b, checked((int)at)); }
    static ulong U64(byte[] b, long at) { return BitConverter.ToUInt64(b, checked((int)at)); }
    static void Need(bool ok, string message) { if (!ok) throw new InvalidDataException(message); }

    static uint Crc32(byte[] data, int start, int count) {
        uint crc = 0xffffffff;
        for (int i = start; i < start + count; i++) {
            crc ^= data[i];
            for (int k = 0; k < 8; k++) crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
        }
        return ~crc;
    }

    static int Fill(Stream input, byte[] buffer) {
        int got = 0;
        while (got < buffer.Length) {
            int n = input.Read(buffer, got, buffer.Length - got);
            if (n == 0) break;
            got += n;
        }
        return got;
    }

    // The partition table of layout.py, with the exact size of the drive it was made for.
    static ImageInfo Parse(byte[] first) {
        Need(first[510] == 0x55 && first[511] == 0xaa && Encoding.ASCII.GetString(first, 512, 8) == "EFI PART"
             && U32(first, 512 + 12) == 92, "L'immagine non contiene una tabella GPT.");
        byte[] header = new byte[92];
        Array.Copy(first, 512, header, 0, 92);
        Array.Clear(header, 16, 4);
        Need(Crc32(header, 0, 92) == U32(first, 512 + 16) && U64(first, 512 + 72) == 2 && U32(first, 512 + 80) == 128
             && U32(first, 512 + 84) == 128 && Crc32(first, 1024, 128 * 128) == U32(first, 512 + 88),
             "La tabella GPT dell'immagine e' danneggiata.");
        ImageInfo info = new ImageInfo();
        info.Size = checked((long)(U64(first, 512 + 32) + 1) * 512);
        for (int i = 0; i < 128; i++) {
            int at = 1024 + i * 128;
            bool match = true;
            for (int k = 0; k < 16; k++) match &= first[at + k] == Apfs[k];
            if (!match) continue;
            Need(info.ApfsEnd == 0, "L'immagine ha piu' di una partizione APFS.");
            info.ApfsStart = checked((long)U64(first, at + 32) * 512);
            info.ApfsEnd = checked((long)(U64(first, at + 40) + 1) * 512);
        }
        Need(info.ApfsStart >= Chunk && info.ApfsStart < info.ApfsEnd && info.ApfsEnd < info.Size
             && info.ApfsStart % Block == 0, "Partizione macOS non trovata nell'immagine.");
        return info;
    }

    public static ImageInfo Inspect(string path) {
        using (FileStream file = File.OpenRead(path))
        using (GZipStream unzip = new GZipStream(file, CompressionMode.Decompress)) {
            byte[] first = new byte[Chunk];
            Need(Fill(unzip, first) == Chunk, "Immagine troppo corta.");
            return Parse(first);
        }
    }

    public Writer(Stream target, ImageInfo info) {
        this.target = target;
        this.info = info;
        chunks = checked((int)((info.Size + Chunk - 1) / Chunk));
        free = new bool[chunks];
        hashes = new byte[chunks][];
    }

    int Length(int chunk) { return (int)Math.Min(Chunk, info.Size - (long)chunk * Chunk); }

    static bool Equal(byte[] a, byte[] b) {
        for (int i = 0; i < 32; i++) if (a[i] != b[i]) return false;
        return true;
    }

    void ReadTarget(int chunk) {
        target.Position = (long)chunk * Chunk;
        int want = Length(chunk), got = 0;
        while (got < want) {
            int n = target.Read(scratch, got, want - got);
            Need(n > 0, "Lettura incompleta dal disco.");
            got += n;
        }
    }

    // Reading is faster than writing, and an interrupted attempt leaves most of the drive correct.
    void Put(int chunk, byte[] data) {
        int length = Length(chunk);
        hashes[chunk] = hash.ComputeHash(data, 0, length);
        ReadTarget(chunk);
        if (Equal(hash.ComputeHash(scratch, 0, length), hashes[chunk])) { Same += length; return; }
        target.Position = (long)chunk * Chunk;
        target.Write(data, 0, length);
        Written += length;
    }

    static string GB(long bytes) { return (bytes / 1e9).ToString("0.0"); }

    void Progress(string what, long at, long total, bool last) {
        long now = clock.ElapsedMilliseconds;
        if (!last && now - lastPrint < 1000) return;
        lastPrint = now;
        string line = string.Format("{0}: {1} di {2} GB ({3}%), scritti {4} GB, gia' giusti {5} GB, tempo {6}", what, GB(at),
                                    GB(total), at * 100 / Math.Max(1, total), GB(Written), GB(Same),
                                    clock.Elapsed.ToString(@"h\:mm\:ss"));
        Console.Write("\r" + line.PadRight(100));
        if (last) Console.WriteLine();
    }

    static bool IsZero(byte[] data, ulong[] words) {
        for (int i = 0; i < 4096; i++) if (data[i] != 0) return false;
        Buffer.BlockCopy(data, 0, words, 0, Chunk);
        for (int i = 0; i < words.Length; i += 8)
            if ((words[i] | words[i+1] | words[i+2] | words[i+3] | words[i+4] | words[i+5] | words[i+6] | words[i+7]) != 0)
                return false;
        return true;
    }

    class Item { public int Index; public byte[] Data; }

    public void Run(string path, string expected, bool verify) {
        byte[] first = null;
        string digest = null;
        Exception failure = null;
        long total = 0;
        using (CancellationTokenSource stop = new CancellationTokenSource())
        using (BlockingCollection<Item> ready = new BlockingCollection<Item>(64))
        using (BlockingCollection<byte[]> spare = new BlockingCollection<byte[]>()) {
            for (int i = 0; i < 8; i++) spare.Add(new byte[Chunk]);
            Thread unpack = new Thread(delegate() {
                try {
                    ulong[] words = new ulong[Chunk / 8];
                    using (HashingStream file = new HashingStream(new FileStream(path, FileMode.Open, FileAccess.Read,
                                                                                FileShare.Read, 1 << 20)))
                    using (GZipStream unzip = new GZipStream(file, CompressionMode.Decompress, true)) {
                        byte[] data = spare.Take(stop.Token);
                        for (int index = 0; ; index++) {
                            int n = Fill(unzip, data);
                            if (n == 0) break;
                            total += n;
                            Need(index < chunks && n == Length(index), "L'immagine non ha la dimensione prevista.");
                            long at = (long)index * Chunk;
                            Item item = new Item();
                            item.Index = index;
                            if (!(at >= info.ApfsStart && at + Chunk <= info.ApfsEnd && IsZero(data, words))) {
                                item.Data = data;
                                data = null;
                            }
                            ready.Add(item, stop.Token);
                            if (data == null) data = spare.Take(stop.Token);
                        }
                        digest = file.Finish();
                    }
                } catch (Exception e) { failure = e; }
                try { ready.CompleteAdding(); } catch (ObjectDisposedException) { }
            });
            unpack.IsBackground = true;
            unpack.Start();
            try {
                foreach (Item item in ready.GetConsumingEnumerable()) {
                    if (item.Data == null) free[item.Index] = true;
                    else if (item.Index == 0) {
                        // Without its partition table, an unfinished drive cannot be mistaken for a good one.
                        ImageInfo same = Parse(item.Data);
                        Need(same.Size == info.Size && same.ApfsStart == info.ApfsStart && same.ApfsEnd == info.ApfsEnd,
                             "L'immagine e' cambiata. Ricomincia.");
                        first = (byte[])item.Data.Clone();
                        target.Position = 0;
                        target.Write(zeros, 0, Chunk);
                        target.Flush();
                    } else Put(item.Index, item.Data);
                    if (item.Data != null) spare.Add(item.Data);
                    Progress("Scrittura", Math.Min(info.Size, (item.Index + 1L) * Chunk), info.Size, false);
                }
            } finally {
                stop.Cancel();
                unpack.Join();
            }
        }
        if (failure != null) throw new InvalidDataException("Lettura dell'immagine non riuscita: " + failure.Message, failure);
        Need(first != null && total == info.Size, "L'immagine e' incompleta.");
        Progress("Scrittura", info.Size, info.Size, true);
        Need(expected == null || digest == expected, "SHA-256 errato: il file dell'immagine e' danneggiato. Copialo di nuovo.");

        // Free space may keep old data. Zeros in allocated space are part of a file or of APFS itself.
        bool[] used = null;
        try { used = Allocated(); }
        catch (Exception e) {
            if (!(e is InvalidDataException || e is OverflowException || e is ArgumentException
                  || e is IndexOutOfRangeException)) throw;
            Console.WriteLine("Mappa dello spazio APFS non utilizzabile (" + e.Message + ").");
            Console.WriteLine("Per sicurezza azzero anche lo spazio vuoto: ci vorra' molto di piu'.");
        }
        MapUsed = used != null;
        List<int> pending = new List<int>();
        for (int i = 0; i < chunks; i++) {
            if (!free[i]) continue;
            if (used == null || used[i]) pending.Add(i); else Skipped += Chunk;
        }
        for (int i = 0; i < pending.Count; i++) {
            Put(pending[i], zeros);
            Progress("Zeri necessari", (i + 1L) * Chunk, (long)pending.Count * Chunk, i + 1 == pending.Count);
        }
        target.Flush();

        if (verify) {
            long size = 0, done = 0;
            for (int i = 1; i < chunks; i++) if (hashes[i] != null) size += Length(i);
            for (int i = 1; i < chunks; i++) {
                if (hashes[i] == null) continue;
                Check(i);
                done += Length(i);
                Progress("Verifica", done, size, done == size);
            }
        }
        hashes[0] = hash.ComputeHash(first, 0, Chunk);
        target.Position = 0;
        target.Write(first, 0, Chunk);
        target.Flush();
        Written += Chunk;
        Check(0);
    }

    void Check(int chunk) {
        ReadTarget(chunk);
        if (!Equal(hash.ComputeHash(scratch, 0, Length(chunk)), hashes[chunk]))
            throw new IOException("Verifica fallita a " + GB((long)chunk * Chunk)
                                  + " GB: il disco non contiene i dati scritti. Prova un'altra scheda o un altro lettore.");
    }

    // ---- APFS. Structures from the Apple File System Reference. ----

    readonly Dictionary<int, byte[]> cache = new Dictionary<int, byte[]>();
    ulong apfsBlocks;

    // One block of the image: zero, or already on the drive.
    byte[] Read(ulong block, int count) {
        Need(count > 0 && block < apfsBlocks && (ulong)count <= apfsBlocks - block, "indirizzo non valido");
        byte[] result = new byte[count * Block];
        for (int i = 0; i < count; i++) {
            long at = info.ApfsStart + ((long)block + i) * Block;
            int chunk = (int)(at / Chunk);
            if (free[chunk]) continue;
            byte[] data;
            if (!cache.TryGetValue(chunk, out data)) {
                ReadTarget(chunk);
                Need(Equal(hash.ComputeHash(scratch, 0, Length(chunk)), hashes[chunk]), "il disco non contiene i dati scritti");
                if (cache.Count >= 32) cache.Clear();
                data = (byte[])scratch.Clone();
                cache[chunk] = data;
            }
            Array.Copy(data, at % Chunk, result, (long)i * Block, Block);
        }
        return result;
    }

    // obj_phys_t: Fletcher-64 over everything after the checksum.
    static bool Valid(byte[] b) {
        ulong sum = 0, weighted = 0;
        const ulong mod = 0xffffffff;
        for (int i = 8; i < b.Length; i += 4) {
            sum = (sum + U32(b, i)) % mod;
            weighted = (weighted + sum) % mod;
        }
        ulong low = mod - (sum + weighted) % mod;
        ulong high = mod - (sum + low) % mod;
        return U32(b, 0) == low && U32(b, 4) == high;
    }

    byte[] Object(ulong block, int count, uint type) {
        byte[] b = Read(block, count);
        Need(Valid(b) && (U32(b, 24) & 0xffff) == type, "oggetto non valido");
        return b;
    }

    // Which 4 MiB chunks of the image overlap space that APFS uses, from the newest checkpoint.
    bool[] Allocated() {
        long partition = info.ApfsEnd - info.ApfsStart;
        apfsBlocks = (ulong)(partition / Block);
        byte[] zero = Object(0, 1, 1);
        Need(U32(zero, 32) == 0x4253584e && U32(zero, 36) == Block && U64(zero, 40) <= apfsBlocks, "superblocco non valido");
        apfsBlocks = U64(zero, 40);
        uint descCount = U32(zero, 0x68), dataCount = U32(zero, 0x6c);
        ulong descBase = U64(zero, 0x70), dataBase = U64(zero, 0x78);
        Need(descCount > 0 && descCount < 1 << 20 && dataCount > 0 && dataCount < 1 << 24, "area dei checkpoint non valida");

        byte[] super = zero;
        for (uint i = 0; i < descCount; i++) {
            byte[] b = Read(descBase + i, 1);
            if (U32(b, 32) != 0x4253584e || !Valid(b) || U64(b, 16) <= U64(super, 16)) continue;
            super = b;
        }
        Need(U64(super, 40) == apfsBlocks && U32(super, 36) == Block && U32(super, 0x68) == descCount
             && U32(super, 0x6c) == dataCount && U64(super, 0x70) == descBase && U64(super, 0x78) == dataBase,
             "checkpoint incoerenti");

        // The space manager is an ephemeral object, located through the checkpoint map.
        ulong managerId = U64(super, 152), xid = U64(super, 16);
        uint descIndex = U32(super, 136), descLength = U32(super, 140);
        Need(descIndex < descCount && descLength <= descCount, "checkpoint non valido");
        byte[] manager = null;
        for (uint i = 0; i < descLength; i++) {
            byte[] map = Read(descBase + (descIndex + i) % descCount, 1);
            if ((U32(map, 24) & 0xffff) != 12) continue;
            Need(Valid(map) && U64(map, 16) == xid && U32(map, 36) <= (Block - 40) / 40, "mappa del checkpoint non valida");
            for (uint k = 0; k < U32(map, 36); k++) {
                int at = 40 + (int)k * 40;
                if (U64(map, at + 24) != managerId || (U32(map, at) & 0xffff) != 5) continue;
                uint size = U32(map, at + 8);
                ulong address = U64(map, at + 32);
                Need(manager == null && size > 0 && size % Block == 0 && size <= 64 << 20 && address >= dataBase
                     && address + size / Block <= dataBase + dataCount, "gestore dello spazio non valido");
                manager = Object(address, (int)(size / Block), 5);
            }
        }
        Need(manager != null && U64(manager, 8) == managerId && U64(manager, 16) == xid, "gestore dello spazio non trovato");

        uint perChunk = U32(manager, 36);
        ulong count = U64(manager, 56), freeTotal = U64(manager, 72);
        uint infoCount = U32(manager, 64), groupCount = U32(manager, 68), list = U32(manager, 80);
        Need(U32(manager, 32) == Block && perChunk == Block * 8 && U64(manager, 48) == apfsBlocks
             && U64(manager, 96) == 0 && count == (apfsBlocks + perChunk - 1) / perChunk, "geometria non prevista");

        List<ulong> infos = new List<ulong>();
        for (uint i = 0; i < (groupCount == 0 ? infoCount : groupCount); i++) {
            ulong address = U64(manager, list + 8L * i);
            if (groupCount == 0) { infos.Add(address); continue; }
            byte[] group = Object(address, 1, 6);
            for (uint k = 0; k < U32(group, 36); k++) infos.Add(U64(group, 40 + 8L * k));
        }
        Need((uint)infos.Count == infoCount, "elenco incompleto");

        bool[] used = new bool[chunks];
        ulong next = 0, freeSeen = 0;
        foreach (ulong address in infos) {
            byte[] table = Object(address, 1, 7);
            for (uint k = 0; k < U32(table, 36); k++) {
                long at = 40 + 32L * k;
                uint blocks = U32(table, at + 16) & 0xfffff, unused = U32(table, at + 20) & 0xfffff;
                ulong bitmapAt = U64(table, at + 24);
                Need(U64(table, at + 8) == next && blocks == Math.Min(perChunk, apfsBlocks - next) && unused <= blocks,
                     "mappa incoerente");
                if (bitmapAt == 0) Need(unused == blocks, "mappa mancante");
                else {
                    byte[] bitmap = Read(bitmapAt, 1);
                    uint inUse = 0;
                    for (uint b = 0; b < blocks; b++) {
                        if ((bitmap[b >> 3] >> (int)(b & 7) & 1) == 0) continue;
                        inUse++;
                        Mark(used, next + b, 1);
                    }
                    Need(inUse + unused == blocks, "conteggio dei blocchi errato");
                }
                freeSeen += unused;
                next += blocks;
            }
        }
        Need(next == apfsBlocks && freeSeen == freeTotal, "conteggio totale errato");

        // Belt and braces: APFS metadata areas, and whatever the container does not cover.
        Mark(used, 0, 1);
        Mark(used, descBase, descCount);
        Mark(used, dataBase, dataCount);
        Mark(used, U64(manager, 168), U32(manager, 164));
        Mark(used, U64(manager, 176), U64(manager, 152));
        for (long at = info.ApfsStart + (long)apfsBlocks * Block; at < info.ApfsEnd; at += Block) used[(int)(at / Chunk)] = true;
        return used;
    }

    void Mark(bool[] used, ulong block, ulong count) {
        Need(block <= apfsBlocks && count <= apfsBlocks - block, "area non valida");
        if (count == 0) return;
        int last = (int)((info.ApfsStart + (long)(block + count - 1) * Block) / Chunk);
        for (int i = (int)((info.ApfsStart + (long)block * Block) / Chunk); i <= last; i++) used[i] = true;
    }
}

// A whole physical drive, with every volume on it locked and dismounted until it is closed.
public class Drive : Stream {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint mode, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle file, uint code, byte[] input, int inputSize, byte[] output, int outputSize, out int returned, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle file, IntPtr buffer, int count, out int done, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(SafeFileHandle file, IntPtr buffer, int count, out int done, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(SafeFileHandle file, long distance, IntPtr position, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FlushFileBuffers(SafeFileHandle file);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAlloc(IntPtr address, UIntPtr size, uint type, uint protect);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr FindFirstVolumeW(StringBuilder name, int length);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool FindNextVolumeW(IntPtr search, StringBuilder name, int length);
    [DllImport("kernel32.dll")]
    static extern bool FindVolumeClose(IntPtr search);
    [DllImport("kernel32.dll")]
    static extern uint SetThreadExecutionState(uint state);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetStdHandle(int id);
    [DllImport("kernel32.dll")]
    static extern bool GetConsoleMode(IntPtr console, out uint mode);
    [DllImport("kernel32.dll")]
    static extern bool SetConsoleMode(IntPtr console, uint mode);

    readonly SafeFileHandle disk;
    readonly List<SafeFileHandle> volumes = new List<SafeFileHandle>();
    readonly long size;
    IntPtr buffer;
    long position;

    static IOException Error(string what) {
        Win32Exception e = new Win32Exception(Marshal.GetLastWin32Error());
        return new IOException(what + ": " + e.Message + " (" + e.NativeErrorCode + ")");
    }

    static SafeFileHandle Open(string name, uint access, uint flags) {
        return CreateFileW(name, access, 3, IntPtr.Zero, 3, flags, IntPtr.Zero);  // Shared read and write, existing only
    }

    static bool Control(SafeFileHandle file, uint code, byte[] input, byte[] output) {
        int returned;
        return DeviceIoControl(file, code, input, input == null ? 0 : input.Length, output,
                               output == null ? 0 : output.Length, out returned, IntPtr.Zero);
    }

    static int Number(SafeFileHandle file) {
        byte[] result = new byte[12];  // STORAGE_DEVICE_NUMBER
        if (!Control(file, 0x2D1080, null, result) || BitConverter.ToInt32(result, 0) != 7) return -1;
        return BitConverter.ToInt32(result, 4);
    }

    // Keep Windows awake, and keep a click in the console window from pausing the program.
    public static void KeepRunning(bool on) {
        SetThreadExecutionState(on ? 0x80000001 : 0x80000000);
        uint mode;
        IntPtr console = GetStdHandle(-10);
        if (on && GetConsoleMode(console, out mode)) SetConsoleMode(console, (mode & ~0x40u) | 0x80u);
    }

    public Drive(int number, long expected, bool allowVirtual) {
        try {
            disk = Open(@"\\.\PhysicalDrive" + number, 0xC0000000, 0xA0000000);  // Write-through, no buffering
            if (disk.IsInvalid) throw Error("Impossibile aprire il disco. Chiudi Raspberry Pi Imager e riprova");
            // Check the open drive itself, in case the drives changed after the choice.
            byte[] length = new byte[8], geometry = new byte[256], description = new byte[1024];
            if (!Control(disk, 0x7405C, null, length)) throw Error("Dimensione del disco non leggibile");
            if (!Control(disk, 0x700A0, null, geometry)) throw Error("Geometria del disco non leggibile");
            if (!Control(disk, 0x2D1400, new byte[12], description)) throw Error("Tipo di disco non leggibile");
            size = BitConverter.ToInt64(length, 0);
            int bus = BitConverter.ToInt32(description, 28);
            if (Number(disk) != number || size != expected || BitConverter.ToInt32(geometry, 20) != 512
                    || !(bus == 7 || bus == 12 || bus == 13 || (allowVirtual && bus == 15)))  // USB, SD, MMC, VHD
                throw new IOException("Il disco non e' quello previsto. Non ho scritto nulla.");
            LockVolumes(number);
            buffer = VirtualAlloc(IntPtr.Zero, (UIntPtr)Writer.Chunk, 0x3000, 4);
            if (buffer == IntPtr.Zero) throw Error("Memoria insufficiente");
        } catch { Dispose(); throw; }
    }

    void LockVolumes(int number) {
        StringBuilder name = new StringBuilder(260);
        IntPtr search = FindFirstVolumeW(name, name.Capacity);
        if (search == new IntPtr(-1)) throw Error("Elenco dei volumi non leggibile");
        try {
            do {
                string path = name.ToString().TrimEnd('\\');
                bool match;
                using (SafeFileHandle query = Open(path, 0, 0)) match = !query.IsInvalid && Number(query) == number;
                if (!match) continue;
                SafeFileHandle volume = Open(path, 0xC0000000, 0);
                if (volume.IsInvalid) throw Error("Impossibile aprire un volume della scheda");
                volumes.Add(volume);
                for (int attempt = 0; !Control(volume, 0x90018, null, null); attempt++) {
                    if (attempt == 20) throw Error("La scheda e' in uso. Chiudi Imager e le finestre che la mostrano");
                    Thread.Sleep(500);
                }
                if (!Control(volume, 0x90020, null, null)) throw Error("Impossibile smontare un volume della scheda");
            } while (FindNextVolumeW(search, name, name.Capacity));
            if (Marshal.GetLastWin32Error() != 18) throw Error("Elenco dei volumi incompleto");
        } finally { FindVolumeClose(search); }
    }

    public bool Eject() { return Control(disk, 0x2D4808, null, null); }

    void Seek() {
        if (!SetFilePointerEx(disk, position, IntPtr.Zero, 0)) throw Error("Posizionamento non riuscito");
    }

    public override int Read(byte[] data, int offset, int count) {
        int done;
        count = Math.Min(count, Writer.Chunk);
        Seek();
        if (!ReadFile(disk, buffer, count, out done, IntPtr.Zero)) throw Error("Errore di lettura a " + position / 1000000 + " MB");
        Marshal.Copy(buffer, data, offset, done);
        position += done;
        return done;
    }

    public override void Write(byte[] data, int offset, int count) {
        if (position < 0 || count > Writer.Chunk || position + count > size) throw new IOException("Scrittura fuori dal disco.");
        int done;
        Seek();
        Marshal.Copy(data, offset, buffer, count);
        if (!WriteFile(disk, buffer, count, out done, IntPtr.Zero) || done != count)
            throw Error("Errore di scrittura a " + position / 1000000 + " MB");
        position += done;
    }

    public override void Flush() { if (!FlushFileBuffers(disk)) throw Error("Scritture non completate"); }
    protected override void Dispose(bool disposing) {
        if (disposing) {
            if (disk != null) disk.Dispose();
            foreach (SafeFileHandle volume in volumes) volume.Dispose();
        }
        base.Dispose(disposing);
    }
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return true; } }
    public override bool CanWrite { get { return true; } }
    public override long Length { get { return size; } }
    public override long Position { get { return position; } set { position = value; } }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
}
}
'@

function Import-Writer {
    if ('PectinWriter.Writer' -as [type]) { return }
    if ($PSVersionTable.PSVersion.Major -le 5) {
        Add-Type -TypeDefinition $source -Language CSharp -ReferencedAssemblies System.Core
    } else {
        Add-Type -TypeDefinition $source -Language CSharp -IgnoreWarnings -WarningAction SilentlyContinue
    }
}

if ($MyInvocation.InvocationName -eq '.') { Import-Writer; return }  # Dot-sourced by the tests

if (-not $Image) { $Image = Join-Path $PSScriptRoot 'pectin.img.gz' }
if (-not (Test-Path -LiteralPath $Image -PathType Leaf)) {
    throw "Non trovo $Image. Metti questo script accanto all'immagine, oppure indica il percorso con -Image."
}
$Image = (Resolve-Path -LiteralPath $Image).ProviderPath

$user = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Servono i permessi di amministratore: conferma la richiesta di Windows. Continuo in una nuova finestra.'
    $options = "-NoProfile -NoExit -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Image `"$Image`""
    if ($SkipVerify) { $options += ' -SkipVerify' }
    if ($AllowVirtualDisk) { $options += ' -AllowVirtualDisk' }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $options
    return
}
Import-Writer

$digestFile = "$Image.sha256"
if (-not (Test-Path -LiteralPath $digestFile)) {
    throw "Non trovo $digestFile. Copialo dalla stessa cartella di macOS da cui hai preso l'immagine."
}
$expected = ((Get-Content -LiteralPath $digestFile -TotalCount 1) -split '\s+')[0].ToLowerInvariant()
if ($expected -notmatch '^[0-9a-f]{64}$') { throw "$digestFile non contiene uno SHA-256." }
$info = [PectinWriter.Writer]::Inspect($Image)

# Never offer the disk of Windows, of the image or of this script.
$protected = @(foreach ($path in $env:SystemDrive, $Image, $PSCommandPath) {
    if ($path -match '^([A-Za-z]):') { (Get-Partition -DriveLetter $Matches[1] -ErrorAction SilentlyContinue).DiskNumber }
})
$buses = @('USB', 'SD', 'MMC')
if ($AllowVirtualDisk) { $buses += 'File Backed Virtual' }
$external = @(Get-Disk | Where-Object {
    $_.Size -gt 0 -and $buses -contains [string]$_.BusType -and -not $_.IsBoot -and -not $_.IsSystem -and
    $protected -notcontains $_.Number
})
$drives = @($external | Where-Object { $_.Size -eq $info.Size })

Write-Host ''
Write-Host "Immagine: $Image"
Write-Host "Fatta per un disco di $($info.Size) byte ($([math]::Round($info.Size / 1e9, 1)) GB)"
Write-Host ''
Write-Host 'Schede SD e dischi USB collegati:'
foreach ($d in $external) {
    $letters = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Where-Object DriveLetter |
        ForEach-Object { "$($_.DriveLetter):" }) -join ' '
    $note = if ($d.Size -eq $info.Size) { 'dimensione giusta' } else { 'NON utilizzabile, dimensione diversa' }
    Write-Host "  Disco $($d.Number): $($d.FriendlyName), $($d.Size) byte, $($d.BusType) $letters ($note)"
}
if (-not $drives) { throw 'Nessuna scheda SD o disco USB ha esattamente la dimensione dell''immagine. Non ho scritto nulla.' }

if ($drives.Count -eq 1) { $drive = $drives[0] } else {
    $answer = Read-Host 'Numero del disco da scrivere'
    $drive = $drives | Where-Object { [string]$_.Number -eq $answer.Trim() }
    if (-not $drive) { throw 'Scelta non valida. Non ho scritto nulla.' }
}
# Everything that can be checked without the drive has passed, so it is safe to give up a write in progress.
while (Get-Process -Name 'rpi-imager*' -ErrorAction SilentlyContinue) {
    Write-Host ''
    Write-Host 'Controlli superati. Ora annulla la scrittura in Raspberry Pi Imager e chiudilo.' -ForegroundColor Yellow
    [void](Read-Host 'Poi premi Invio')
}
$phrase = "CANCELLA $($drive.Number)"
Write-Host ''
Write-Host "Tutto il contenuto del disco $($drive.Number) andra' perso: $($drive.FriendlyName), $([math]::Round($drive.Size / 1e9, 1)) GB" -ForegroundColor Yellow
if ((Read-Host "Per continuare scrivi $phrase") -cne $phrase) { throw 'Annullato. Non ho scritto nulla.' }

[PectinWriter.Drive]::KeepRunning($true)
$target = $null
try {
    $target = New-Object PectinWriter.Drive($drive.Number, $info.Size, [bool]$AllowVirtualDisk)
    $writer = New-Object PectinWriter.Writer($target, $info)
    $writer.Run($Image, $expected, -not $SkipVerify)
    $ejected = $target.Eject()
} catch {
    Write-Host ''
    Write-Host "NON RIUSCITO: $($_.Exception.GetBaseException().Message)" -ForegroundColor Red
    Write-Host 'La scheda non e'' avviabile finche'' lo script non arriva in fondo. Puoi rilanciarlo: salta le parti gia'' giuste.'
    return
} finally {
    if ($target) { $target.Dispose() }
    [PectinWriter.Drive]::KeepRunning($false)
}
$gb = { param($n) [math]::Round($n / 1e9, 1) }
Write-Host ''
Write-Host "FATTO. Scritti $(& $gb $writer.Written) GB, gia' giusti $(& $gb $writer.Same) GB, spazio vuoto saltato $(& $gb $writer.Skipped) GB." -ForegroundColor Green
if ($SkipVerify) { Write-Host 'La verifica e'' stata saltata.' } else { Write-Host 'Tutte le parti scritte sono state rilette e verificate.' }
if ($ejected) { Write-Host 'Puoi togliere la scheda.' } else { Write-Host 'Usa "Rimozione sicura dell''hardware", poi togli la scheda. Se Windows chiede di formattarla, rispondi Annulla.' }
