from pathlib import Path
import math
import re
import struct
import zlib


def png_bytes(size: int) -> bytes:
    pixels = bytearray()
    for y in range(size):
        pixels.append(0)
        for x in range(size):
            nx, ny = x / size, y / size
            # Deep violet app tile with a subtle blue lower-right glow.
            glow = max(0.0, 1.0 - math.sqrt((nx - 0.78) ** 2 + (ny - 0.82) ** 2) / 0.9)
            red = int(38 + 22 * glow)
            green = int(31 + 15 * glow)
            blue = int(91 + 75 * glow)
            px, py = x / size, y / size
            # White laptop outline and a phone slab: a distinct device-to-device mark.
            laptop = (0.20 <= px <= 0.78 and 0.27 <= py <= 0.68)
            laptop_edge = laptop and (
                abs(px - 0.24) < 0.035 or abs(px - 0.74) < 0.035
                or abs(py - 0.30) < 0.035 or abs(py - 0.65) < 0.035
            )
            base = 0.17 <= px <= 0.81 and 0.69 <= py <= 0.75
            phone = 0.57 <= px <= 0.72 and 0.39 <= py <= 0.64
            phone_edge = phone and (
                abs(px - 0.59) < 0.025 or abs(px - 0.70) < 0.025
                or abs(py - 0.41) < 0.025 or abs(py - 0.62) < 0.025
            )
            phone_dot = phone and 0.635 <= px <= 0.655 and 0.585 <= py <= 0.605
            if laptop_edge or base or phone_edge or phone_dot:
                red = green = blue = 250
            pixels.extend((red, green, blue, 255))
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(pixels), 9))
            + chunk(b"IEND", b""))


def main() -> None:
    root = Path(".")
    android_res = root / "android/app/src/main/res"
    if android_res.exists():
        for density, size in (("mdpi", 48), ("hdpi", 72), ("xhdpi", 96),
                              ("xxhdpi", 144), ("xxxhdpi", 192)):
            folder = android_res / f"mipmap-{density}"
            folder.mkdir(parents=True, exist_ok=True)
            (folder / "ic_launcher.png").write_bytes(png_bytes(size))
        manifest = root / "android/app/src/main/AndroidManifest.xml"
        if manifest.exists():
            content = manifest.read_text(encoding="utf-8")
            if 'android:icon="@mipmap/ic_launcher"' not in content:
                content = content.replace(
                    "<application",
                    '<application android:icon="@mipmap/ic_launcher"',
                    1,
                )
            manifest.write_text(content, encoding="utf-8")

    # Flutter's Windows runner uses this ICO for the executable and taskbar.
    icon_path = root / "windows/runner/resources/app_icon.ico"
    icon_path.parent.mkdir(parents=True, exist_ok=True)
    if icon_path.parent.exists():
        png = png_bytes(256)
        header = struct.pack("<HHH", 0, 1, 1)
        entry = struct.pack("<BBBBHHII", 0, 0, 0, 0, 1, 32, len(png), 22)
        icon_path.write_bytes(header + entry + png)

        # Explicitly bind the generated Windows runner to our custom icon.
        runner_rc = root / "windows/runner/Runner.rc"
        if runner_rc.exists():
            resource_line = r'IDI_APP_ICON ICON "resources\\app_icon.ico"'
            rc_content = runner_rc.read_text(encoding="utf-8")
            if "IDI_APP_ICON" in rc_content:
                rc_content = re.sub(
                    r'IDI_APP_ICON\s+ICON\s+"[^"]+"',
                    resource_line,
                    rc_content,
                    count=1,
                )
            else:
                rc_content = resource_line + "\n" + rc_content
            runner_rc.write_text(rc_content, encoding="utf-8")


if __name__ == "__main__":
    main()
