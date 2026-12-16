# u3v_sdk.ps1 - shared helper for the PowerShell tests of the u3v_cam.dll SDK.
# Dot-source it, then call Initialize-U3V <path to u3v_cam.dll>.
# libusb-1.0.dll must sit next to u3v_cam.dll.
#
# All functions return the SDK status code (0 = OK, -5 = timeout, -13 = incomplete
# frame, -6 = protocol error, -2 = no device, -3 = USB open failed).

$script:U3VSource = @"
using System;
using System.Runtime.InteropServices;
public static class U3V {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct DeviceInfo {
        public ushort vendor_id; public ushort product_id;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string serial;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string model;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string manufacturer;
        public int device_index;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct CamInfo {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string manufacturer;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string model;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string serial;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string firmware_version;
        public uint sensor_width; public uint sensor_height; public uint width_max; public uint height_max;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct StreamConfig { public uint num_buffers; public uint timeout_ms; public uint transfer_size; }
    [StructLayout(LayoutKind.Sequential)]
    public struct Buffer {
        public IntPtr data; public uint size; public uint received_size;
        public uint width; public uint height; public uint pixel_format;
        public ulong timestamp; public ulong block_id; public ushort status;
    }
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr LoadLibraryExW(string path, IntPtr h, uint flags);
    public static bool Load(string path) { return LoadLibraryExW(path, IntPtr.Zero, 0x00000008) != IntPtr.Zero; }

    const string L = "u3v_cam.dll";
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern IntPtr u3v_get_version();
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_sdk_init();
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern void u3v_sdk_shutdown();
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_discover([In, Out] DeviceInfo[] info, int max_devices);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_open(out IntPtr cam, int device_index);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern void u3v_camera_close(IntPtr cam);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern IntPtr u3v_camera_get_info(IntPtr cam);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_width(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_height(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_offset_x(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_offset_y(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_pixel_format(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_get_payload_size(IntPtr cam, out uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_acq_mode(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_exposure(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_trigger_selector(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_trigger_mode(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_get_trigger_mode(IntPtr cam, out uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_trigger_source(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_get_trigger_source(IntPtr cam, out uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_set_trigger_activation(IntPtr cam, uint v);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_send_software_trigger(IntPtr cam);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern void u3v_camera_flush_stream(IntPtr cam);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_start(IntPtr cam);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_camera_stop(IntPtr cam);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_stream_create(out IntPtr stream, IntPtr cam, ref StreamConfig cfg);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern void u3v_stream_destroy(IntPtr stream);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_buffer_alloc(ref Buffer buf, uint size);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern void u3v_buffer_free(ref Buffer buf);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_stream_grab(IntPtr stream, ref Buffer buf);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern int u3v_stream_set_auto_restart(IntPtr stream, int enable);
    [DllImport(L, CallingConvention = CallingConvention.Cdecl)] public static extern uint u3v_stream_get_restart_count(IntPtr stream);
}
"@

$script:PixelFormats = @{ bayerrg8 = 0x01080009; bayergr8 = 0x01080008; bayergb8 = 0x0108000A; bayerbg8 = 0x0108000B; mono8 = 0x01080001 }
$script:TriggerSources = @{ line0 = 0; line1 = 1; line2 = 2; line3 = 3; software = 4 }

function Initialize-U3V([string]$DllPath) {
    $full = (Resolve-Path $DllPath).Path
    if (-not ("U3V" -as [type])) { Add-Type -TypeDefinition $script:U3VSource }
    if (-not [U3V]::Load($full)) { throw "cannot load $full (is libusb-1.0.dll next to it?)" }
    $null = [U3V]::u3v_sdk_init()
    $ver = [Runtime.InteropServices.Marshal]::PtrToStringAnsi([U3V]::u3v_get_version())
    $md5 = (Get-FileHash $full -Algorithm MD5).Hash.ToLower()
    return "dll $full version $ver md5 $md5"
}

function Find-U3VCamera([string]$Serial, [switch]$Quiet) {
    # Returns the device index of the camera with this serial (first camera when
    # $Serial is empty), or -1.
    $arr = New-Object 'U3V+DeviceInfo[]' 8
    $n = [U3V]::u3v_discover($arr, 8)
    $idx = -1
    for ($i = 0; $i -lt $n; $i++) {
        if (-not $Quiet) { Write-Host ("found: " + $arr[$i].model + " serial=" + $arr[$i].serial + " index=" + $arr[$i].device_index) }
        if ($idx -lt 0 -and ($Serial -eq "" -or $arr[$i].serial -eq $Serial)) { $idx = $arr[$i].device_index }
    }
    return $idx
}

function Open-U3VCamera([int]$Index) {
    $cam = [IntPtr]::Zero
    $rc = [U3V]::u3v_camera_open([ref]$cam, $Index)
    if ($rc -ne 0) { throw "u3v_camera_open failed: $rc" }
    return $cam
}

function Get-U3VCameraInfo([IntPtr]$Cam) {
    $p = [U3V]::u3v_camera_get_info($Cam)
    return [Runtime.InteropServices.Marshal]::PtrToStructure($p, [type]"U3V+CamInfo")
}

function Set-U3VConfig([IntPtr]$Cam, [int]$Width, [int]$Height, [string]$Format, [int]$ExposureUs, [string]$Trigger, [string]$Activation = "rising") {
    # $Trigger: "off" (free-run), "software", "line0".."line3"
    $rc = [U3V]::u3v_camera_set_pixel_format($Cam, [uint32]$script:PixelFormats[$Format]); if ($rc) { throw "set_pixel_format $rc" }
    $rc = [U3V]::u3v_camera_set_offset_x($Cam, 0); $rc = [U3V]::u3v_camera_set_offset_y($Cam, 0)
    $rc = [U3V]::u3v_camera_set_width($Cam, [uint32]$Width);   if ($rc) { throw "set_width $rc" }
    $rc = [U3V]::u3v_camera_set_height($Cam, [uint32]$Height); if ($rc) { throw "set_height $rc" }
    $rc = [U3V]::u3v_camera_set_exposure($Cam, [uint32]$ExposureUs); if ($rc) { throw "set_exposure $rc" }
    $acqRaw = 0; if ($env:U3V_PS_ACQMODE) { $acqRaw = [int]$env:U3V_PS_ACQMODE }   # A/B only: raw value for builds before 127e8856 (they wrote the constant unmapped; 2 = Continuous there)
    $rc = [U3V]::u3v_camera_set_acq_mode($Cam, [uint32]$acqRaw)   # U3V_ACQ_MODE_CONTINUOUS; build 127e8856+ maps it to the camera XML value
    $rc = [U3V]::u3v_camera_set_trigger_selector($Cam, 2)   # FrameStart
    if ($rc) { throw "set_trigger_selector $rc" }
    if ($Trigger -eq "off") {
        $rc = [U3V]::u3v_camera_set_trigger_mode($Cam, 0); if ($rc) { throw "set_trigger_mode $rc" }
    } else {
        $rc = [U3V]::u3v_camera_set_trigger_mode($Cam, 1); if ($rc) { throw "set_trigger_mode $rc" }
        $rc = [U3V]::u3v_camera_set_trigger_source($Cam, [uint32]$script:TriggerSources[$Trigger]); if ($rc) { throw "set_trigger_source $rc" }
        $act = 3; if ($Activation -eq "falling") { $act = 2 }
        $rc = [U3V]::u3v_camera_set_trigger_activation($Cam, [uint32]$act); if ($rc) { throw "set_trigger_activation $rc" }
    }
}

function New-U3VStream([IntPtr]$Cam, [int]$Buffers, [int]$TimeoutMs, [bool]$AutoRestart) {
    # Returns a hashtable with .stream and .buf; free it with Close-U3VStream.
    $cfg = New-Object 'U3V+StreamConfig'
    $cfg.num_buffers = [uint32]$Buffers; $cfg.timeout_ms = [uint32]$TimeoutMs; $cfg.transfer_size = 0
    $s = [IntPtr]::Zero
    $rc = [U3V]::u3v_stream_create([ref]$s, $Cam, [ref]$cfg); if ($rc) { throw "stream_create $rc" }
    $null = [U3V]::u3v_stream_set_auto_restart($s, $(if ($AutoRestart) { 1 } else { 0 }))
    $size = [uint32]0
    $rc = [U3V]::u3v_camera_get_payload_size($Cam, [ref]$size); if ($rc) { throw "get_payload_size $rc" }
    $buf = New-Object 'U3V+Buffer'
    $rc = [U3V]::u3v_buffer_alloc([ref]$buf, $size); if ($rc) { throw "buffer_alloc $rc" }
    return @{ stream = $s; buf = $buf; payload = $size; cam = $Cam }
}

function Close-U3VStream($S) {
    [U3V]::u3v_stream_destroy($S.stream)
    $b = $S.buf; [U3V]::u3v_buffer_free([ref]$b)
}

function Grab-U3V($S) {
    # Returns the status code; on 0 the block id is in $S.block_id.
    $b = $S.buf
    $rc = [U3V]::u3v_stream_grab($S.stream, [ref]$b)
    $S.buf = $b
    if ($rc -eq 0) { $S.block_id = $b.block_id }
    return $rc
}

function Get-U3VRestarts($S) { return [U3V]::u3v_stream_get_restart_count($S.stream) }

function Now { (Get-Date).ToString("HH:mm:ss") }
