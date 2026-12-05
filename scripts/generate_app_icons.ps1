# Generates circular (circle-only, no square box) app icons from the
# existing neon badge in assets/images/app_icon.png.
#
# Scope: Android, Windows, Web.  iOS / macOS / Linux are intentionally
# NOT touched here (iOS forbids transparent icons; see notes in the repo).
#
# Usage:  powershell -ExecutionPolicy Bypass -File scripts/generate_app_icons.ps1

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

$SourcePath = Join-Path $Root 'assets/images/app_icon.png'

# Badge geometry in the 1024x1024 source.  The metallic ring's outer edge is
# ~310px from centre; cropping there removes the soft glow spill so the hard
# circular edge lands on the metal ring itself.
$SrcCx = 512.0
$SrcCy = 512.0
$SrcR  = 311.0

# Dark colour sampled from the source corners (used for adaptive / maskable
# backgrounds that must stay opaque).
$Bg = [System.Drawing.Color]::FromArgb(255, 8, 9, 13)

if (-not ('IconGen' -as [type])) {
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

public static class IconGen
{
    static double Clamp01(double v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }

    static int Channel(int argb, int shift) { return (argb >> shift) & 0xFF; }

    static int[] SampleBilinear(int[] sp, int sw, int sh, double x, double y)
    {
        int x0 = (int)Math.Floor(x), y0 = (int)Math.Floor(y);
        double fx = x - x0, fy = y - y0;
        int x1 = x0 + 1, y1 = y0 + 1;
        if (x0 < 0) x0 = 0; if (y0 < 0) y0 = 0;
        if (x1 < 0) x1 = 0; if (y1 < 0) y1 = 0;
        if (x0 >= sw) x0 = sw - 1; if (y0 >= sh) y0 = sh - 1;
        if (x1 >= sw) x1 = sw - 1; if (y1 >= sh) y1 = sh - 1;

        int c00 = sp[y0 * sw + x0], c10 = sp[y0 * sw + x1];
        int c01 = sp[y1 * sw + x0], c11 = sp[y1 * sw + x1];

        int[] o = new int[3];
        for (int k = 0; k < 3; k++)
        {
            int shift = 16 - k * 8;
            double top    = Channel(c00, shift) * (1 - fx) + Channel(c10, shift) * fx;
            double bottom = Channel(c01, shift) * (1 - fx) + Channel(c11, shift) * fx;
            o[k] = (int)Math.Round(top * (1 - fy) + bottom * fy);
        }
        return o;
    }

    // Renders a circular crop of the source into an outSize square.
    // fillFrac = visible circle diameter / outSize (e.g. 0.94 leaves 3% margin).
    // opaque   = compose over bg so the square is fully opaque (maskable icons).
    public static Bitmap RenderDisc(Bitmap src, double srcCx, double srcCy, double srcR,
                                    int outSize, double fillFrac, bool opaque, Color bg)
    {
        int sw = src.Width, sh = src.Height;
        BitmapData sdata = src.LockBits(new Rectangle(0, 0, sw, sh), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        int[] sp = new int[sw * sh];
        Marshal.Copy(sdata.Scan0, sp, 0, sp.Length);
        src.UnlockBits(sdata);

        int[] op = new int[outSize * outSize];
        double R = outSize * fillFrac / 2.0;
        double cx = (outSize - 1) / 2.0;
        double cy = (outSize - 1) / 2.0;

        for (int y = 0; y < outSize; y++)
        {
            for (int x = 0; x < outSize; x++)
            {
                double dx = x - cx, dy = y - cy;
                double dist = Math.Sqrt(dx * dx + dy * dy);
                double a = Clamp01(R + 0.5 - dist);

                int idx = y * outSize + x;
                if (a <= 0)
                {
                    op[idx] = opaque ? bg.ToArgb() : 0;
                    continue;
                }

                double sx = srcCx + dx / R * srcR;
                double sy = srcCy + dy / R * srcR;
                int[] c = SampleBilinear(sp, sw, sh, sx, sy);

                if (!opaque)
                {
                    int aa = (int)Math.Round(255 * a);
                    op[idx] = (aa << 24) | (c[0] << 16) | (c[1] << 8) | c[2];
                }
                else
                {
                    int r = (int)Math.Round(c[0] * a + bg.R * (1 - a));
                    int g = (int)Math.Round(c[1] * a + bg.G * (1 - a));
                    int b = (int)Math.Round(c[2] * a + bg.B * (1 - a));
                    op[idx] = (255 << 24) | (r << 16) | (g << 8) | b;
                }
            }
        }

        Bitmap outBmp = new Bitmap(outSize, outSize, PixelFormat.Format32bppArgb);
        BitmapData ddata = outBmp.LockBits(new Rectangle(0, 0, outSize, outSize), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
        Marshal.Copy(op, 0, ddata.Scan0, op.Length);
        outBmp.UnlockBits(ddata);
        return outBmp;
    }
}
'@
}

$src = [System.Drawing.Bitmap]::FromFile($SourcePath)

function Save-Disc {
    param(
        [int]$Size,
        [double]$Fill,
        [bool]$Opaque,
        [string]$OutPath
    )
    $dir = Split-Path -Parent $OutPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $bmp = [IconGen]::RenderDisc($src, $SrcCx, $SrcCy, $SrcR, $Size, $Fill, $Opaque, $Bg)
    $bmp.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Write-Output "wrote $OutPath ($Size px)"
}

function New-PngBytes {
    param([int]$Size, [double]$Fill, [bool]$Opaque)
    $bmp = [IconGen]::RenderDisc($src, $SrcCx, $SrcCy, $SrcR, $Size, $Fill, $Opaque, $Bg)
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    # Comma prevents PowerShell from unrolling the byte[] into individual bytes.
    return ,([byte[]]$ms.ToArray())
}

# ---------------------------------------------------------------- master ----
Save-Disc -Size 1024 -Fill 0.94 -Opaque $false -OutPath 'assets/images/app_icon_circle.png'

# --------------------------------------------------------------- Android ----
$legacy = @{ 'mdpi' = 48; 'hdpi' = 72; 'xhdpi' = 96; 'xxhdpi' = 144; 'xxxhdpi' = 192 }
foreach ($k in $legacy.Keys) {
    Save-Disc -Size $legacy[$k] -Fill 0.94 -Opaque $false `
        -OutPath "android/app/src/main/res/mipmap-$k/ic_launcher.png"
}

$foreground = @{ 'mdpi' = 108; 'hdpi' = 162; 'xhdpi' = 216; 'xxhdpi' = 324; 'xxxhdpi' = 432 }
foreach ($k in $foreground.Keys) {
    # Adaptive foreground: badge disc ~63% of the 108dp canvas so the metal
    # ring nearly meets the launcher mask, leaving only a thin dark rim.
    Save-Disc -Size $foreground[$k] -Fill 0.63 -Opaque $false `
        -OutPath "android/app/src/main/res/mipmap-$k/ic_launcher_foreground.png"
}

# --------------------------------------------------------------- Windows ----
$icoSizes = @(16, 24, 32, 48, 64, 128, 256)
$pngEntries = @()
foreach ($s in $icoSizes) {
    $bytes = New-PngBytes -Size $s -Fill 0.94 -Opaque $false
    $pngEntries += [pscustomobject]@{ Size = $s; Bytes = $bytes }
}

$icoPath = 'windows/runner/resources/app_icon.ico'
$fs = [System.IO.File]::Create($icoPath)
$bw = New-Object System.IO.BinaryWriter($fs)
$bw.Write([UInt16]0)                 # reserved
$bw.Write([UInt16]1)                 # type = icon
$bw.Write([UInt16]$pngEntries.Count) # count

$offset = 6 + (16 * $pngEntries.Count)
$offsets = @()
foreach ($e in $pngEntries) {
    $dim = if ($e.Size -ge 256) { 0 } else { $e.Size }
    $bw.Write([Byte]$dim)
    $bw.Write([Byte]$dim)
    $bw.Write([Byte]0)      # colour count
    $bw.Write([Byte]0)      # reserved
    $bw.Write([UInt16]1)    # planes
    $bw.Write([UInt16]32)   # bit count
    $bw.Write([UInt32]$e.Bytes.Length)
    $bw.Write([UInt32]$offset)
    $offsets += $offset
    $offset += $e.Bytes.Length
}
foreach ($e in $pngEntries) { $bw.Write([byte[]]$e.Bytes) }
$bw.Flush(); $bw.Close(); $fs.Close()
Write-Output "wrote $icoPath ($($pngEntries.Count) sizes)"

# ------------------------------------------------------------------- Web ----
Save-Disc -Size 48  -Fill 0.94 -Opaque $false -OutPath 'web/favicon.png'
Save-Disc -Size 192 -Fill 0.94 -Opaque $false -OutPath 'web/icons/Icon-192.png'
Save-Disc -Size 512 -Fill 0.94 -Opaque $false -OutPath 'web/icons/Icon-512.png'
# Maskable icons must be fully opaque with the mark inside the safe zone.
Save-Disc -Size 192 -Fill 0.80 -Opaque $true  -OutPath 'web/icons/Icon-maskable-192.png'
Save-Disc -Size 512 -Fill 0.80 -Opaque $true  -OutPath 'web/icons/Icon-maskable-512.png'

$src.Dispose()
Write-Output 'DONE'
