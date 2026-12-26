# Run on the tablet in Windows as administrator. Copies firmware out of the tablet's own Android
# partitions (modem_a, bluetooth_a). Partitions are only READ. UNTESTED (25 Dec).
# Not found there (get from Android /vendor/firmware before installing): a650_zap, aw88230 profile, Wi-Fi bd file.
param([string]$Out = 'C:\pipa\firmware')
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System; using System.IO; using System.Text; using System.Collections.Generic;
public static class Fat {
  static byte[] Read(Stream s, long off, int len) {            // 4096-aligned raw reads
    long a = off / 4096 * 4096; int pad = (int)(off - a); var b = new byte[(pad + len + 4095) / 4096 * 4096];
    s.Position = a; int n = 0, r; while (n < b.Length && (r = s.Read(b, n, b.Length - n)) > 0) n += r;
    var o = new byte[len]; Array.Copy(b, pad, o, 0, len); return o; }
  public static Dictionary<string, byte[]> Partition(string disk, string name) {
    using (var s = new FileStream(disk, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) {
      var h = Read(s, 4096, 4096); if (Encoding.ASCII.GetString(h, 0, 8) != "EFI PART") return null;
      long lba = BitConverter.ToInt64(h, 72); int n = BitConverter.ToInt32(h, 80), es = BitConverter.ToInt32(h, 84);
      var t = Read(s, lba * 4096, n * es);
      for (int i = 0; i < n; i++)
        if (Encoding.Unicode.GetString(t, i * es + 56, 72).TrimEnd('\0') == name)
          return Parse(s, BitConverter.ToInt64(t, i * es + 32) * 4096);
      return null; } }
  static Dictionary<string, byte[]> Parse(Stream s, long p) {
    var d = Read(s, p, 4096);
    int bps = BitConverter.ToUInt16(d, 11), spc = d[13], res = BitConverter.ToUInt16(d, 14), nf = d[16], rootn = BitConverter.ToUInt16(d, 17);
    long tot = BitConverter.ToUInt16(d, 19); if (tot == 0) tot = BitConverter.ToUInt32(d, 32);
    long fsz = BitConverter.ToUInt16(d, 22); bool f32 = fsz == 0; if (f32) fsz = BitConverter.ToUInt32(d, 36);
    long root = (res + nf * fsz) * bps, data = root + (rootn * 32 + bps - 1) / bps * bps;
    long ncl = (tot - data / bps) / spc; int bits = f32 ? 32 : (ncl < 4085 ? 12 : 16);
    var fat = Read(s, p + (long)res * bps, (int)(fsz * bps));
    var files = new Dictionary<string, byte[]>(StringComparer.OrdinalIgnoreCase);
    Func<uint, byte[]> chain = c => { var m = new MemoryStream(); int guard = 0;
      uint end = bits == 12 ? 0xFF8u : bits == 16 ? 0xFFF8u : 0x0FFFFFF8u;
      while (c >= 2 && c < end && guard++ < 300000) {
        var b = Read(s, p + data + (long)(c - 2) * spc * bps, spc * bps); m.Write(b, 0, b.Length);
        if (bits == 12) { int v = BitConverter.ToUInt16(fat, (int)(c * 3 / 2)); c = (uint)((c & 1) != 0 ? v >> 4 : v & 0xFFF); }
        else if (bits == 16) c = BitConverter.ToUInt16(fat, (int)c * 2);
        else c = BitConverter.ToUInt32(fat, (int)c * 4) & 0x0FFFFFFF; }
      return m.ToArray(); };
    Action<byte[], string, int> walk = null;
    walk = (dir, pre, depth) => { string lfn = "";
      for (int i = 0; i + 32 <= dir.Length && dir[i] != 0; i += 32) {
        if (dir[i] == 0xE5) { lfn = ""; continue; }
        if (dir[i + 11] == 0x0F) { var u = new byte[26]; Array.Copy(dir, i + 1, u, 0, 10); Array.Copy(dir, i + 14, u, 10, 12); Array.Copy(dir, i + 28, u, 22, 4);
          lfn = Encoding.Unicode.GetString(u).Split('\0')[0] + lfn; continue; }
        string sn = Encoding.ASCII.GetString(dir, i, 8).TrimEnd(), ext = Encoding.ASCII.GetString(dir, i + 8, 3).TrimEnd();
        string nm = lfn != "" ? lfn : (sn + (ext != "" ? "." + ext : "")).ToLower(); lfn = "";
        if (nm == "." || nm == ".." || (dir[i + 11] & 8) != 0) continue;
        uint c = BitConverter.ToUInt16(dir, i + 26); if (bits == 32) c |= (uint)BitConverter.ToUInt16(dir, i + 20) << 16;
        if ((dir[i + 11] & 16) != 0) { if (depth < 1 || nm == "qca6390") walk(chain(c), pre + nm + "/", depth + 1); }
        else if (System.Text.RegularExpressions.Regex.IsMatch(nm, @"^(adsp|slpi|venus)\.(mdt|b\d\d)$|^ht(btfw20\.tlv|nv20\.bin)$|^(amss20|m3|regdb)\.bin$")) {
          var all = chain(c); var f = new byte[BitConverter.ToUInt32(dir, i + 28)]; Array.Copy(all, f, f.Length); files[pre + nm] = f; } } };
    walk(f32 ? chain(BitConverter.ToUInt32(d, 44)) : Read(s, p + root, rootn * 32), "", 0);
    return files; }
}
'@
New-Item -ItemType Directory -Force $Out | Out-Null
foreach ($part in 'modem_a', 'bluetooth_a') {
  $files = $null
  foreach ($d in Get-CimInstance Win32_DiskDrive) { $files = [Fat]::Partition($d.DeviceID, $part); if ($files) { break } }
  if (-not $files) { throw "partition $part not found" }
  foreach ($k in $files.Keys) {
    $name = Split-Path $k -Leaf
    [IO.File]::WriteAllBytes((Join-Path $Out $name), $files[$k]); "{0}: {1} ({2} bytes)" -f $part, $name, $files[$k].Length
  }
}
foreach ($need in 'adsp.mdt', 'slpi.mdt', 'venus.mdt', 'htbtfw20.tlv', 'htnv20.bin') { if (-not (Test-Path (Join-Path $Out $need))) { Write-Warning "missing $need" } }
