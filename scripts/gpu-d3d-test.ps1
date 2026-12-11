# Lists the graphics adapters DirectX sees (DXGI) and creates a Direct3D 11 device on the one with the given PCI
# device id (default 7550 = RX 9070 XT). Creating a device makes the driver power the chip up, so this is the
# smallest "is the card usable" test: no window, no rendering. Each line is printed before the next call, so a hang
# inside the driver is visible as a missing result line. No admin. Usage: gpu-d3d-test.ps1 [-DeviceId 0x7550] [-ListOnly]
param([int]$DeviceId = 0x7550, [switch]$ListOnly)
$src = @'
using System; using System.Diagnostics; using System.Runtime.InteropServices;
public static class D3dTest {
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int EnumAdapters1Fn(IntPtr self, uint index, out IntPtr adapter);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetDesc1Fn(IntPtr self, IntPtr desc);
  [DllImport("dxgi.dll")] static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr factory);
  [DllImport("d3d11.dll")] static extern int D3D11CreateDevice(IntPtr adapter, int driverType, IntPtr software, uint flags, IntPtr levels, uint nLevels, uint sdk, out IntPtr device, out int level, out IntPtr ctx);
  static Delegate Vt(IntPtr obj, int index, Type t) { IntPtr vt = Marshal.ReadIntPtr(obj); IntPtr fn = Marshal.ReadIntPtr(vt, index * IntPtr.Size); return Marshal.GetDelegateForFunctionPointer(fn, t); }
  public static void Run(int deviceId, bool create) {
    Guid iid = new Guid("770aae78-f26f-4dba-a829-253c83d1b387"); IntPtr f;
    int hr = CreateDXGIFactory1(ref iid, out f);
    if (hr != 0) { Console.WriteLine("CreateDXGIFactory1 failed 0x" + hr.ToString("X8")); return; }
    EnumAdapters1Fn en = (EnumAdapters1Fn)Vt(f, 12, typeof(EnumAdapters1Fn));
    for (uint i = 0; i < 16; i++) {
      IntPtr a; hr = en(f, i, out a); if (hr != 0) break;
      IntPtr d = Marshal.AllocHGlobal(320); for (int k = 0; k < 320; k++) Marshal.WriteByte(d, k, 0);
      ((GetDesc1Fn)Vt(a, 10, typeof(GetDesc1Fn)))(a, d);
      string name = Marshal.PtrToStringUni(d); int ven = Marshal.ReadInt32(d, 256); int dev = Marshal.ReadInt32(d, 260);
      long ded = Marshal.ReadInt64(d, 272); int luid = Marshal.ReadInt32(d, 296); int flags = Marshal.ReadInt32(d, 304);
      Console.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + " adapter " + i + ": " + name + " [" + ven.ToString("X4") + ":" + dev.ToString("X4") + "] dedicated " + (ded >> 20) + " MB, luid 0x" + luid.ToString("X8") + ", flags " + flags);
      if (create && dev == deviceId) {
        Console.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "   creating a Direct3D 11 device on it ...");
        Stopwatch sw = Stopwatch.StartNew(); IntPtr dv, cx; int lvl;
        hr = D3D11CreateDevice(a, 0, IntPtr.Zero, 0, IntPtr.Zero, 0, 7, out dv, out lvl, out cx);
        Console.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "   result 0x" + hr.ToString("X8") + ", feature level 0x" + lvl.ToString("X") + ", took " + sw.ElapsedMilliseconds + " ms");
      }
      Marshal.FreeHGlobal(d);
    }
  }
}
'@
Add-Type -TypeDefinition $src
[D3dTest]::Run($DeviceId, -not $ListOnly)
