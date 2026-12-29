module opencodelite.clipboardimage;

import aurora.image : decodeBmpImage, encodePng;
import opencodelite.attachments : maxImageBytes;
import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
import std.exception : enforce;

version (Windows) pragma(lib, "user32");

private enum maxBitmapBytes = 64 * 1024 * 1024 + 4096;

/// CF_DIB omits the 14-byte BITMAPFILEHEADER. Validate the dimensions and
/// stride before asking the shared bitmap decoder to allocate an image.
ubyte[] pngFromDib(const(ubyte)[] dib)
{
    enforce(dib.length >= 40 && dib.length <= maxBitmapBytes, "Unsupported clipboard bitmap size.");
    const header = littleEndianToNative!uint(dib[0 .. 4]);
    const width = littleEndianToNative!int(dib[4 .. 8]);
    const height = littleEndianToNative!int(dib[8 .. 12]);
    const planes = littleEndianToNative!ushort(dib[12 .. 14]);
    const depth = littleEndianToNative!ushort(dib[14 .. 16]);
    const compression = littleEndianToNative!uint(dib[16 .. 20]);
    const colors = littleEndianToNative!uint(dib[32 .. 36]);
    enforce(header >= 40 && header <= dib.length && planes == 1 &&
        (depth == 24 || depth == 32) && compression == 0,
        "Paste a PNG or an uncompressed 24/32-bit screenshot.");
    const rows = height < 0 ? -cast(long) height : cast(long) height;
    enforce(width > 0 && rows > 0 && width * rows <= 16_777_216,
        "Clipboard image is too large or empty.");
    const stride = (cast(ulong) width * (depth / 8) + 3) & ~3UL;
    const offset = header + 4UL * colors;
    enforce(offset + rows * stride <= dib.length, "Clipboard bitmap is incomplete.");
    auto bmp = new ubyte[14 + dib.length];
    bmp[0 .. 2] = cast(ubyte[]) "BM";
    bmp[2 .. 6] = nativeToLittleEndian(cast(uint) bmp.length);
    bmp[10 .. 14] = nativeToLittleEndian(cast(uint) (offset + 14));
    bmp[14 .. $] = dib[];
    return encodePng(decodeBmpImage(bmp));
}

/// Prefer text for rich selections. Only a native paste in the focused
/// composer should call this. Release the clipboard before encoding pixels.
ubyte[] clipboardPng()
{
    version (Windows)
    {
        import core.sys.windows.windows : CF_DIB, CF_UNICODETEXT, CloseClipboard,
            GetClipboardData, GlobalLock, GlobalSize, GlobalUnlock,
            IsClipboardFormatAvailable, OpenClipboard, RegisterClipboardFormatW;
        if (IsClipboardFormatAvailable(CF_UNICODETEXT)) return null;
        const png = RegisterClipboardFormatW("PNG"w.ptr);
        const direct = png && IsClipboardFormatAvailable(png);
        if (!direct && !IsClipboardFormatAvailable(CF_DIB)) return null;
        ubyte[] bytes;
        {
            enforce(OpenClipboard(null), "Clipboard busy. Try pasting again.");
            scope (exit) CloseClipboard();
            auto data = GetClipboardData(direct ? png : CF_DIB);
            enforce(data !is null, "Clipboard image unavailable.");
            const size = GlobalSize(data);
            enforce(size && size <= (direct ? maxImageBytes : maxBitmapBytes),
                "Clipboard image too large.");
            auto ptr = cast(ubyte*) GlobalLock(data);
            enforce(ptr !is null, "Could not read the clipboard image.");
            scope (exit) GlobalUnlock(data);
            bytes = ptr[0 .. size].dup;
        }
        return direct ? bytes : pngFromDib(bytes);
    }
    else return null;
}
