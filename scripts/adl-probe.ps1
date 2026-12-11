# Reads the Radeon cards' telemetry through the AMD driver (ADL, atiadlxx.dll): clocks, temperatures, fan, voltages.
# Read-only, no admin, no direct hardware access (the same interface Adrenalin and monitoring overlays use).
# One line per adapter. Sensor numbers are ADL PMLOG indices; the known ones are named.
$src = @'
using System; using System.Runtime.InteropServices; using System.Text; using System.Collections.Generic;
public static class AdlProbe {
  public delegate IntPtr MallocCb(int size);
  [DllImport("atiadlxx.dll")] static extern int ADL2_Main_Control_Create(MallocCb cb, int connectedOnly, out IntPtr ctx);
  [DllImport("atiadlxx.dll")] static extern int ADL2_Main_Control_Destroy(IntPtr ctx);
  [DllImport("atiadlxx.dll")] static extern int ADL2_Adapter_NumberOfAdapters_Get(IntPtr ctx, out int n);
  [DllImport("atiadlxx.dll")] static extern int ADL2_Adapter_AdapterInfo_Get(IntPtr ctx, IntPtr info, int size);
  [DllImport("atiadlxx.dll")] static extern int ADL2_New_QueryPMLogData_Get(IntPtr ctx, int adapterIndex, IntPtr data);
  static IntPtr Alloc(int s) { return Marshal.AllocCoTaskMem(s); }
  static MallocCb cb = new MallocCb(Alloc);
  public static string Run() {
    StringBuilder sb = new StringBuilder(); IntPtr ctx;
    int r = ADL2_Main_Control_Create(cb, 1, out ctx); if (r != 0) return "ADL create failed: " + r;
    int n; ADL2_Adapter_NumberOfAdapters_Get(ctx, out n);
    const int SZ = 1572; IntPtr buf = Marshal.AllocCoTaskMem(SZ * Math.Max(n, 1));
    for (int i = 0; i < SZ * n; i++) Marshal.WriteByte(buf, i, 0);
    r = ADL2_Adapter_AdapterInfo_Get(ctx, buf, SZ * n);
    HashSet<int> seen = new HashSet<int>();
    for (int i = 0; i < n; i++) {
      IntPtr p = IntPtr.Add(buf, i * SZ);
      int idx = Marshal.ReadInt32(p, 4); int bus = Marshal.ReadInt32(p, 264);
      string name = Marshal.PtrToStringAnsi(IntPtr.Add(p, 280));
      if (seen.Contains(bus)) continue; seen.Add(bus);
      sb.Append(name + " (bus " + bus + "):");
      IntPtr d = Marshal.AllocCoTaskMem(2052); for (int k = 0; k < 2052; k++) Marshal.WriteByte(d, k, 0);
      int q = ADL2_New_QueryPMLogData_Get(ctx, idx, d);
      if (q != 0) { sb.AppendLine(" PMLOG query failed " + q); continue; }
      for (int s = 0; s < 256; s++) { int sup = Marshal.ReadInt32(d, 4 + s * 8); int val = Marshal.ReadInt32(d, 8 + s * 8); if (sup != 0) sb.Append(" s" + s + "=" + val); }
      sb.AppendLine(); Marshal.FreeCoTaskMem(d);
    }
    ADL2_Main_Control_Destroy(ctx); return sb.ToString();
  }
}
'@
Add-Type -TypeDefinition $src
$names = @{ 1 = 'gpu_MHz'; 2 = 'mem_MHz'; 8 = 't_edge'; 9 = 't_mem'; 10 = 't_vr_core'; 11 = 't_vr_mem'; 14 = 'fan_rpm'; 15 = 'fan_pct'; 16 = 'soc_mV'; 19 = 'gpu_load'; 20 = 'mem_load'; 21 = 'core_mV'; 22 = 'mem_mV'; 23 = 'asic_W'; 24 = 't_vr_soc'; 27 = 't_hotspot'; 28 = 't_gfx'; 29 = 't_soc'; 30 = 'gfx_W'; 35 = 'throttle'; 40 = 'bus_gen'; 41 = 'bus_lanes' }
foreach ($l in ([AdlProbe]::Run() -split "`r?`n")) {
    if (-not $l.Trim()) { continue }
    $out = [regex]::Replace($l, ' s(\d+)=(-?\d+)', { param($m) $i = [int]$m.Groups[1].Value; if ($names.ContainsKey($i)) { ' ' + $names[$i] + '=' + $m.Groups[2].Value } else { '' } })
    '{0:HH:mm:ss} {1}' -f (Get-Date), $out
}
