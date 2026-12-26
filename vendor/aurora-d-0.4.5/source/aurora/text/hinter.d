module aurora.text.hinter;

/**
 * Experimental TrueType bytecode hinting interpreter (pure D, dependency-free).
 *
 * Contains handlers for the TrueType instruction set. Conformance is not yet
 * established. Natural grayscale hinting is the approved shared default;
 * complete native compatibility remains unachieved.
 * The implemented instruction families include:
 *
 *   - Font program (`fpgm`), CVT program (`prep`), per-glyph programs.
 *   - Full opcode set: DELTAP/C, SROUND/S45ROUND, GETINFO, INSTCTRL/SCANCTRL,
 *     FDEF/IDEF/CALL/LOOPCALL, IUP, SHP/SHC/SHZ/SHPIX,
 *     MDRP/MIRP/MIAP/MDAP/MSIRP/ALIGNRP/ALIGNPTS/IP/ISECT, stack/flow-control.
 *   - Four phantom points (left/right bearings, top/bottom) appended per glyph;
 *     IUP never touches them.
 *   - Twilight-zone semantics: points moved in zone 0 re-base their `org`.
 *   - Graphics-state defaults from `tt_default_graphics_state`.
 *
 * Consumes design units; returns F26Dot6 pixel coordinates alongside legacy
 * integer pixel coordinates. All internal math is F26Dot6. Malformed streams abort with
 * `HintAbort`; callers fall back to the unhinted outline so bad fonts can
 * never blank glyphs.
 */

import std.math : abs, sqrt;
import std.format;

struct HintingCounters
{
    ulong attempts;
    ulong successes;
}

private HintingCounters _hintingCounters;
HintingCounters hintingCounters() @safe nothrow @nogc { return _hintingCounters; }

/// Raised when hinting cannot proceed; callers fall back to the raw outline.
final class HintAbort : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__) pure @safe
    {
        super(message, file, line);
    }
}

private enum uint tag(string value) =
    (cast(uint) value[0] << 24) | (cast(uint) value[1] << 16) |
    (cast(uint) value[2] << 8) | cast(uint) value[3];

private ushort be16(const(ubyte)[] data, size_t offset)
{
    if (offset + 2 > data.length) throw new HintAbort("Truncated table read");
    return cast(ushort) ((cast(uint) data[offset] << 8) | data[offset + 1]);
}

private short beS16(const(ubyte)[] data, size_t offset)
{
    return cast(short) be16(data, offset);
}

private uint be32(const(ubyte)[] data, size_t offset)
{
    if (offset + 4 > data.length) throw new HintAbort("Truncated table read");
    return (cast(uint) data[offset] << 24) | (cast(uint) data[offset + 1] << 16) |
        (cast(uint) data[offset + 2] << 8) | cast(uint) data[offset + 3];
}

/// Version-1 gasp selects symmetric smoothing and grid-fitting independently.
/// Native reference probes use both by default for absent/version-0 tables.
ushort naturalGaspFlags(const(ubyte)[] data, int pixelSize)
{
    enum ushort defaults = 0x000C;
    if (data.length < 4 || be16(data, 0) != 1) return defaults;
    const count = be16(data, 2);
    if (count > (data.length - 4) / 4)
        throw new HintAbort("Truncated gasp ranges");
    foreach (i; 0 .. count)
    {
        const offset = 4 + cast(size_t) i * 4;
        if (pixelSize <= be16(data, offset))
            return be16(data, offset + 2);
    }
    return defaults;
}

private int beS32(const(ubyte)[] data, size_t offset)
{
    if (offset + 4 > data.length) throw new HintAbort("Truncated table read");
    const u = (cast(uint) data[offset] << 24) | (cast(uint) data[offset + 1] << 16) |
        (cast(uint) data[offset + 2] << 8) | cast(uint) data[offset + 3];
    return cast(int) u;
}

private long mulDiv(long a, long b, long c) @safe pure nothrow @nogc
{
    if (c == 0) return 0;
    return cast(int) (cast(long) a * b / c);
}

/// Preserve the nearest F26Dot6 interpolation result before later grid rounding.
/// Truncation can put an exact half-pixel on the wrong side of the boundary.
private long roundedMulDiv(long a, long b, long c) @safe pure nothrow @nogc
{
    if (c == 0) return 0;
    const product = a * b;
    const numerator = product < 0 ? -product : product;
    const denominator = c < 0 ? -c : c;
    const value = (numerator + denominator / 2) / denominator;
    return (product < 0) != (c < 0) ? -value : value;
}

/// Scale design units directly to F26Dot6 without truncating the scale first.
private long scaleDesignUnits(long value, int pixelSize, int unitsPerEm)
    @safe pure nothrow @nogc
{
    const denominator = unitsPerEm > 0 ? unitsPerEm : 1;
    const product = value * pixelSize * 64;
    return (product + (product >= 0 ? denominator / 2 : -denominator / 2)) / denominator;
}

private long mulFix(long a, long b) @safe pure nothrow @nogc
{
    const long product = cast(long) a * b;
    return cast(int) ((product + 0x2000 + (product >> 63)) >> 14);
}

private long dotFix(long ax, long ay, long bx, long by) @safe pure nothrow @nogc
{
    const long product = cast(long) ax * bx + cast(long) ay * by;
    return cast(int) ((product + 0x2000 + (product >> 63)) >> 14);
}

/// Input to hint one glyph.
struct HintInput
{
    const(ubyte)[] instructions;
    int[] xs;
    int[] ys;
    bool[] onCurve;
    int[] contours;
    int unitsPerEm;
    int pixelSize;
    int lsb;
    int advance;
    int tsb;
    int vadvance;
    const(ubyte)[] fpgm;
    const(ubyte)[] prep;
    int[] normalizedAxes;  /// Variation coordinates (2.14) for GETVARIATION.
    bool composite;       /// Composite accent placement may shift untouched points.
}

/// Grid-fitted result. Integer pixel coordinates remain for compatibility;
/// rasterizers must use xs26Dot6/ys26Dot6 to retain fractional outline detail.
struct HintedGlyph
{
    int[] xs;
    int[] ys;
    long[] xs26Dot6;
    long[] ys26Dot6;
    long originX26Dot6;  /// Hinted left phantom point; normalize outlines to this origin.
    bool[] onCurve;
    int[] contours;
    int xMin;
    int xMax;
    int yMin;
    int yMax;
    int lsb;
    int advance;
    int tsb;
    int vadvance;
}

/// One outline point in a zone (F26Dot6 coordinates internally).
private struct Pt
{
    long orgX;
    long orgY;
    long curX;
    long curY;
    long orusX;
    long orusY;
    bool touchX;
    bool touchY;
    bool onCurve;
    // Exact scaled coordinates, with unitsPerEm as their shared denominator.
    // IP needs the design-point ratio while phantom points retain their
    // initial physical-grid rounding. Keep other instructions' state separate.
    long ipOriginalX, ipOriginalY;
}

/// A point zone (glyph zone or twilight zone).
private struct HintPoints
{
    private Pt[] data;
    size_t length() const @safe pure nothrow @nogc { return data.length; }
    void length(size_t count)
    {
        // TrueType point indices are 16-bit, plus the four phantom points.
        if (count > 65540) throw new HintAbort("Point-zone allocation limit exceeded");
        data.length = count;
    }
    void opAssign(Pt[] points) { data = points; }
    ref Pt opIndex(size_t index)
    {
        if (index >= data.length) throw new HintAbort("Point index outside its zone");
        return data[index];
    }
    ref const(Pt) opIndex(size_t index) const
    {
        if (index >= data.length) throw new HintAbort("Point index outside its zone");
        return data[index];
    }
    Pt[] opSlice() { return data; }
    void opSliceAssign(const(Pt)[] source) { data[] = source; }
}

private struct Zone
{
    HintPoints points;
    int[] contours;
    bool twilight;

    int nPoints() const @safe pure nothrow @nogc { return cast(int) points.length; }
    int nContours() const @safe pure nothrow @nogc { return cast(int) contours.length; }
}

private struct FuncDef
{
    bool active;
    const(ubyte)[] body;
    size_t start;
    size_t end;
}

private struct CallRec
{
    size_t returnIP;
    const(ubyte)[] returnCode;
    size_t returnSize;
    int count;
    FuncDef def;
}

private alias RoundFunc = long delegate(long distance, long compensation) @safe pure nothrow @nogc;

private static long roundNone(long distance, long compensation) @safe pure nothrow @nogc
{
    return distance;
}

private static long roundToGrid(long distance, long compensation) @safe pure nothrow @nogc
{
    return roundGridMagnitude(distance, compensation, 64, 32, 0);
}

private static long roundToHalfGrid(long distance, long compensation) @safe pure nothrow @nogc
{
    return roundGridMagnitude(distance, compensation, 64, 0, 32);
}

private static long roundToDoubleGrid(long distance, long compensation) @safe pure nothrow @nogc
{
    return roundGridMagnitude(distance, compensation, 32, 16, 0);
}

private static long roundDownToGrid(long distance, long compensation) @safe pure nothrow @nogc
{
    return roundGridMagnitude(distance, compensation, 64, 0, 0);
}

private static long roundUpToGrid(long distance, long compensation) @safe pure nothrow @nogc
{
    return roundGridMagnitude(distance, compensation, 64, 63, 0);
}

// TrueType rounds the magnitude and restores the sign. Half-grid ties and
// negative distances must use the same lattice as their positive counterparts.
private static long roundGridMagnitude(long distance, long compensation,
    long period, long bias, long phase) @safe pure nothrow @nogc
{
    const magnitude = distance < 0 ? -distance : distance;
    long rounded = ((magnitude + compensation + bias) & ~(period - 1)) + phase;
    if (rounded < 0) rounded = phase;
    return distance < 0 ? -rounded : rounded;
}

private static long roundSuperGrid(long distance, long compensation, long period,
    int phase, int threshold) @safe pure nothrow @nogc
{
    if (distance >= 0)
    {
        long val = distance + threshold - phase + compensation;
        val = (val / period) * period;
        val += phase;
        if (val < 0) val = phase;
        return cast(int) val;
    }
    else
    {
        long val = threshold - phase + compensation - distance;
        val = -((val / period) * period);
        val -= phase;
        if (val > 0) val = -phase;
        return cast(int) val;
    }
}

/// Execution context for one program run (class = mutable by reference).
private final class Context
{
    TrueTypeHinter owner;
    long[] cvt;
    long[] storage;
    int unitsPerEm;
    int pixelSize;

    const(ubyte)[] code;
    size_t codeSize;
    size_t ip;
    long[] stack;

    int rp0, rp1, rp2;
    int zoneSelect0 = 1, zoneSelect1 = 1, zoneSelect2 = 1;
    int projVectorX = 0x4000, projVectorY = 0;
    int freeVectorX = 0x4000, freeVectorY = 0;
    int dualVectorX = 0x4000, dualVectorY = 0;
    int moveX = 0x4000, moveY = 0;
    int loop = 1;
    int roundState = 1;
    int minimumDistance = 64;
    int controlValueCutIn = 68;
    int singleWidthCutIn = 0;
    int singleWidthValue = 0;
    int deltaBase = 9;
    int deltaShift = 3;
    bool autoFlip = true;
    int instructControl;
    long scanControl;
    int scanType;
    int period, phase, threshold;
    bool naturalGrid;
    bool naturalSymmetric = true;
    bool glyphProgram;
    bool composite;
    bool nativeTextExperiment;
    bool refinedTextExperiment;
    uint iupAxes;
    
    Zone zone0;
    Zone zone1;
    Zone zone2;
    Zone twilight;

    FuncDef[] fdefs;
    FuncDef[] idefs;
    CallRec[] callStack;

    int[] normalizedAxes;

    this(TrueTypeHinter owner, long[] cvt, long[] storage, int unitsPerEm,
        int pixelSize, bool borrowDefinitions = false)
    {
        this.owner = owner;
        this.cvt = cvt;
        this.storage = storage;
        this.unitsPerEm = unitsPerEm;
        this.pixelSize = pixelSize;
        naturalGrid = owner !is null && owner._naturalGrid;
        nativeTextExperiment = owner !is null && owner._nativeTextExperiment;
        refinedTextExperiment = owner !is null && owner._refinedTextExperiment;
        naturalSymmetric = owner is null || owner._naturalSymmetric;
        // Normal glyph programs only look up definitions prepared for this
        // face and size. FDEF and IDEF detach before writing a local override.
        fdefs = borrowDefinitions ? owner._fdefs[] : new FuncDef[256];
        idefs = borrowDefinitions ? owner._idefs[] : new FuncDef[256];
        roundState = 1;
    }

    // The logical stack shrinks on POP. Appending to the shortened slice
    // would copy the still-live prefix on every subsequent PUSH. Keep its
    // storage private to this program context and reuse the spare slots.
    private long[] stackStorage;
    void push(long value)
    {
        const used = stack.length;
        if (used == stackStorage.length)
            stackStorage.length = used ? used * 2 : 32;
        stackStorage[used] = value;
        stack = stackStorage[0 .. used + 1];
    }

    void jumpRelative(int offset)
    {
        const target = cast(long) ip - 1 + offset;
        if (target < 0 || target > codeSize)
            throw new HintAbort("Relative jump outside program");
        ip = cast(size_t) target;
    }

    long scaleDesign(long value) const @safe pure nothrow @nogc
    {
        return scaleDesignUnits(value, pixelSize, unitsPerEm);
    }

    long pop()
    {
        if (stack.length == 0) throw new HintAbort("Stack underflow");
        const value = stack[$ - 1];
        stack.length = stack.length - 1;
        return value;
    }

    long project(long x, long y) const @safe pure nothrow @nogc
    {
        return dotFix(x, y, projVectorX, projVectorY);
    }

    long dualProject(long x, long y) const @safe pure nothrow @nogc
    {
        return dotFix(x, y, dualVectorX, dualVectorY);
    }

    long dualProject2(long x1, long y1, long x2, long y2) const @safe pure nothrow @nogc
    {
        return dotFix(x1 - x2, y1 - y2, dualVectorX, dualVectorY);
    }

    void computeMoveVector()
    {
        const fdpx = mulFix(freeVectorX, projVectorX);
        const fdpy = mulFix(freeVectorY, projVectorY);
        const fDotP = fdpx + fdpy;
        if (fDotP >= 0x3FFE)
        {
            moveX = freeVectorX;
            moveY = freeVectorY;
        }
        else if (fDotP > -0x400 && fDotP < 0x400)
        {
            moveX = 0;
            moveY = 0;
        }
        else
        {
            moveX = cast(int) (cast(long) freeVectorX * 0x4000 / fDotP);
            moveY = cast(int) (cast(long) freeVectorY * 0x4000 / fDotP);
        }
    }

    void setProjection(int axis)
    {
        if (axis == 1) { projVectorX = 0x4000; projVectorY = 0; }
        else { projVectorX = 0; projVectorY = 0x4000; }
        dualVectorX = projVectorX; dualVectorY = projVectorY;
        computeMoveVector();
    }

    void setFreedom(int axis)
    {
        if (axis == 1) { freeVectorX = 0x4000; freeVectorY = 0; }
        else { freeVectorX = 0; freeVectorY = 0x4000; }
        computeMoveVector();
    }

    void setVectors(int axis)
    {
        if (axis == 1) { projVectorX = 0x4000; projVectorY = 0; freeVectorX = 0x4000; freeVectorY = 0; }
        else { projVectorX = 0; projVectorY = 0x4000; freeVectorX = 0; freeVectorY = 0x4000; }
        dualVectorX = projVectorX; dualVectorY = projVectorY;
        computeMoveVector();
    }

    void setProjectionVector(int x, int y)
    {
        const length = sqrt(cast(double) x * x + cast(double) y * y);
        if (length < 1e-6) { projVectorX = 0x4000; projVectorY = 0; }
        else { projVectorX = cast(int) (x * 0x4000 / length); projVectorY = cast(int) (y * 0x4000 / length); }
        dualVectorX = projVectorX; dualVectorY = projVectorY;
        computeMoveVector();
    }

    void setFreedomVector(int x, int y)
    {
        const length = sqrt(cast(double) x * x + cast(double) y * y);
        if (length < 1e-6) { freeVectorX = 0x4000; freeVectorY = 0; }
        else { freeVectorX = cast(int) (x * 0x4000 / length); freeVectorY = cast(int) (y * 0x4000 / length); }
        computeMoveVector();
    }

    void setSuperRound(int selector, bool is45)
    {
        const gridPeriod = is45 ? 0x2D41 : 0x4000;
        switch (selector & 0xC0)
        {
            case 0x00: period = gridPeriod / 2; break;
            case 0x40: period = gridPeriod; break;
            case 0x80: period = gridPeriod * 2; break;
            default: period = gridPeriod; break;
        }
        switch (selector & 0x30)
        {
            case 0x00: phase = 0; break;
            case 0x10: phase = period / 4; break;
            case 0x20: phase = period / 2; break;
            default: phase = period * 3 / 4; break;
        }
        if ((selector & 0x0F) == 0)
            threshold = period - 1;
        else
            threshold = ((selector & 0x0F) - 4) * period / 8;
        period >>= 8;
        phase >>= 8;
        threshold >>= 8;
        roundState = is45 ? 7 : 6;
    }

    /// Round a distance per the current round state (dispatch method).
    long roundDistance(long distance, long compensation) const @safe pure nothrow @nogc
    {
        // Asymmetric supersampling changes rounding, not the outline's aspect
        // ratio. ROUND in the size program still uses the physical pixel grid.
        const finerGrid = naturalGrid && glyphProgram &&
            (refinedTextExperiment ? projVectorX != 0 : projVectorY == 0);
        if (finerGrid)
            return roundPhysicalDistance(distance * 16, compensation * 16) / 16;
        return roundPhysicalDistance(distance, compensation);
    }

    int effectiveMinimumDistance() const @safe pure nothrow @nogc
    {
        return naturalGrid && projVectorY == 0 ? minimumDistance / 2 : minimumDistance;
    }

    int effectiveCutIn() const @safe pure nothrow @nogc
    {
        return naturalGrid && (refinedTextExperiment ? projVectorX != 0 : projVectorY == 0) ?
            controlValueCutIn / 16 : controlValueCutIn;
    }

    private long roundPhysicalDistance(long distance, long compensation) const @safe pure nothrow @nogc
    {
        switch (roundState)
        {
            case 0: return roundToHalfGrid(distance, compensation);
            case 1: return roundToGrid(distance, compensation);
            case 2: return roundToDoubleGrid(distance, compensation);
            case 3: return roundDownToGrid(distance, compensation);
            case 4: return roundUpToGrid(distance, compensation);
            case 5: return roundNone(distance, compensation);
            case 6: return roundSuperGrid(distance, compensation, period, phase, threshold);
            case 7: return roundSuperGrid(distance, compensation, period, phase, threshold);
            default: return roundToGrid(distance, compensation);
        }
    }

    /// Move one point by `distance` (F26Dot6) along the freedom vector.
    void movePoint(ref Zone zone, int point, long distance)
    {
        requirePoint(zone, point);
        if (freeVectorX != 0)
        {
            zone.points[point].curX += mulFix(distance, moveX);
            zone.points[point].touchX = true;
        }
        if (freeVectorY != 0)
        {
            zone.points[point].curY += mulFix(distance, moveY);
            zone.points[point].touchY = true;
        }
    }

    /// Glyph and twilight zones are allocated from the outline and maxp limits.
    /// A bad operand must abort, not invent extra glyph points or allocate from
    /// a signed distance accidentally interpreted as an index.
    void ensurePoint(ref Zone zone, int point)
    {
        requirePoint(zone, point);
    }

    void requirePoint(ref Zone zone, int point)
    {
        if (point < 0 || cast(size_t) point >= zone.points.length)
            throw new HintAbort("Reference point outside its zone");
    }

    /// Natural rendering suppresses legacy delta dents, unless the font opts
    /// into native instruction behavior with INSTCTRL selector 3.
    bool allowDelta(ref Zone zone, int point)
    {
        if (!naturalGrid || !glyphProgram || (instructControl & 4) != 0)
            return true;
        return freeVectorX == 0 && freeVectorY != 0 &&
            (composite || zone.points[point].touchY);
    }

    private bool functionStarts(int number, const(ubyte)[] signature)
    {
        if (number < 0 || number >= fdefs.length || !fdefs[number].active) return false;
        const def = fdefs[number];
        if (def.start > def.end || def.end > def.body.length ||
            signature.length > def.end - def.start) return false;
        return def.body[def.start .. def.start + signature.length] == signature;
    }

    long readStore(int location)
    {
        // Microsoft's documented TypeMan VacuFormRound compatibility: after
        // IUP on both axes, storage 8 bypasses this exact legacy function.
        // INSTCTRL selector 3 retains the font's native instruction behavior.
        if (nativeTextExperiment && naturalGrid && glyphProgram &&
            (instructControl & 4) == 0 && location == 8 && iupAxes == 3 &&
            functionStarts(0, [0x45, 0x23, 0x46, 0x60, 0x20, 0xB0, 38]))
            return 0;
        return location >= 0 && cast(size_t) location < storage.length ? storage[location] : 0;
    }

    ref Zone zone0Ref()
    {
        return zoneSelect0 == 0 ? twilight : zone0;
    }

    ref Zone zone1Ref()
    {
        return zoneSelect1 == 0 ? twilight : zone1;
    }

    ref Zone zone2Ref()
    {
        return zoneSelect2 == 0 ? twilight : zone2;
    }

    void mdrp(int opcode)
    {
        const point = cast(int) pop();
        auto zone = zone1Ref();
        ensurePoint(zone, point);
        // Form axis distances before rounding either original endpoint. At
        // 17px, e.g. 147..1008 design units, that early rounding crosses a
        // natural-grid half-step and moves the entire stroke to the right.
        const orgDist = refinedTextExperiment && naturalGrid && (projVectorX == 0 || projVectorY == 0) && zoneSelect0 == 1 && zoneSelect1 == 1 ?
            roundedMulDiv(interpolationOriginalDistance(zone.points[point],zone0Ref().points[rp0],false),1,unitsPerEm) :
            dualProject2(zone.points[point].orgX,zone.points[point].orgY,zone0Ref().points[rp0].orgX,zone0Ref().points[rp0].orgY);

        long distance = orgDist;
        if (singleWidthCutIn > 0 &&
            orgDist < singleWidthValue + singleWidthCutIn &&
            orgDist > singleWidthValue - singleWidthCutIn)
        {
            distance = orgDist >= 0 ? singleWidthValue : -singleWidthValue;
        }

        if ((opcode & 4) != 0)
            distance = roundDistance(distance, 0);
        else
            distance = roundNone(distance, 0);

        if ((opcode & 8) != 0)
        {
            if (orgDist >= 0) { if (distance < effectiveMinimumDistance()) distance = effectiveMinimumDistance(); }
            else { if (distance > -effectiveMinimumDistance()) distance = -effectiveMinimumDistance(); }
        }

        const curDist = project(zone.points[point].curX, zone.points[point].curY) -
            project(zone0Ref().points[rp0].curX, zone0Ref().points[rp0].curY);
        movePoint(zone1Ref(), point, distance - curDist);

        rp1 = rp0;
        rp2 = point;
        if ((opcode & 16) != 0) rp0 = point;
    }

    void mirp(int opcode)
    {
        const cvtEntry = cast(int) pop() + 1;
        const point = cast(int) pop();
        auto zone = zone1Ref();
        ensurePoint(zone, point);
        long cvtDist = cvtEntry > 0 && cast(size_t) cvtEntry - 1 < cvt.length ? cvt[cvtEntry - 1] : 0;

        long delta = cvtDist - singleWidthValue;
        if (delta < 0) delta = -delta;
        if (delta < singleWidthCutIn)
            cvtDist = cvtDist >= 0 ? singleWidthValue : -singleWidthValue;

        if (zoneSelect1 == 0)
        {
            zone.points[point].orgX = zone0Ref().points[rp0].orgX + mulFix(cvtDist, freeVectorX);
            zone.points[point].orgY = zone0Ref().points[rp0].orgY + mulFix(cvtDist, freeVectorY);
            zone.points[point].curX = zone.points[point].orgX;
            zone.points[point].curY = zone.points[point].orgY;
        }

        const orgDist = dualProject2(zone.points[point].orgX, zone.points[point].orgY,
            zone0Ref().points[rp0].orgX, zone0Ref().points[rp0].orgY);
        const curDist = project(zone.points[point].curX, zone.points[point].curY) -
            project(zone0Ref().points[rp0].curX, zone0Ref().points[rp0].curY);

        if (autoFlip && (orgDist ^ cvtDist) < 0)
            cvtDist = -cvtDist;

        // Native horizontal cut-in also rejects a mismatched CVT distance in
        // unrounded MIRP. Keeping it only in the rounded branch distorts stems
        // in, for example, Consolas numerals. Confine this to refined D until
        // owner review; y distances and INSTCTRL native opt-outs stay intact.
        if (((opcode & 4) != 0 ||
             (refinedTextExperiment && naturalGrid && glyphProgram &&
              projVectorY == 0 && (instructControl & 4) == 0)) &&
            zoneSelect0 == zoneSelect1)
        {
            delta = cvtDist - orgDist;
            if (delta < 0) delta = -delta;
            if (delta > effectiveCutIn()) cvtDist = orgDist;
        }
        long distance = (opcode & 4) != 0 ? roundDistance(cvtDist, 0) : roundNone(cvtDist, 0);

        if ((opcode & 8) != 0)
        {
            if (orgDist >= 0) { if (distance < effectiveMinimumDistance()) distance = effectiveMinimumDistance(); }
            else { if (distance > -effectiveMinimumDistance()) distance = -effectiveMinimumDistance(); }
        }

        movePoint(zone1Ref(), point, distance - curDist);

        rp1 = rp0;
        rp2 = point;
        if ((opcode & 16) != 0) rp0 = point;
    }

    // Do not quantize outline endpoints before forming the interpolation ratio.
    // The precise representation also preserves rounded phantom coordinates.
    long interpolationOriginalDistance(ref const Pt point, ref const Pt reference, bool twilight)
    {
        if (twilight)
            return dualProject2(point.orgX, point.orgY, reference.orgX, reference.orgY);
        if (refinedTextExperiment)
        {
            const product = (point.ipOriginalX - reference.ipOriginalX) * dualVectorX +
                (point.ipOriginalY - reference.ipOriginalY) * dualVectorY;
            return (product + 0x2000 + (product >> 63)) >> 14;
        }
        return dualProject2(point.orusX, point.orusY, reference.orusX, reference.orusY);
    }

    void deltaP(int opcode)
    {
        long nump = cast(int) pop();
        if (nump < 0 || nump > cast(int) (stack.length / 2))
            throw new HintAbort("Invalid delta argument count");
        int P = pixelSize - deltaBase;
        switch (opcode)
        {
            case 0x5D: break;
            case 0x71: P -= 16; break;
            case 0x72: P -= 32; break;
            default: break;
        }
        const activeSize = (P & ~0xF) == 0;
        P <<= 4;
        const F = 1L << (6 - deltaShift);
        while (nump-- > 0)
        {
            const point = cast(int) pop();
            const arg = cast(int) pop();
            if (activeSize && (arg & 0xF0) == P && point >= 0 && point < zone0Ref().points.length)
            {
                long b = (arg & 0xF) - 8;
                if (b >= 0) b++;
                b = cast(int) (b * F);
                if (allowDelta(zone0Ref(), point))
                    movePoint(zone0Ref(), point, b);
            }
        }
    }

    void deltaC(int opcode)
    {
        long nump = cast(int) pop();
        if (nump < 0 || nump > cast(int) (stack.length / 2))
            throw new HintAbort("Invalid delta argument count");
        int P = pixelSize - deltaBase;
        switch (opcode)
        {
            case 0x73: break;
            case 0x74: P -= 16; break;
            case 0x75: P -= 32; break;
            default: break;
        }
        const activeSize = (P & ~0xF) == 0;
        P <<= 4;
        const F = 1L << (6 - deltaShift);
        while (nump-- > 0)
        {
            const index = cast(int) pop();
            const arg = cast(int) pop();
            if (activeSize && (arg & 0xF0) == P && index >= 0 && cast(size_t) index < cvt.length)
            {
                long b = (arg & 0xF) - 8;
                if (b >= 0) b++;
                b = cast(int) (b * F);
                cvt[index] += b;
            }
        }
    }
}

private int maxInt(int a, int b) @safe pure nothrow @nogc { return a > b ? a : b; }

/**
 * The hinting engine. Owns font table access and per-size font/CVT programs.
 */
final class TrueTypeHinter
{
    private const(ubyte)[] _data;
    private size_t _faceOffset;
    private long[] _cvt;
    private long[] _storage;
    private FuncDef[256] _fdefs;
    private FuncDef[256] _idefs;
    private int _preparedForUnits;
    private int _preparedForSize;
    private Context _preparedState;
    private bool _naturalGrid;
    private bool _nativeTextExperiment;
    private bool _refinedTextExperiment;
    private bool _naturalSymmetric = true;
    private bool _naturalGridFit = true;

    this(const(ubyte)[] data, size_t faceOffset = 0, bool naturalGrid = false,
        bool nativeTextExperiment = false, bool refinedTextExperiment = false)
    {
        _data = data;
        _faceOffset = faceOffset;
        _naturalGrid = naturalGrid;
        _nativeTextExperiment = nativeTextExperiment;
        _refinedTextExperiment = refinedTextExperiment;
    }

    HintedGlyph hint(HintInput input)
    {
        ++_hintingCounters.attempts;
        prepare(input.unitsPerEm, input.pixelSize, input.fpgm, input.prep);

        // CVT and storage are scaler state after fpgm/prep, not mutable state
        // shared between glyph programs. A glyph instruction may write either
        // array, so give every glyph a private working copy; otherwise a
        // preceding glyph can change the next glyph's rounding decisions and
        // make hinting order-dependent.
        auto ctx = new Context(this, _cvt.dup, _storage.dup,
            input.unitsPerEm, input.pixelSize, true);
        // Size-program graphics state survives into glyph programs. Vector,
        // reference-point, zone-pointer and loop fields start at their defaults.
        if (_preparedState !is null && (_preparedState.instructControl & 2) == 0)
        {
            ctx.roundState = _preparedState.roundState;
            ctx.minimumDistance = _preparedState.minimumDistance;
            ctx.controlValueCutIn = _preparedState.controlValueCutIn;
            ctx.singleWidthCutIn = _preparedState.singleWidthCutIn;
            ctx.singleWidthValue = _preparedState.singleWidthValue;
            ctx.deltaBase = _preparedState.deltaBase;
            ctx.deltaShift = _preparedState.deltaShift;
            ctx.autoFlip = _preparedState.autoFlip;
            ctx.instructControl = _preparedState.instructControl;
            ctx.scanControl = _preparedState.scanControl;
            ctx.scanType = _preparedState.scanType;
            ctx.period = _preparedState.period;
            ctx.phase = _preparedState.phase;
            ctx.threshold = _preparedState.threshold;
        }
        if (_preparedState !is null)
            ctx.instructControl = _preparedState.instructControl;
        ctx.composite = input.composite;
        ctx.normalizedAxes = input.normalizedAxes.dup;

        // Build the glyph zone.
        const n = input.xs.length;
        ctx.zone0.points.length = n + 4;
        // ZP0/ZP1/ZP2 address one glyph zone, not three independent copies.
        ctx.zone1.points = ctx.zone0.points;
        ctx.zone2.points = ctx.zone0.points;
        ctx.zone0.contours = input.contours.dup;
        ctx.zone1.contours = ctx.zone0.contours;
        ctx.zone2.contours = ctx.zone0.contours;

        int xMin = int.max, yMax = int.min;
        foreach (i; 0 .. n)
        {
            const x = ctx.scaleDesign(input.xs[i]);
            const y = ctx.scaleDesign(input.ys[i]);
            ctx.zone0.points[i] = Pt(x, y, x, y, x, y, false, false, input.onCurve[i], cast(long) input.xs[i] * input.pixelSize * 64, cast(long) input.ys[i] * input.pixelSize * 64);
            if (input.xs[i] < xMin) xMin = input.xs[i];
            if (input.ys[i] > yMax) yMax = input.ys[i];
        }
        if (n == 0) { xMin = 0; yMax = 0; }

        int pp1x = cast(int) ctx.scaleDesign(xMin - input.lsb);
        int pp2x = cast(int) ctx.scaleDesign(xMin - input.lsb + input.advance);
        int pp3y = cast(int) ctx.scaleDesign(yMax + input.tsb);
        int pp4y = cast(int) ctx.scaleDesign(yMax + input.tsb - input.vadvance);
        pp1x = (pp1x + 32) & ~63;
        pp2x = (pp2x + 32) & ~63;
        pp3y = (pp3y + 32) & ~63;
        pp4y = (pp4y + 32) & ~63;

        Pt phantom1 = Pt(pp1x, 0, pp1x, 0, pp1x, 0, false, false, true, cast(long) pp1x * input.unitsPerEm, 0);
        Pt phantom2 = Pt(pp2x, 0, pp2x, 0, pp2x, 0, false, false, true, cast(long) pp2x * input.unitsPerEm, 0);
        Pt phantom3 = Pt(0, pp3y, 0, pp3y, 0, pp3y, false, false, true, 0, cast(long) pp3y * input.unitsPerEm);
        Pt phantom4 = Pt(0, pp4y, 0, pp4y, 0, pp4y, false, false, true, 0, cast(long) pp4y * input.unitsPerEm);
        ctx.zone0.points[n] = phantom1;
        ctx.zone0.points[n + 1] = phantom2;
        ctx.zone0.points[n + 2] = phantom3;
        ctx.zone0.points[n + 3] = phantom4;

        // Twilight zone: reserve maxTwilightPoints + 4 (from maxp) so the
        // fpgm/prep/glyph programs can reference twilight points by index.
        int twilightCount = 4;
        const maxp = tableData(tag!"maxp");
        if (maxp !is null && maxp.length >= 18)
            twilightCount += be16(maxp, 16); // maxTwilightPoints
        ctx.twilight.points.length = twilightCount;
        foreach (ref pt; ctx.twilight.points[])
            pt = Pt(0, 0, 0, 0, 0, 0, false, false, true);

        // At one physical pixel the native reference skips glyph instructions,
        // while retaining the initial scaled point grid. Prep still runs.
        if (input.instructions.length > 0 && (!_naturalGrid || !_refinedTextExperiment || input.pixelSize > 1) &&
            (ctx.instructControl & 1) == 0 &&
            (!_naturalGrid || _naturalGridFit))
        {
            ctx.glyphProgram = true;
            runProgram(ctx, input.instructions);
        }

        HintedGlyph result;
        result.xs.length = n;
        result.ys.length = n;
        result.xs26Dot6.length = n;
        result.ys26Dot6.length = n;
        result.onCurve.length = n;
        result.contours = input.contours.dup;
        result.xMin = int.max; result.xMax = int.min;
        result.yMin = int.max; result.yMax = int.min;
        foreach (i; 0 .. n)
        {
            result.xs26Dot6[i] = ctx.zone2.points[i].curX;
            result.ys26Dot6[i] = ctx.zone2.points[i].curY;
            result.xs[i] = cast(int) (ctx.zone2.points[i].curX >> 6);
            result.ys[i] = cast(int) (ctx.zone2.points[i].curY >> 6);
            // FLIPPT/FLIPRGON/FLIPRGOFF redefine the curve without moving a
            // point. Returning the input flags discards those instructions.
            result.onCurve[i] = _refinedTextExperiment ? ctx.zone2.points[i].onCurve : input.onCurve[i];
            if (result.xs[i] < result.xMin) result.xMin = result.xs[i];
            if (result.xs[i] > result.xMax) result.xMax = result.xs[i];
            if (result.ys[i] < result.yMin) result.yMin = result.ys[i];
            if (result.ys[i] > result.yMax) result.yMax = result.ys[i];
        }
        result.lsb = cast(int) (ctx.zone2.points[n].curX >> 6);
        result.originX26Dot6 = ctx.zone2.points[n].curX;
        result.advance = cast(int) ((ctx.zone2.points[n + 1].curX - ctx.zone2.points[n].curX) >> 6);
        result.tsb = cast(int) (ctx.zone2.points[n + 2].curY >> 6);
        result.vadvance = cast(int) ((ctx.zone2.points[n + 3].curY - ctx.zone2.points[n + 2].curY) >> 6);
        ++_hintingCounters.successes;
        return result;
    }

    // ------------------------------------------------------------------
    // Size preparation: scale CVT, run font program then CVT program.
    // ------------------------------------------------------------------

    private void prepare(int unitsPerEm, int pixelSize, const(ubyte)[] fpgm, const(ubyte)[] prep)
    {
        if (_preparedForUnits == unitsPerEm && _preparedForSize == pixelSize)
            return;

        if (_naturalGrid)
        {
            const flags = naturalGaspFlags(tableData(tag!"gasp"), pixelSize);
            _naturalSymmetric = (flags & 8) != 0;
            _naturalGridFit = (flags & 4) != 0;
        }

        const cvtTable = tableData(tag!"cvt ");
        const cvtCount = cvtTable.length / 2;
        _cvt.length = cvtCount;
        foreach (i; 0 .. cvtCount)
            _cvt[i] = scaleDesignUnits(beS16(cvtTable, i * 2), pixelSize, unitsPerEm);

        const maxp = tableData(tag!"maxp");
        int storageSize;
        if (maxp.length >= 20)
            storageSize = be16(maxp, 18);
        _storage.length = storageSize;
        _storage[] = 0;

        auto ctx = new Context(this, _cvt, _storage, unitsPerEm, pixelSize);
        ctx.fdefs[] = _fdefs[];
        ctx.idefs[] = _idefs[];

        // During fpgm/prep there are no glyph points; route all zones to the
        // reserved twilight array so point accesses are in bounds.
        int twilightCount = 4;
        if (maxp.length >= 18)
            twilightCount += be16(maxp, 16); // maxTwilightPoints
        ctx.twilight.points.length = twilightCount;
        foreach (ref pt; ctx.twilight.points[])
            pt = Pt(0, 0, 0, 0, 0, 0, false, false, true);
        ctx.zone0.points.length = twilightCount;
        ctx.zone1.points.length = twilightCount;
        ctx.zone2.points.length = twilightCount;
        ctx.zone0.points[] = ctx.twilight.points[];
        ctx.zone1.points[] = ctx.twilight.points[];
        ctx.zone2.points[] = ctx.twilight.points[];
        ctx.zoneSelect0 = 0;
        ctx.zoneSelect1 = 0;
        ctx.zoneSelect2 = 0;

        if (fpgm.length > 0)
            runProgram(ctx, fpgm);
        if (prep.length > 0)
            runProgram(ctx, prep);

        _fdefs[] = ctx.fdefs[];
        _idefs[] = ctx.idefs[];
        _preparedState = ctx;
        _preparedForUnits = unitsPerEm;
        _preparedForSize = pixelSize;
    }

    private const(ubyte)[] tableData(uint tableTag)
    {
        if (_data.length < 12) return null;
        const count = be16(_data, _faceOffset + 4);
        size_t cursor = _faceOffset + 12;
        foreach (_; 0 .. count)
        {
            if (cursor + 16 > _data.length) break;
            const name = be32(_data, cursor);
            if (name == tableTag)
            {
                const offset = cast(size_t) be32(_data, cursor + 8);
                const length = cast(size_t) be32(_data, cursor + 12);
                if (offset + length <= _data.length)
                    return _data[offset .. offset + length];
                return null;
            }
            cursor += 16;
        }
        return null;
    }

    // ------------------------------------------------------------------
    // Program execution.
    // ------------------------------------------------------------------

    private void runProgram(Context ctx, const(ubyte)[] code)
    {
        ctx.code = code;
        ctx.codeSize = code.length;
        ctx.ip = 0;
        ctx.stack.length = 0;
        ctx.callStack.length = 0;

        const maxSteps = 10000000;
        int steps;
        while (ctx.ip < ctx.codeSize)
        {
            if (++steps > maxSteps)
                throw new HintAbort("Hinting instruction limit exceeded");
            const opcode = ctx.code[ctx.ip];
            ctx.ip++;
            version (AuroraHintTrace)
            {
                import std.stdio : stderr;
                stderr.writefln("ip=%s op=%02X stack=%s zones=%s,%s,%s rp=%s,%s,%s",
                    ctx.ip - 1, opcode, ctx.stack.length > 8 ? ctx.stack[$ - 8 .. $] : ctx.stack,
                    ctx.zoneSelect0, ctx.zoneSelect1,
                    ctx.zoneSelect2, ctx.rp0, ctx.rp1, ctx.rp2);
            }

            switch (opcode)
            {
                case 0x2C: // FDEF
                {
                    const f = cast(int) ctx.pop();
                    if (f < 0 || f >= ctx.fdefs.length)
                        throw new HintAbort("FDEF index out of range");
                    if (ctx.fdefs.ptr is _fdefs.ptr) ctx.fdefs = ctx.fdefs.dup;
                    ctx.fdefs[f].active = true;
                    ctx.fdefs[f].body = ctx.code;
                    ctx.fdefs[f].start = ctx.ip;
                    // `end` is exclusive and must include ENDF so a CALL
                    // executes the return opcode. The program scanner itself
                    // then resumes after ENDF.
                    ctx.fdefs[f].end = skipToEndf(ctx.code, ctx.ip) + 1;
                    ctx.ip = ctx.fdefs[f].end;
                    continue;
                }
                case 0x89: // IDEF
                {
                    const op = cast(int) ctx.pop();
                    if (op < 0 || op >= ctx.idefs.length)
                        throw new HintAbort("IDEF index out of range");
                    if (ctx.idefs.ptr is _idefs.ptr) ctx.idefs = ctx.idefs.dup;
                    ctx.idefs[op].active = true;
                    ctx.idefs[op].body = ctx.code;
                    ctx.idefs[op].start = ctx.ip;
                    ctx.idefs[op].end = skipToEndf(ctx.code, ctx.ip) + 1;
                    ctx.ip = ctx.idefs[op].end;
                    continue;
                }
                case 0x2B: // CALL
                {
                    const f = cast(int) ctx.pop();
                    if (f < 0 || f >= ctx.fdefs.length || !ctx.fdefs[f].active)
                        throw new HintAbort(format("CALL to undefined function %s at byte %s", f, ctx.ip - 1));
                    ctx.callStack ~= CallRec(ctx.ip, ctx.code, ctx.codeSize, 1, ctx.fdefs[f]);
                    ctx.code = ctx.fdefs[f].body;
                    ctx.codeSize = ctx.fdefs[f].end;
                    ctx.ip = ctx.fdefs[f].start;
                    continue;
                }
                case 0x2A: // LOOPCALL
                {
                    const f = cast(int) ctx.pop();
                    const count = cast(int) ctx.pop();
                    if (f < 0 || f >= ctx.fdefs.length || !ctx.fdefs[f].active)
                        throw new HintAbort("LOOPCALL to undefined function");
                    if (count > 0)
                    {
                        ctx.callStack ~= CallRec(ctx.ip, ctx.code, ctx.codeSize, count, ctx.fdefs[f]);
                        ctx.code = ctx.fdefs[f].body;
                        ctx.codeSize = ctx.fdefs[f].end;
                        ctx.ip = ctx.fdefs[f].start;
                    }
                    continue;
                }
                case 0x2D: // ENDF
                {
                    if (ctx.callStack.length == 0)
                        throw new HintAbort("ENDF outside a function");
                    auto rec = ctx.callStack[$ - 1];
                    rec.count--;
                    if (rec.count > 0)
                    {
                        ctx.callStack[$ - 1] = rec;
                        ctx.ip = rec.def.start;
                        ctx.code = rec.def.body;
                        ctx.codeSize = rec.def.end;
                        continue;
                    }
                    ctx.callStack.length = ctx.callStack.length - 1;
                    ctx.ip = rec.returnIP;
                    ctx.code = rec.returnCode;
                    ctx.codeSize = rec.returnSize;
                    continue;
                }
                case 0x40: // NPUSHB
                    if (ctx.ip >= ctx.codeSize) throw new HintAbort("Truncated NPUSHB");
                    { const count = ctx.code[ctx.ip++];
                      foreach (_; 0 .. count) { if (ctx.ip >= ctx.codeSize) throw new HintAbort("Truncated NPUSHB"); ctx.push(ctx.code[ctx.ip++]); } }
                    continue;
                case 0x41: // NPUSHW
                    if (ctx.ip >= ctx.codeSize) throw new HintAbort("Truncated NPUSHW");
                    { const count = ctx.code[ctx.ip++];
                      foreach (_; 0 .. count)
                      {
                          if (ctx.ip + 2 > ctx.codeSize) throw new HintAbort("Truncated NPUSHW");
                          const hi = ctx.code[ctx.ip++];
                          const lo = ctx.code[ctx.ip++];
                          ctx.push(cast(short) ((hi << 8) | lo));
                      } }
                    continue;
                case 0xB0: case 0xB1: case 0xB2: case 0xB3:
                case 0xB4: case 0xB5: case 0xB6: case 0xB7:
                {
                    const count = (opcode - 0xB0) + 1;
                    foreach (_; 0 .. count)
                    {
                        if (ctx.ip >= ctx.codeSize) throw new HintAbort("Truncated PUSHB");
                        ctx.push(ctx.code[ctx.ip++]);
                    }
                    continue;
                }
                case 0xB8: case 0xB9: case 0xBA: case 0xBB:
                case 0xBC: case 0xBD: case 0xBE: case 0xBF:
                {
                    const count = (opcode - 0xB8) + 1;
                    foreach (_; 0 .. count)
                    {
                        if (ctx.ip + 2 > ctx.codeSize) throw new HintAbort("Truncated PUSHW");
                        const hi = ctx.code[ctx.ip++];
                        const lo = ctx.code[ctx.ip++];
                        ctx.push(cast(short) ((hi << 8) | lo));
                    }
                    continue;
                }
                case 0x58: // IF
                {
                    const condition = ctx.pop();
                    if (condition == 0)
                        ctx.ip = skipToElseOrEndIf(ctx.code, ctx.ip) + 1;
                    continue;
                }
                case 0x1B: // ELSE
                    ctx.ip = skipToEndIf(ctx.code, ctx.ip);
                    continue;
                case 0x59: // EIF
                    continue;
                case 0x1C: // JMPR
                {
                    const offset = cast(int) ctx.pop();
                    ctx.jumpRelative(offset);
                    continue;
                }
                case 0x78: // JROT
                {
                    const condition = ctx.pop();
                    const offset = cast(int) ctx.pop();
                    if (condition != 0)
                        ctx.jumpRelative(offset);
                    continue;
                }
                case 0x79: // JROF
                {
                    const condition = ctx.pop();
                    const offset = cast(int) ctx.pop();
                    if (condition == 0)
                        ctx.jumpRelative(offset);
                    continue;
                }
                default:
                    executeOpcode(ctx, opcode);
                    continue;
            }
        }
    }

    private void executeOpcode(Context ctx, int opcode)
    {
        switch (opcode)
        {
            case 0x00: case 0x01: ctx.setVectors(opcode & 1); return;
            case 0x02: case 0x03: ctx.setProjection(opcode & 1); return;
            case 0x04: case 0x05: ctx.setFreedom(opcode & 1); return;
            case 0x06: case 0x07: case 0x08: case 0x09:
            {
                // SPVTL/SFVTL follow the line after preceding hint movements.
                // Original coordinates are used only by the separate dual vector.
                const p1 = cast(int) ctx.pop();
                const p2 = cast(int) ctx.pop();
                const p1x = (ctx.refinedTextExperiment ? ctx.zone2Ref().points[p1].curX : ctx.zone2Ref().points[p1].orgX);
                const p1y = (ctx.refinedTextExperiment ? ctx.zone2Ref().points[p1].curY : ctx.zone2Ref().points[p1].orgY);
                const p2x = (ctx.refinedTextExperiment ? ctx.zone1Ref().points[p2].curX : ctx.zone1Ref().points[p2].orgX);
                const p2y = (ctx.refinedTextExperiment ? ctx.zone1Ref().points[p2].curY : ctx.zone1Ref().points[p2].orgY);
                const dx = cast(double) p2x - p1x;
                const dy = cast(double) p2y - p1y;
                const length = sqrt(dx * dx + dy * dy);
                if (length < 1e-6) return;
                int ux = cast(int) (dx * 0x4000 / length);
                int uy = cast(int) (dy * 0x4000 / length);
                const perpendicular = (opcode & 1) != 0;
                if (perpendicular) { const ox = ux; const oy = uy; ux = -oy; uy = ox; }
                if (opcode <= 0x07) ctx.setProjectionVector(ux, uy);
                else ctx.setFreedomVector(ux, uy);
                return;
            }
            case 0x0A: { const y = cast(int) ctx.pop(); const x = cast(int) ctx.pop(); ctx.setProjectionVector(x, y); return; }
            case 0x0B: { const y = cast(int) ctx.pop(); const x = cast(int) ctx.pop(); ctx.setFreedomVector(x, y); return; }
            case 0x0C: ctx.push(ctx.projVectorX); ctx.push(ctx.projVectorY); return;
            case 0x0D: ctx.push(ctx.freeVectorX); ctx.push(ctx.freeVectorY); return;
            case 0x0E: ctx.setFreedomVector(ctx.projVectorX, ctx.projVectorY); return;
            case 0x86: case 0x87:
            {
                const p1 = cast(int) ctx.pop();
                const p2 = cast(int) ctx.pop();
                const p1x = ctx.zone2Ref().points[p1].orusX;
                const p1y = ctx.zone2Ref().points[p1].orusY;
                const p2x = ctx.zone1Ref().points[p2].orusX;
                const p2y = ctx.zone1Ref().points[p2].orusY;
                const dx = cast(double) p2x - p1x;
                const dy = cast(double) p2y - p1y;
                const length = sqrt(dx * dx + dy * dy);
                if (length < 1e-6) return;
                int ux = cast(int) (dx * 0x4000 / length);
                int uy = cast(int) (dy * 0x4000 / length);
                const perpendicular = (opcode & 1) != 0;
                if (perpendicular) { const ox = ux; const oy = uy; ux = -oy; uy = ox; }
                if (ctx.refinedTextExperiment)
                {
                    // Projection follows the moved line; dual projection retains
                    // the original line for measuring uninstructed distances.
                    const currentX = ctx.zone1Ref().points[p2].curX - ctx.zone2Ref().points[p1].curX;
                    const currentY = ctx.zone1Ref().points[p2].curY - ctx.zone2Ref().points[p1].curY;
                    ctx.setProjectionVector(cast(int) (perpendicular ? -currentY : currentX),
                        cast(int) (perpendicular ? currentX : currentY));
                    ctx.dualVectorX = ux; ctx.dualVectorY = uy;
                }
                else
                {
                    ctx.dualVectorX = ux; ctx.dualVectorY = uy;
                    ctx.setProjectionVector(ux, uy);
                }
                return;
            }
            case 0x10: ctx.rp0 = cast(int) ctx.pop(); return;
            case 0x11: ctx.rp1 = cast(int) ctx.pop(); return;
            case 0x12: ctx.rp2 = cast(int) ctx.pop(); return;
            case 0x13: ctx.zoneSelect0 = cast(int) ctx.pop(); return;
            case 0x14: ctx.zoneSelect1 = cast(int) ctx.pop(); return;
            case 0x15: ctx.zoneSelect2 = cast(int) ctx.pop(); return;
            case 0x16: { const z = cast(int) ctx.pop(); ctx.zoneSelect0 = z; ctx.zoneSelect1 = z; ctx.zoneSelect2 = z; return; }
            case 0x18: ctx.roundState = 1; ctx.roundState = 1; return;
            case 0x19: ctx.roundState = 0; ctx.roundState = 0; return;
            case 0x3D: ctx.roundState = 2; ctx.roundState = 2; return;
            case 0x7D: ctx.roundState = 3; ctx.roundState = 3; return;
            case 0x7C: ctx.roundState = 4; ctx.roundState = 4; return;
            case 0x7A: ctx.roundState = 5; ctx.roundState = 5; return;
            case 0x76: case 0x77: { const selector = cast(int) ctx.pop() & 0xFF; ctx.setSuperRound(selector, opcode == 0x77); return; }
            case 0x1A: ctx.minimumDistance = cast(int) ctx.pop(); return;
            case 0x1D: ctx.controlValueCutIn = cast(int) ctx.pop(); return;
            case 0x1E: ctx.singleWidthCutIn = cast(int) ctx.pop(); return;
            case 0x1F: ctx.singleWidthValue = cast(int) ctx.scaleDesign(ctx.pop()); return;
            case 0x5E: ctx.deltaBase = cast(int) ctx.pop(); return;
            case 0x5F: ctx.deltaShift = cast(int) ctx.pop(); return;
            case 0x4D: ctx.autoFlip = true; return;
            case 0x4E: ctx.autoFlip = false; return;
            case 0x85: ctx.scanControl = ctx.pop(); return;
            case 0x8D: ctx.scanType = cast(int) ctx.pop(); return;
            case 0x8E:
            {
                const selector = cast(int) ctx.pop();
                const value = cast(int) ctx.pop();
                if (selector >= 1 && selector <= 3)
                {
                    const mask = 1 << (selector - 1);
                    if (value != 0 && value != mask)
                        throw new HintAbort("Invalid INSTCTRL value");
                    // Flags 1/2 are prep-only; flag 3 can change per glyph.
                    if (selector == 3 || !ctx.glyphProgram)
                        ctx.instructControl = (ctx.instructControl & ~mask) | value;
                }
                return;
            }
            case 0x17: ctx.loop = cast(int) ctx.pop(); if (ctx.loop < 0) ctx.loop = 0; return;
            case 0x42: { const val = ctx.pop(); const loc = cast(int) ctx.pop(); if (loc >= 0 && cast(size_t) loc < ctx.storage.length) ctx.storage[loc] = val; return; }
            case 0x43: { const loc = cast(int) ctx.pop(); ctx.push(ctx.readStore(loc)); return; }
            case 0x44: { const val = ctx.pop(); const loc = cast(int) ctx.pop(); if (loc >= 0 && cast(size_t) loc < ctx.cvt.length) ctx.cvt[loc] = val; return; }
            case 0x70: { const val = ctx.pop(); const loc = cast(int) ctx.pop(); if (loc >= 0 && cast(size_t) loc < ctx.cvt.length) ctx.cvt[loc] = ctx.scaleDesign(val); return; }
            case 0x45: { const loc = cast(int) ctx.pop(); ctx.push(loc >= 0 && cast(size_t) loc < ctx.cvt.length ? ctx.cvt[loc] : 0); return; }
            case 0x4B: ctx.push(ctx.pixelSize); return;
            case 0x4C: ctx.push(ctx.pixelSize * 64); return;
            case 0x20: { const e = ctx.pop(); ctx.push(e); ctx.push(e); return; }
            case 0x21: ctx.pop(); return;
            case 0x22: ctx.stack.length = 0; return;
            case 0x23: { const e1 = ctx.pop(); const e2 = ctx.pop(); ctx.push(e1); ctx.push(e2); return; }
            case 0x24: ctx.push(ctx.stack.length); return;
            case 0x25: { const k = cast(int) ctx.pop(); if (k > 0 && cast(size_t) k <= ctx.stack.length) ctx.push(ctx.stack[ctx.stack.length - cast(size_t) k]); return; }
            case 0x26:
            {
                const k = cast(int) ctx.pop();
                if (k > 0 && cast(size_t) k <= ctx.stack.length)
                {
                    const index = ctx.stack.length - cast(size_t) k;
                    const value = ctx.stack[index];
                    // D rejects overlapping slice assignment. MINDEX rotates
                    // an existing stack range, so move the elements in order.
                    foreach (i; index .. ctx.stack.length - 1)
                        ctx.stack[i] = ctx.stack[i + 1];
                    ctx.stack[$ - 1] = value;
                }
                return;
            }
            case 0x8A: { if (ctx.stack.length >= 3) { const a = ctx.pop(); const b = ctx.pop(); const c = ctx.pop(); ctx.push(b); ctx.push(a); ctx.push(c); } return; }
            case 0x50: { const e2 = ctx.pop(); const e1 = ctx.pop(); ctx.push(e1 < e2 ? 1 : 0); return; }
            case 0x51: { const e2 = ctx.pop(); const e1 = ctx.pop(); ctx.push(e1 <= e2 ? 1 : 0); return; }
            case 0x52: { const e2 = ctx.pop(); const e1 = ctx.pop(); ctx.push(e1 > e2 ? 1 : 0); return; }
            case 0x53: { const e2 = ctx.pop(); const e1 = ctx.pop(); ctx.push(e1 >= e2 ? 1 : 0); return; }
            case 0x54: { const e2 = ctx.pop(); const e1 = ctx.pop(); ctx.push(e1 == e2 ? 1 : 0); return; }
            case 0x55: { const e2 = ctx.pop(); const e1 = ctx.pop(); ctx.push(e1 != e2 ? 1 : 0); return; }
            case 0x56: { const e1 = ctx.pop(); ctx.push((ctx.roundDistance(cast(int) e1, 0) >> 6) & 1); return; }
            case 0x57: { const e1 = ctx.pop(); ctx.push(((ctx.roundDistance(cast(int) e1, 0) >> 6) & 1) == 0 ? 1 : 0); return; }
            case 0x5A: { const e1 = ctx.pop(); const e2 = ctx.pop(); ctx.push((e1 != 0 && e2 != 0) ? 1 : 0); return; }
            case 0x5B: { const e1 = ctx.pop(); const e2 = ctx.pop(); ctx.push((e1 != 0 || e2 != 0) ? 1 : 0); return; }
            case 0x5C: { const e = ctx.pop(); ctx.push(e == 0 ? 1 : 0); return; }
            case 0x60: { const n1 = ctx.pop(); const n2 = ctx.pop(); ctx.push(n1 + n2); return; }
            case 0x61: { const n1 = ctx.pop(); const n2 = ctx.pop(); ctx.push(n2 - n1); return; }
            case 0x62: { const n1 = ctx.pop(); const n2 = ctx.pop(); ctx.push(n1 == 0 ? 0 : n2 * 64 / n1); return; }
            case 0x63: { const n1 = ctx.pop(); const n2 = ctx.pop(); ctx.push(n1 * n2 / 64); return; }
            case 0x64: { const n = ctx.pop(); ctx.push(n < 0 ? -n : n); return; }
            case 0x65: { const n = ctx.pop(); ctx.push(-n); return; }
            case 0x66: { const n = ctx.pop(); ctx.push(n & ~63L); return; }
            case 0x67: { const n = ctx.pop(); ctx.push((n + 63) & ~63L); return; }
            case 0x68: case 0x69: case 0x6A: case 0x6B:
                ctx.push(ctx.roundDistance(cast(int) ctx.pop(), 0)); return;
            case 0x6C: case 0x6D: case 0x6E: case 0x6F:
                return;
            case 0x8B: { const e1 = ctx.pop(); const e2 = ctx.pop(); ctx.push(e1 > e2 ? e1 : e2); return; }
            case 0x8C: { const e1 = ctx.pop(); const e2 = ctx.pop(); ctx.push(e1 < e2 ? e1 : e2); return; }
            case 0x2E: case 0x2F:
            {
                const point = cast(int) ctx.pop();
                auto zone = ctx.zone0Ref();
                ctx.ensurePoint(zone, point);
                int distance;
                if ((opcode & 1) != 0)
                {
                    const curDist = ctx.project(cast(int) zone.points[point].curX,
                        cast(int) zone.points[point].curY);
                    distance = cast(int) (ctx.roundDistance(curDist, 0) - curDist);
                }
                ctx.movePoint(ctx.zone0Ref(), point, distance);
                ctx.rp0 = point;
                ctx.rp1 = point;
                return;
            }
            case 0x3E: case 0x3F:
            {
                const cvtEntry = cast(int) ctx.pop();
                const point = cast(int) ctx.pop();
                auto zone = ctx.zone0Ref();
                ctx.ensurePoint(zone, point);
                long distance = cvtEntry >= 0 && cast(size_t) cvtEntry < ctx.cvt.length ? ctx.cvt[cvtEntry] : 0;
                if (ctx.zoneSelect0 == 0)
                {
                    zone.points[point].orgX = mulFix(cast(int) distance, ctx.freeVectorX);
                    zone.points[point].orgY = mulFix(cast(int) distance, ctx.freeVectorY);
                    zone.points[point].curX = zone.points[point].orgX;
                    zone.points[point].curY = zone.points[point].orgY;
                }
                const orgDist = ctx.project(cast(int) zone.points[point].curX,
                    cast(int) zone.points[point].curY);
                if ((opcode & 1) != 0)
                {
                    long delta = distance - orgDist;
                    if (delta < 0) delta = -delta;
                    if (delta > ctx.effectiveCutIn())
                        distance = orgDist;
                    distance = ctx.roundDistance(cast(int) distance, 0);
                }
                ctx.movePoint(ctx.zone0Ref(), point, cast(int) (distance - orgDist));
                ctx.rp0 = point;
                ctx.rp1 = point;
                return;
            }
            case 0x3C:
            {
                const count = ctx.loop;
                ctx.loop = 1;
                foreach (_; 0 .. count)
                {
                    const point = cast(int) ctx.pop();
                    auto zone = ctx.zone1Ref();
                    const cur = ctx.project(cast(int) zone.points[point].curX,
                        cast(int) zone.points[point].curY);
                    const rpProj = ctx.project(cast(int) ctx.zone0Ref().points[ctx.rp0].curX,
                        cast(int) ctx.zone0Ref().points[ctx.rp0].curY);
                    ctx.movePoint(ctx.zone1Ref(), point, rpProj - cur);
                }
                return;
            }
            case 0x3A: case 0x3B:
            {
                const distance = cast(int) ctx.pop();
                const point = cast(int) ctx.pop();
                auto zone = ctx.zone1Ref();
                ctx.ensurePoint(zone, point);
                ctx.requirePoint(ctx.zone0Ref(), ctx.rp0);
                if (ctx.zoneSelect1 == 0)
                {
                    zone.points[point].orgX = ctx.zone0Ref().points[ctx.rp0].orgX +
                        mulFix(distance, ctx.freeVectorX);
                    zone.points[point].orgY = ctx.zone0Ref().points[ctx.rp0].orgY +
                        mulFix(distance, ctx.freeVectorY);
                    zone.points[point].curX = zone.points[point].orgX;
                    zone.points[point].curY = zone.points[point].orgY;
                }
                const cur = ctx.project(cast(int) zone.points[point].curX,
                    cast(int) zone.points[point].curY);
                const rpProj = ctx.project(cast(int) ctx.zone0Ref().points[ctx.rp0].curX,
                    cast(int) ctx.zone0Ref().points[ctx.rp0].curY);
                ctx.movePoint(ctx.zone1Ref(), point, distance - (cur - rpProj));
                ctx.rp1 = ctx.rp0;
                ctx.rp2 = point;
                if ((opcode & 1) != 0) ctx.rp0 = point;
                return;
            }
            case 0x49: case 0x4A:
            {
                const p1 = cast(int) ctx.pop();
                const p2 = cast(int) ctx.pop();
                long distance;
                if ((opcode & 1) != 0)
                {
                    distance = ctx.project(cast(int) ctx.zone0Ref().points[p2].curX,
                        cast(int) ctx.zone0Ref().points[p2].curY) -
                        ctx.project(cast(int) ctx.zone1Ref().points[p1].curX,
                            cast(int) ctx.zone1Ref().points[p1].curY);
                }
                else
                {
                    distance = ctx.dualProject2(cast(int) ctx.zone0Ref().points[p2].orgX,
                        cast(int) ctx.zone0Ref().points[p2].orgY,
                        cast(int) ctx.zone1Ref().points[p1].orgX,
                        cast(int) ctx.zone1Ref().points[p1].orgY);
                }
                ctx.push(distance);
                return;
            }
            case 0x46: case 0x47:
            {
                const point = cast(int) ctx.pop();
                auto zone = ctx.zone2Ref();
                ctx.ensurePoint(zone, point);
                if ((opcode & 1) != 0)
                    ctx.push(ctx.dualProject(cast(int) zone.points[point].orgX,
                        cast(int) zone.points[point].orgY));
                else
                    ctx.push(ctx.project(cast(int) zone.points[point].curX,
                        cast(int) zone.points[point].curY));
                return;
            }
            case 0x48:
            {
                const value = cast(int) ctx.pop();
                const point = cast(int) ctx.pop();
                auto zone = ctx.zone2Ref();
                ctx.ensurePoint(zone, point);
                const cur = ctx.project(cast(int) zone.points[point].curX,
                    cast(int) zone.points[point].curY);
                ctx.movePoint(ctx.zone2Ref(), point, value - cur);
                if (ctx.zoneSelect2 == 0)
                {
                    zone.points[point].orgX = zone.points[point].curX;
                    zone.points[point].orgY = zone.points[point].curY;
                }
                return;
            }
            case 0x80:
            {
                const count = ctx.loop;
                ctx.loop = 1;
                foreach (_; 0 .. count)
                {
                    const point = cast(int) ctx.pop();
                    if (point >= 0 && point < ctx.zone0Ref().points.length)
                        ctx.zone0Ref().points[point].onCurve = !ctx.zone0Ref().points[point].onCurve;
                }
                return;
            }
            case 0x81:
            {
                const top = cast(int) ctx.pop();
                const bottom = cast(int) ctx.pop();
                const low = ctx.refinedTextExperiment ? bottom : top;
                const high = ctx.refinedTextExperiment ? top : bottom;
                foreach (i; low .. high + 1)
                    if (i >= 0 && i < ctx.zone0Ref().points.length) ctx.zone0Ref().points[i].onCurve = true;
                return;
            }
            case 0x82:
            {
                const top = cast(int) ctx.pop();
                const bottom = cast(int) ctx.pop();
                const low = ctx.refinedTextExperiment ? bottom : top;
                const high = ctx.refinedTextExperiment ? top : bottom;
                foreach (i; low .. high + 1)
                    if (i >= 0 && i < ctx.zone0Ref().points.length) ctx.zone0Ref().points[i].onCurve = false;
                return;
            }
            case 0x27:
            {
                const p1 = cast(int) ctx.pop();
                const p2 = cast(int) ctx.pop();
                const d = (ctx.project(cast(int) ctx.zone0Ref().points[p2].curX,
                    cast(int) ctx.zone0Ref().points[p2].curY) -
                    ctx.project(cast(int) ctx.zone1Ref().points[p1].curX,
                        cast(int) ctx.zone1Ref().points[p1].curY)) / 2;
                ctx.movePoint(ctx.zone1Ref(), p1, d);
                ctx.movePoint(ctx.zone0Ref(), p2, -d);
                return;
            }
            case 0x29:
            {
                const point = cast(int) ctx.pop();
                if (point >= 0 && point < ctx.zone0Ref().points.length)
                {
                    ctx.zone0Ref().points[point].touchX = false;
                    ctx.zone0Ref().points[point].touchY = false;
                }
                return;
            }
            case 0x0F:
            {
                const b1 = cast(int) ctx.pop();
                const b0 = cast(int) ctx.pop();
                const a1 = cast(int) ctx.pop();
                const a0 = cast(int) ctx.pop();
                const point = cast(int) ctx.pop();
                auto zone = ctx.zone2Ref();
                ctx.ensurePoint(zone, point);
                const bdx = ctx.zone0Ref().points[b1].curX - ctx.zone0Ref().points[b0].curX;
                const bdy = ctx.zone0Ref().points[b1].curY - ctx.zone0Ref().points[b0].curY;
                const adx = ctx.zone1Ref().points[a1].curX - ctx.zone1Ref().points[a0].curX;
                const ady = ctx.zone1Ref().points[a1].curY - ctx.zone1Ref().points[a0].curY;
                const dx = ctx.zone0Ref().points[b0].curX - ctx.zone1Ref().points[a0].curX;
                const dy = ctx.zone0Ref().points[b0].curY - ctx.zone1Ref().points[a0].curY;
                const discriminant = mulDiv(cast(int) adx, cast(int) -bdy, 64) +
                    mulDiv(cast(int) ady, cast(int) bdx, 64);
                const dot = mulDiv(cast(int) adx, cast(int) bdx, 64) +
                    mulDiv(cast(int) ady, cast(int) bdy, 64);
                if (19 * (discriminant < 0 ? -discriminant : discriminant) >
                    (dot < 0 ? -dot : dot))
                {
                    const val = mulDiv(cast(int) dx, cast(int) -bdy, 64) +
                        mulDiv(cast(int) dy, cast(int) bdx, 64);
                    const rx = mulDiv(val, cast(int) adx, discriminant);
                    const ry = mulDiv(val, cast(int) ady, discriminant);
                    zone.points[point].curX = ctx.zone1Ref().points[a0].curX + rx;
                    zone.points[point].curY = ctx.zone1Ref().points[a0].curY + ry;
                }
                else
                {
                    zone.points[point].curX = (ctx.zone1Ref().points[a0].curX +
                        ctx.zone1Ref().points[a1].curX + ctx.zone0Ref().points[b0].curX +
                        ctx.zone0Ref().points[b1].curX) / 4;
                    zone.points[point].curY = (ctx.zone1Ref().points[a0].curY +
                        ctx.zone1Ref().points[a1].curY + ctx.zone0Ref().points[b0].curY +
                        ctx.zone0Ref().points[b1].curY) / 4;
                }
                zone.points[point].touchX = true;
                zone.points[point].touchY = true;
                return;
            }
            case 0x30: case 0x31:
                ctx.iupAxes |= 1u << (opcode & 1);
                interpolateUntouchedPoints(ctx, (opcode & 1) != 0);
                return;
            case 0x32: case 0x33:
            {
                const count = ctx.loop;
                ctx.loop = 1;
                const refZone = (opcode & 1) != 0 ? ctx.zone0Ref() : ctx.zone1Ref();
                const refPt = (opcode & 1) != 0 ? ctx.rp1 : ctx.rp2;
                const d = ctx.project(cast(int) refZone.points[refPt].curX,
                    cast(int) refZone.points[refPt].curY) -
                    ctx.project(cast(int) refZone.points[refPt].orgX,
                        cast(int) refZone.points[refPt].orgY);
                const dx = mulFix(d, ctx.freeVectorX);
                const dy = mulFix(d, ctx.freeVectorY);
                foreach (_; 0 .. count)
                {
                    const point = cast(int) ctx.pop();
                    if (point >= 0 && point < ctx.zone2Ref().points.length)
                    {
                        if (ctx.freeVectorX != 0)
                        {
                            ctx.zone2Ref().points[point].curX += dx;
                            ctx.zone2Ref().points[point].touchX = true;
                        }
                        if (ctx.freeVectorY != 0)
                        {
                            ctx.zone2Ref().points[point].curY += dy;
                            ctx.zone2Ref().points[point].touchY = true;
                        }
                    }
                }
                return;
            }
            case 0x34: case 0x35:
            {
                const contour = cast(int) ctx.pop();
                const refZone = (opcode & 1) != 0 ? ctx.zone0Ref() : ctx.zone1Ref();
                const refPt = (opcode & 1) != 0 ? ctx.rp1 : ctx.rp2;
                const d = ctx.project(cast(int) refZone.points[refPt].curX,
                    cast(int) refZone.points[refPt].curY) -
                    ctx.project(cast(int) refZone.points[refPt].orgX,
                        cast(int) refZone.points[refPt].orgY);
                const dx = mulFix(d, ctx.freeVectorX);
                const dy = mulFix(d, ctx.freeVectorY);
                if (contour >= 0 && contour < ctx.zone2.contours.length)
                {
                    const first = contour == 0 ? 0 : ctx.zone2.contours[contour - 1] + 1;
                    const last = ctx.zone2.contours[contour];
                    foreach (i; first .. last + 1)
                    {
                        if (i == refPt) continue;
                        if (ctx.freeVectorX != 0) ctx.zone2Ref().points[i].curX += dx;
                        if (ctx.freeVectorY != 0) ctx.zone2Ref().points[i].curY += dy;
                    }
                }
                return;
            }
            case 0x36: case 0x37:
            {
                const zone = cast(int) ctx.pop();
                const refZone = (opcode & 1) != 0 ? ctx.zone0Ref() : ctx.zone1Ref();
                const refPt = (opcode & 1) != 0 ? ctx.rp1 : ctx.rp2;
                const d = ctx.project(cast(int) refZone.points[refPt].curX,
                    cast(int) refZone.points[refPt].curY) -
                    ctx.project(cast(int) refZone.points[refPt].orgX,
                        cast(int) refZone.points[refPt].orgY);
                const dx = mulFix(d, ctx.freeVectorX);
                const dy = mulFix(d, ctx.freeVectorY);
                if (zone == 0)
                {
                    foreach (i; 0 .. ctx.twilight.points.length)
                    {
                        if (i == refPt) continue;
                        ctx.twilight.points[i].curX += dx;
                        ctx.twilight.points[i].curY += dy;
                    }
                }
                else
                {
                    const limit = ctx.zone1Ref().points.length > 4 ? ctx.zone1Ref().points.length - 4 : 0;
                    foreach (i; 0 .. limit)
                    {
                        if (i == refPt) continue;
                        ctx.zone1Ref().points[i].curX += dx;
                        ctx.zone1Ref().points[i].curY += dy;
                    }
                }
                return;
            }
            case 0x38:
            {
                const amount = cast(int) ctx.pop();
                const count = ctx.loop;
                ctx.loop = 1;
                const dx = mulFix(amount, ctx.freeVectorX);
                const dy = mulFix(amount, ctx.freeVectorY);
                foreach (_; 0 .. count)
                {
                    const point = cast(int) ctx.pop();
                    if (point >= 0 && point < ctx.zone2Ref().points.length)
                    {
                        if (!ctx.allowDelta(ctx.zone2Ref(), point)) continue;
                        if (ctx.freeVectorX != 0)
                        {
                            ctx.zone2Ref().points[point].curX += dx;
                            ctx.zone2Ref().points[point].touchX = true;
                        }
                        if (ctx.freeVectorY != 0)
                        {
                            ctx.zone2Ref().points[point].curY += dy;
                            ctx.zone2Ref().points[point].touchY = true;
                        }
                    }
                }
                return;
            }
            case 0x39:
            {
                const count = ctx.loop;
                ctx.loop = 1;
                const twilight = ctx.zoneSelect0 == 0 || ctx.zoneSelect1 == 0 || ctx.zoneSelect2 == 0;
                long oldRange = 0, curRange = 0;
                const rp2ok = ctx.rp2 >= 0 && ctx.rp2 < ctx.zone1Ref().points.length;
                if (rp2ok)
                {
                    oldRange = ctx.interpolationOriginalDistance(
                        ctx.zone1Ref().points[ctx.rp2], ctx.zone0Ref().points[ctx.rp1], twilight);
                    curRange = ctx.project(cast(int) ctx.zone1Ref().points[ctx.rp2].curX,
                        cast(int) ctx.zone1Ref().points[ctx.rp2].curY) -
                        ctx.project(cast(int) ctx.zone0Ref().points[ctx.rp1].curX,
                            cast(int) ctx.zone0Ref().points[ctx.rp1].curY);
                }
                foreach (_; 0 .. count)
                {
                    const point = cast(int) ctx.pop();
                    if (point < 0 || point >= ctx.zone2Ref().points.length ||
                        ctx.rp1 < 0 || ctx.rp1 >= ctx.zone0Ref().points.length)
                        continue;
                    const orgDist = ctx.interpolationOriginalDistance(
                        ctx.zone2Ref().points[point], ctx.zone0Ref().points[ctx.rp1], twilight);
                    const curDist = ctx.project(cast(int) ctx.zone2Ref().points[point].curX,
                        cast(int) ctx.zone2Ref().points[point].curY) -
                        ctx.project(cast(int) ctx.zone0Ref().points[ctx.rp1].curX,
                            cast(int) ctx.zone0Ref().points[ctx.rp1].curY);
                    long newDist;
                    if (orgDist != 0)
                        newDist = oldRange != 0 ?
                            (ctx.refinedTextExperiment ? roundedMulDiv(orgDist, curRange, oldRange) :
                                mulDiv(orgDist, curRange, oldRange)) :
                                (ctx.refinedTextExperiment && !twilight ? roundedMulDiv(orgDist, 1, ctx.unitsPerEm) : orgDist);
                    else
                        newDist = 0;
                    ctx.movePoint(ctx.zone2Ref(), point, newDist - curDist);
                }
                return;
            }
            case 0xC0: case 0xC1: case 0xC2: case 0xC3:
            case 0xC4: case 0xC5: case 0xC6: case 0xC7:
            case 0xC8: case 0xC9: case 0xCA: case 0xCB:
            case 0xCC: case 0xCD: case 0xCE: case 0xCF:
            case 0xD0: case 0xD1: case 0xD2: case 0xD3:
            case 0xD4: case 0xD5: case 0xD6: case 0xD7:
            case 0xD8: case 0xD9: case 0xDA: case 0xDB:
            case 0xDC: case 0xDD: case 0xDE: case 0xDF:
                ctx.mdrp(opcode);
                return;
            case 0xE0: case 0xE1: case 0xE2: case 0xE3:
            case 0xE4: case 0xE5: case 0xE6: case 0xE7:
            case 0xE8: case 0xE9: case 0xEA: case 0xEB:
            case 0xEC: case 0xED: case 0xEE: case 0xEF:
            case 0xF0: case 0xF1: case 0xF2: case 0xF3:
            case 0xF4: case 0xF5: case 0xF6: case 0xF7:
            case 0xF8: case 0xF9: case 0xFA: case 0xFB:
            case 0xFC: case 0xFD: case 0xFE: case 0xFF:
                ctx.mirp(opcode);
                return;
            case 0x5D: case 0x71: case 0x72:
                ctx.deltaP(opcode);
                return;
            case 0x73: case 0x74: case 0x75:
                ctx.deltaC(opcode);
                return;
            case 0x88:
            {
                const selector = cast(int) ctx.pop();
                int result;
                if ((selector & 1) != 0)
                    result = ctx.naturalGrid ? 40 : 35;
                if ((selector & 32) != 0 && !ctx.naturalGrid)
                    result |= 1 << 12;
                if (ctx.naturalGrid)
                {
                    if ((selector & 64) != 0) result |= 1 << 13;
                    if ((selector & 0x400) != 0) result |= 1 << 17;
                    if ((selector & 0x800) != 0 && ctx.naturalSymmetric) result |= 1 << 18;
                    if ((selector & 0x1000) != 0) result |= 1 << 19;
                }
                // The natural-grid experiment selects the subpixel font
                // branches; full native compatibility is not yet established.
                // Neither mode advertises variation-interpreter support.
                ctx.push(result);
                return;
            }
            case 0x91:
            {
                foreach (i; 0 .. ctx.normalizedAxes.length)
                    ctx.push(ctx.normalizedAxes[i]);
                return;
            }
            case 0x4F: ctx.pop(); return;
            default:
                if (opcode >= 0 && opcode < ctx.idefs.length && ctx.idefs[opcode].active)
                {
                    ctx.callStack ~= CallRec(ctx.ip, ctx.code, ctx.codeSize, 1, ctx.idefs[opcode]);
                    ctx.code = ctx.idefs[opcode].body;
                    ctx.codeSize = ctx.idefs[opcode].end;
                    ctx.ip = ctx.idefs[opcode].start;
                    return;
                }
                throw new HintAbort("Unhandled TrueType opcode " ~ std.format.format("%02X", opcode));
        }
    }

    // ------------------------------------------------------------------
    // IUP
    // ------------------------------------------------------------------

    private static void interpolateUntouchedPoints(Context ctx, bool xAxis)
    {
        auto zone = ctx.zone2Ref();
        if (zone.nContours() == 0) return;

        foreach (contourIndex; 0 .. zone.nContours())
        {
            const endPoint = zone.contours[contourIndex];
            const firstPoint = contourIndex == 0 ? 0 : zone.contours[contourIndex - 1] + 1;
            int[] touched;
            foreach (i; firstPoint .. endPoint + 1)
            {
                const touchedFlag = xAxis ? zone.points[i].touchX : zone.points[i].touchY;
                if (touchedFlag) touched ~= i;
            }
            if (touched.length == 0) continue;
            if (touched.length == 1)
            {
                const t = touched[0];
                const delta = xAxis
                    ? (zone.points[t].curX - zone.points[t].orgX)
                    : (zone.points[t].curY - zone.points[t].orgY);
                foreach (i; firstPoint .. endPoint + 1)
                {
                    if (i == t) continue;
                    if (xAxis) zone.points[i].curX += delta;
                    else zone.points[i].curY += delta;
                }
                continue;
            }
            foreach (pair; 0 .. touched.length - 1)
            {
                const ref1 = touched[pair];
                const ref2 = touched[pair + 1];
                interpolateBetween(ctx, zone, ref1 + 1, ref2 - 1, ref1, ref2, xAxis);
            }
            const first = touched[0];
            const last = touched[$ - 1];
            interpolateBetween(ctx, zone, last + 1, endPoint, last, first, xAxis);
            interpolateBetween(ctx, zone, firstPoint, first - 1, last, first, xAxis);
        }
    }

    private static void interpolateBetween(Context ctx, ref Zone zone,
        int p1, int p2, int ref1, int ref2, bool xAxis)
    {
        if (p1 > p2) return;
        long orus1, orus2, org1, org2, cur1, cur2;
        if (xAxis)
        {
            orus1 = (ctx.refinedTextExperiment ? zone.points[ref1].ipOriginalX : zone.points[ref1].orusX); orus2 = (ctx.refinedTextExperiment ? zone.points[ref2].ipOriginalX : zone.points[ref2].orusX);
            org1 = zone.points[ref1].orgX; org2 = zone.points[ref2].orgX;
            cur1 = zone.points[ref1].curX; cur2 = zone.points[ref2].curX;
        }
        else
        {
            orus1 = (ctx.refinedTextExperiment ? zone.points[ref1].ipOriginalY : zone.points[ref1].orusY); orus2 = (ctx.refinedTextExperiment ? zone.points[ref2].ipOriginalY : zone.points[ref2].orusY);
            org1 = zone.points[ref1].orgY; org2 = zone.points[ref2].orgY;
            cur1 = zone.points[ref1].curY; cur2 = zone.points[ref2].curY;
        }
        if (orus1 > orus2)
        {
            swap(orus1, orus2); swap(org1, org2); swap(cur1, cur2);
        }
        const delta1 = cur1 - org1;
        const delta2 = cur2 - org2;
        const scale = !ctx.refinedTextExperiment && orus2 != orus1 ? mulDiv(cast(int) (cur2 - cur1), 0x4000,
            cast(int) (orus2 - orus1)) : 0;
        foreach (i; p1 .. p2 + 1)
        {
            const org = xAxis ? zone.points[i].orgX : zone.points[i].orgY;
            long value;
            if (org <= org1)
                value = org + delta1;
            else if (org >= org2)
                value = org + delta2;
            else if (orus2 == orus1 || cur1 == cur2)
                value = cur1;
            else
            {
                const orus = ctx.refinedTextExperiment ? (xAxis ? zone.points[i].ipOriginalX : zone.points[i].ipOriginalY) : (xAxis ? zone.points[i].orusX : zone.points[i].orusY);
                // Native IUP adds half the positive denominator before signed
                // division. A decreasing interval therefore differs from the
                // symmetric rounding used by IP. Keep the rounded org guards
                // above: even distinct design points can share one grid point.
                value = cur1 + (ctx.refinedTextExperiment ?
                    ((orus - orus1) * (cur2 - cur1) + (orus2 - orus1) / 2) / (orus2 - orus1) :
                    mulDiv(cast(int) (orus - orus1), scale, 0x4000));
            }
            if (xAxis) zone.points[i].curX = value;
            else zone.points[i].curY = value;
        }
    }

    private static void swap(ref long a, ref long b) @safe pure nothrow @nogc
    {
        const t = a; a = b; b = t;
    }

    private static size_t skipToEndf(const(ubyte)[] code, size_t ip)
    {
        while (ip < code.length)
        {
            if (code[ip] == 0x2D) return ip;
            ip += 1 + codeLength(code, ip);
        }
        throw new HintAbort("No ENDF found");
    }

    private static size_t skipToElseOrEndIf(const(ubyte)[] code, size_t ip)
    {
        int depth = 0;
        while (ip < code.length)
        {
            const opcode = code[ip];
            if (opcode == 0x58) depth++;
            else if (opcode == 0x59) { if (depth == 0) return ip; depth--; }
            else if (opcode == 0x1B && depth == 0) return ip;
            ip += 1 + codeLength(code, ip);
        }
        return ip;
    }

    private static size_t skipToEndIf(const(ubyte)[] code, size_t ip)
    {
        int depth = 0;
        while (ip < code.length)
        {
            const opcode = code[ip];
            if (opcode == 0x58) depth++;
            else if (opcode == 0x59) { if (depth == 0) return ip; depth--; }
            ip += 1 + codeLength(code, ip);
        }
        return ip;
    }

    private static size_t codeLength(const(ubyte)[] code, size_t ip)
    {
        const opcode = code[ip];
        switch (opcode)
        {
            case 0x40:
                if (ip + 1 < code.length) return 1 + code[ip + 1];
                return 0;
            case 0x41:
                if (ip + 1 < code.length) return 1 + 2 * code[ip + 1];
                return 0;
            case 0xB0: case 0xB1: case 0xB2: case 0xB3:
            case 0xB4: case 0xB5: case 0xB6: case 0xB7:
                return (opcode - 0xB0) + 1;
            case 0xB8: case 0xB9: case 0xBA: case 0xBB:
            case 0xBC: case 0xBD: case 0xBE: case 0xBF:
                return 2 * ((opcode - 0xB8) + 1);
            default:
                return 0;
        }
    }
}

unittest
{
    // Native original-distance probes distinguish subtract-then-scale from
    // rounding both endpoints first (458 versus 457 F26.6, then 460 vs 456).
    foreach (refined; [false, true])
    foreach (natural; [false, true])
    {
        auto engine = new TrueTypeHinter(null, 0, natural, true, refined);
        HintInput input;
        input.unitsPerEm = 2048; input.pixelSize = 17;
        input.xs = [147, 147, 1008, 1008]; input.ys = [0, 1024, 1024, 0];
        input.onCurve = [true, true, true, true]; input.contours = [3];
        input.lsb = 147; input.advance = 2048;
        input.instructions = cast(ubyte[]) [0x01, 0xB1, 0, 0, 0x48,
            0xB1, 1, 0, 0x48, 0xB0, 0, 0x10, 0xB0, 2, 0xC4, 0xB0, 3, 0xC4];
        auto result = engine.hint(input);
        const expected = natural ? (refined ? 456 : 460) : 448;
        assert(result.xs26Dot6[2] == expected && result.xs26Dot6[3] == expected);
    }
}

unittest
{
    // Native IUP probes cover increasing/decreasing intervals, exact division,
    // an outside point, and the rounded interval guard for collapsed positions.
    foreach (xAxis; [false, true])
    foreach (test; [[147, 1008, 610, 17, 0, 128, 69],
                   [147, 1008, 610, 17, 256, 0, 119],
                   [100, 300, 200, 16, 256, 0, 129],
                   [147, 1008, 110, 17, 0, 128, -20],
                   [147, 149, 148, 13, 0, 128, 0],
                   [147, 149, 148, 17, 0, 128, 128]])
    {
        auto engine = new TrueTypeHinter(null, 0, true, true, true);
        HintInput input;
        input.unitsPerEm = 2048; input.pixelSize = test[3];
        const originals = [test[0], test[2], test[1], test[0]];
        input.xs = xAxis ? originals.dup : [0, 0, 1024, 1024];
        input.ys = xAxis ? [0, 1024, 1024, -1024] : originals.dup;
        input.onCurve = [true, true, true, true]; input.contours = [3];
        input.advance = 2048;
        input.instructions = cast(ubyte[]) [xAxis ? 0x01 : 0x00,
            0xB9, 0, 0, (test[4] >> 8) & 255, test[4] & 255, 0x48,
            0xB9, 0, 2, (test[5] >> 8) & 255, test[5] & 255, 0x48,
            xAxis ? 0x31 : 0x30];
        auto result = engine.hint(input);
        assert((xAxis ? result.xs26Dot6[1] : result.ys26Dot6[1]) == test[6]);
    }
}

unittest
{
    foreach (refined; [false, true])
    foreach (natural; [false, true])
    {
        auto engine = new TrueTypeHinter(null, 0, natural, true, refined);
        HintInput input;
        input.unitsPerEm = 2048; input.pixelSize = 1;
        input.xs = [0, 0, 1024, 1024]; input.ys = [0, 1024, 1024, 0];
        input.onCurve = [true, true, true, true]; input.contours = [3];
        input.advance = 2048;
        input.instructions = cast(ubyte[]) [0x01, 0xB9, 0, 2, 1, 0, 0x48];
        auto result = engine.hint(input);
        assert(result.xs26Dot6[2] == (refined && natural ? 32 : 256),
            "The refined 1px path retains scaling while skipping glyph instructions");
    }
}

unittest
{
    foreach (refined; [false, true])
    foreach (opcode; [0x80, 0x81, 0x82])
    {
        auto engine = new TrueTypeHinter(null, 0, true, true, refined);
        HintInput input;
        input.unitsPerEm = 2048; input.pixelSize = 16;
        input.xs = [0, 0, 512, 1024, 1024];
        input.ys = [0, 1024, 1536, 1024, 0];
        input.onCurve = [true, opcode != 0x81, opcode != 0x81, true, true];
        input.contours = [4]; input.advance = 2048;
        input.instructions = opcode == 0x80 ? cast(ubyte[]) [0xB0, 2, 0x80] :
            cast(ubyte[]) [0xB1, 1, 2, opcode];
        auto result = engine.hint(input);
        bool[] expected = input.onCurve.dup;
        if (refined)
        {
            if (opcode == 0x80) expected[2] = false;
            else expected[1] = expected[2] = opcode == 0x81;
        }
        assert(result.onCurve == expected, "Curve flags must survive the hint result");
        assert(result.xs26Dot6 == [0L, 0, 256, 512, 512]);
        assert(result.ys26Dot6 == [0L, 512, 768, 512, 0], "FLIP does not move points");
    }
}

unittest
{
    // Native generated-font probes move a line endpoint before querying these
    // vectors. SPVTL/SFVTL use the moved line; SDPVTL alone retains a second,
    // original vector. Preserve the reviewed C/D behavior outside refined D.
    foreach (refined; [false, true])
    foreach (opcode; [0x06, 0x07, 0x08, 0x09, 0x86, 0x87])
    {
        auto engine = new TrueTypeHinter(null, 0, true, true, refined);
        auto ctx = new Context(engine, null, null, 2048, 16);
        ctx.zone0.points = [Pt(128, 0, 128, 128, 128, 0), Pt()];
        ctx.zone1.points = ctx.zone2.points = ctx.zone0.points;
        engine.runProgram(ctx, cast(ubyte[]) [0xB1, 0, 1, opcode]);
        const perpendicular = (opcode & 1) != 0;
        const expectedX = refined ? (perpendicular ? -11585 : 11585) :
            (perpendicular ? 0 : 16384);
        const expectedY = refined ? 11585 : (perpendicular ? 16384 : 0);
        if (opcode == 0x08 || opcode == 0x09)
        {
            assert(abs(ctx.freeVectorX - expectedX) <= 1);
            assert(abs(ctx.freeVectorY - expectedY) <= 1);
            assert(ctx.projVectorX == 16384 && ctx.projVectorY == 0);
        }
        else
        {
            assert(abs(ctx.projVectorX - expectedX) <= 1);
            assert(abs(ctx.projVectorY - expectedY) <= 1);
            if (opcode == 0x86 || opcode == 0x87)
            {
                assert(ctx.dualVectorX == (perpendicular ? 0 : 16384));
                assert(ctx.dualVectorY == (perpendicular ? 16384 : 0));
            }
            else
                assert(ctx.dualVectorX == ctx.projVectorX && ctx.dualVectorY == ctx.projVectorY);
        }
    }
}

unittest
{
    // The additional x resolution applies to diagonal projections too. Native
    // oracle fonts exercise both ROUND and MIRP with the freedom on each axis.
    foreach (refined; [false, true])
    {
        auto engine = new TrueTypeHinter(null, 0, true, true, refined);
        auto ctx = new Context(engine, null, null, 2048, 16);
        ctx.setProjectionVector(13107, 9830);
        assert(ctx.roundDistance(45, 0) == 64, "Prep rounds on physical pixels");
        ctx.glyphProgram = true;
        assert(ctx.roundDistance(45, 0) == (refined ? 44 : 64));
        assert(ctx.roundDistance(-45, 0) == (refined ? -44 : -64));
        assert(ctx.effectiveCutIn() == (refined ? 4 : 68));
        ctx.setProjection(0);
        assert(ctx.roundDistance(45, 0) == 64 && ctx.effectiveCutIn() == 68);
        ctx.setProjection(1);
        assert(ctx.roundDistance(45, 0) == 44 && ctx.effectiveCutIn() == 4);
    }
}

unittest
{
    auto engine = new TrueTypeHinter(null, 0, true, true);
    auto ctx = new Context(engine, null, new long[9], 2048, 13);
    ctx.storage[8] = 42;
    const ubyte[] signature = [0x45, 0x23, 0x46, 0x60, 0x20, 0xB0, 38, 0x2D];
    ctx.fdefs[0] = FuncDef(true, signature, 0, signature.length);
    ctx.glyphProgram = true;
    assert(ctx.readStore(8) == 42, "Before IUP, legacy storage is unchanged");
    ctx.iupAxes = 1;
    assert(ctx.readStore(8) == 42);
    ctx.iupAxes = 3;
    assert(ctx.readStore(8) == 0, "Recognized post-IUP VacuFormRound is bypassed");
    assert(ctx.storage[8] == 42, "Compatibility reads never mutate the stored value");
    ctx.instructControl = 4;
    assert(ctx.readStore(8) == 42, "INSTCTRL native behavior opt-out is respected");
    ctx.instructControl = 0;
    ctx.nativeTextExperiment = false;
    assert(ctx.readStore(8) == 42, "Approved C stays unchanged");
    ctx.nativeTextExperiment = true;
    ctx.fdefs[0].start = 1;
    assert(ctx.readStore(8) == 42, "Function number alone must never identify a font quirk");
    ctx.fdefs[0].end = signature.length + 1;
    assert(ctx.readStore(8) == 42, "Invalid signature bounds are rejected");
    assert(ctx.readStore(-1) == 0 && ctx.readStore(9) == 0);
}

unittest
{
    const ranges = cast(ubyte[]) [0, 1, 0, 2, 0, 19, 0, 7, 0xff, 0xff, 0, 15];
    assert(naturalGaspFlags(ranges, 13) == 7 && naturalGaspFlags(ranges, 19) == 7);
    assert(naturalGaspFlags(ranges, 20) == 15);
    assert(naturalGaspFlags(null, 13) == 12);
    assert(naturalGaspFlags(cast(ubyte[]) [0, 0, 0, 1, 0xff, 0xff, 0, 3], 13) == 12);
    bool aborted;
    try naturalGaspFlags(cast(ubyte[]) [0, 1, 0, 1], 13);
    catch (HintAbort) aborted = true;
    assert(aborted, "Truncated gasp must use controlled fallback");
    auto engine = new TrueTypeHinter(null, 0, true);
    auto ctx = new Context(engine, null, null, 2048, 13);
    ctx.naturalSymmetric = false;
    engine.runProgram(ctx, cast(ubyte[]) [0xB8, 8, 0, 0x88]);
    assert(ctx.stack == [0L], "GETINFO must report the font's actual smoothing choice");
    ctx.naturalSymmetric = true;
    engine.runProgram(ctx, cast(ubyte[]) [0xB8, 8, 0, 0x88]);
    assert(ctx.stack == [1L << 18]);
}

unittest
{
    // Natural compatibility follows the documented DELTAP/SHPIX behavior,
    // rather than letting old monochrome pixel corrections dent the outline.
    foreach (delta; [false, true])
    {
        auto engine = new TrueTypeHinter(null, 0, true);
        auto ctx = new Context(engine, null, null, 1024, 13);
        ctx.glyphProgram = true;
        ctx.zone0.points = [Pt()];
        ctx.zone2.points = ctx.zone0.points;
        auto instruction = delta ? cast(ubyte[]) [0xB2, 0x48, 0, 1, 0x5D] :
            cast(ubyte[]) [0xB1, 0, 8, 0x38];
        ctx.zone0.points[0].touchX = true;
        engine.runProgram(ctx, instruction);
        assert(ctx.stack.length == 0 && ctx.zone0.points[0].curX == 0,
            "Suppressed horizontal deltas must still consume their operands");
        ctx.setVectors(0);
        engine.runProgram(ctx, instruction);
        assert(ctx.zone0.points[0].curY == 0, "An untouched vertical delta would dent the outline");
        ctx.zone0.points[0].touchY = true;
        engine.runProgram(ctx, instruction);
        assert(ctx.zone0.points[0].curY == 8, "Retain deltas on touched vertical points");
        ctx.zone0.points[0].touchY = false;
        ctx.composite = true;
        engine.runProgram(ctx, instruction);
        assert(ctx.zone0.points[0].curY == 16, "Composite accents may move untouched vertical points");
        // A font can explicitly select native behavior; preserve other flags.
        engine.runProgram(ctx, cast(ubyte[]) [0xB1, 4, 3, 0x8E]);
        ctx.setVectors(1);
        engine.runProgram(ctx, instruction);
        assert(ctx.zone0.points[0].curX == 8, "Honor INSTCTRL native-mode opt-out");
        engine.runProgram(ctx, cast(ubyte[]) [0xB1, 0, 3, 0x8E]);
        engine.runProgram(ctx, instruction);
        assert(ctx.zone0.points[0].curX == 8, "Compatibility can be restored within the glyph");
        ctx.naturalGrid = false;
        engine.runProgram(ctx, instruction);
        assert(ctx.zone0.points[0].curX == 16, "Legacy hinting retains its delta semantics");
    }
    auto engine = new TrueTypeHinter(null, 0, true);
    auto ctx = new Context(engine, null, null, 1024, 13);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 4, 3, 0x8E, 0xB1, 1, 1, 0x8E]);
    assert(ctx.instructControl == 5, "INSTCTRL flags are independent");
    ctx.glyphProgram = true;
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 0, 1, 0x8E]);
    assert(ctx.instructControl == 5, "Glyph programs cannot change prep-only flags");
}

unittest
{
    auto engine = new TrueTypeHinter(null);
    HintInput input;
    input.unitsPerEm = 64; input.pixelSize = 1;
    input.xs = [0, 0, 64, 64]; input.ys = [0, 64, 64, 0];
    input.onCurve = [true, true, true, true]; input.contours = [3];
    input.advance = 64;
    // Move the left phantom point by half a physical pixel.
    input.instructions = cast(ubyte[]) [0xB1, 4, 32, 0x48];
    auto result = engine.hint(input);
    assert(result.originX26Dot6 == 32 && result.xs26Dot6[0] == 0,
        "The rasterizer needs the fractional hinted origin, not an integer bearing");
}

unittest
{
    auto engine = new TrueTypeHinter(null);
    auto ctx = new Context(engine, null, null, 1024, 13);
    ctx.zone0.points = [Pt(), Pt(0, 0, 0, 0), Pt(640, 0, 640, 0),
        Pt(128, -128, 128, -128), Pt(128, 128, 128, 128)];
    ctx.zone1.points = ctx.zone2.points = ctx.zone0.points;
    engine.runProgram(ctx, cast(ubyte[]) [0xB4, 0, 1, 2, 3, 4, 0x0F]);
    assert(ctx.zone2.points[0].curX == 128 && ctx.zone2.points[0].curY == 0,
        "ISECT must pop b1,b0,a1,a0 before the destination point");
    ctx.zone0.points[3] = Pt(0, 128, 0, 128);
    ctx.zone0.points[4] = Pt(640, 128, 640, 128);
    engine.runProgram(ctx, cast(ubyte[]) [0xB4, 0, 1, 2, 3, 4, 0x0F]);
    assert(ctx.zone2.points[0].curX == 320 && ctx.zone2.points[0].curY == 64,
        "ISECT parallel lines must move to the average of their endpoints");
}

unittest
{
    auto engine = new TrueTypeHinter(null);
    auto ctx = new Context(engine, null, null, 1024, 13);
    foreach (i; 0 .. 256) ctx.push(i);
    const buffer = ctx.stack.ptr;
    foreach (i; 0 .. 1024)
    {
        assert(ctx.pop() == 255);
        ctx.push(255);
    }
    assert(ctx.stack.ptr == buffer);
    foreach_reverse (i; 0 .. 256) assert(ctx.pop() == i);
    engine.runProgram(ctx, cast(ubyte[]) [0xB3, 11, 22, 33, 3, 0x26]);
    assert(ctx.stack == [22L, 33L, 11L], "MINDEX must rotate an overlapping stack range");
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 42, 1, 0x26]);
    assert(ctx.stack == [42L]);
    ctx.zone0.points = [Pt(), Pt(320, 64, 320, 64, 320, 64)];
    ctx.zone2.points = ctx.zone0.points;
    engine.runProgram(ctx, cast(ubyte[]) [0xB9, 0, 1, 0xff, 0x80, 0x48]);
    assert(ctx.zone2.points[1].curX == -128 && ctx.zone2.points[1].orgX == 320,
        "SCFS must pop coordinate before point index");
    ctx.zoneSelect2 = 0;
    ctx.twilight.points.length = 2;
    ctx.setVectors(0);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 1, 64, 0x48]);
    assert(ctx.twilight.points[1].curY == 64 && ctx.twilight.points[1].orgY == 64);
    // Out-of-range point reads in different instruction families use HintAbort.
    foreach (opcode; [0x27, 0x3C, 0x32, 0x49])
    {
        ctx.rp0 = ctx.rp1 = ctx.rp2 = -1;
        bool aborted;
        try engine.runProgram(ctx, cast(ubyte[]) [0xB9, 0xff, 0xff, 0xff, 0xff, opcode]);
        catch (HintAbort) aborted = true;
        assert(aborted, "Invalid reference indices must not escape as array Errors");
    }
}

unittest
{
    // MSIRP pops signed distance BEFORE point number (OpenType specification).
    // Consolas at 26px uses a negative distance; treating it as a point used to
    // set rp0=-128 and crash on the next instruction, bypassing fallback.
    foreach (opcode; [0x3A, 0x3B])
    {
        auto engine = new TrueTypeHinter(null);
        auto ctx = new Context(engine, null, null, 1024, 13);
        ctx.zone0.points = [Pt(128, 0, 128, 0, 128, 0), Pt(320, 0, 320, 0, 320, 0)];
        ctx.zone1.points = ctx.zone0.points;
        engine.runProgram(ctx, cast(ubyte[]) [0xB9, 0, 1, 0xff, 0x80, opcode]);
        assert(ctx.zone1.points[1].curX == 0);
        assert(ctx.zone1.points[1].orgX == 320);
        assert(ctx.rp1 == 0 && ctx.rp2 == 1 && ctx.rp0 == (opcode == 0x3B ? 1 : 0));
        // A corrupt reference point must abort through the supported fallback,
        // not terminate the process with an array-bounds Error.
        ctx.rp0 = -128;
        bool aborted;
        try engine.runProgram(ctx, cast(ubyte[]) [0xB1, 1, 64, opcode]);
        catch (HintAbort) aborted = true;
        assert(aborted);
    }
    auto engine = new TrueTypeHinter(null);
    auto ctx = new Context(engine, null, null, 1024, 13);
    ctx.zone0.points = [Pt(128, 0, 192, 0, 128, 0)];
    ctx.zoneSelect1 = 0;
    ctx.twilight.points.length = 2;
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 1, 64, 0x3A]);
    assert(ctx.twilight.points[1].orgX == 192 && ctx.twilight.points[1].curX == 256,
        "Twilight MSIRP must initialize original and current coordinates correctly");
}

unittest
{
    auto engine = new TrueTypeHinter(null, 0, true);
    auto ctx = new Context(engine, null, null, 2048, 13);
    assert(ctx.roundDistance(45, 0) == 64, "Size-program ROUND uses the physical grid");
    ctx.glyphProgram = true;
    assert(ctx.roundDistance(45, 0) == 44 && ctx.roundDistance(-45, 0) == -44);
    assert(ctx.effectiveMinimumDistance() == 32 && ctx.effectiveCutIn() == 4);
    ctx.setVectors(0);
    assert(ctx.roundDistance(45, 0) == 64);
    assert(ctx.effectiveMinimumDistance() == 64 && ctx.effectiveCutIn() == 68);
}

unittest
{
    // A 2px outline distance with a 2.125px CVT request exceeds the natural
    // x cut-in (68/16 = 4 F26Dot6 units). Native generated-font probes restore
    // the outline even for MIRP without rounding. C/D must retain their pixels.
    foreach (refined; [false, true])
    foreach (natural; [false, true])
    foreach (glyphProgram; [false, true])
    foreach (nativeOptOut; [false, true])
    foreach (horizontal; [false, true])
    foreach (negative; [false, true])
    {
        auto engine = new TrueTypeHinter(null, 0, natural, true, refined);
        auto ctx = new Context(engine, [136L], null, 2048, 17);
        ctx.glyphProgram = glyphProgram;
        ctx.instructControl = nativeOptOut ? 4 : 0;
        ctx.setVectors(horizontal ? 1 : 0);
        const original = negative ? -128 : 128;
        ctx.zone0.points = [Pt(), horizontal ? Pt(original, 0, original, 0) : Pt(0, original, 0, original)];
        ctx.zone1.points = ctx.zone0.points;
        engine.runProgram(ctx, cast(ubyte[]) [0xB1, 1, 0, 0xE0]);
        const restored = refined && natural && glyphProgram && !nativeOptOut && horizontal;
        const distance = restored ? 128 : 136;
        const expected = negative ? -distance : distance;
        assert((horizontal ? ctx.zone1.points[1].curX : ctx.zone1.points[1].curY) == expected);
    }
    foreach (difference; [3, 4, 5])
    {
        auto engine = new TrueTypeHinter(null, 0, true, true, true);
        auto ctx = new Context(engine, [128L + difference], null, 2048, 17);
        ctx.glyphProgram = true;
        ctx.zone0.points = [Pt(), Pt(128, 0, 128, 0)];
        ctx.zone1.points = ctx.zone0.points;
        engine.runProgram(ctx, cast(ubyte[]) [0xB1, 1, 0, 0xE0]);
        assert(ctx.zone1.points[1].curX == (difference > 4 ? 128 : 128 + difference),
            "Cut-in equality must retain the CVT request");
    }
}

unittest
{
    // IP before MDAP must not discard a fractional F26Dot6 result. 31.75
    // rounds to 32, which MDAP then places at 64; truncating IP placed it at 0.
    // Consolas 17px 'e' exposed this as a visibly misplaced crossbar.
    foreach (refined; [false, true])
    {
        auto engine = new TrueTypeHinter(null, 0, true, true, refined);
        auto ctx = new Context(engine, null, null, 2048, 17);
        ctx.glyphProgram = true;
        ctx.setVectors(0);
        ctx.zone0.points = [Pt(), Pt(0, 4, 0, 127, 0, 4, false, false, false, 0, 8192),
            Pt(0, 1, 0, 1, 0, 1, false, false, false, 0, 2048)];
        ctx.zone1.points = ctx.zone0.points;
        ctx.zone2.points = ctx.zone0.points;
        ctx.rp1 = 0;
        ctx.rp2 = 1;
        engine.runProgram(ctx, cast(ubyte[]) [0xB0, 2, 0x39]);
        assert(ctx.zone2.points[2].curY == (refined ? 32 : 31));
        engine.runProgram(ctx, cast(ubyte[]) [0xB0, 2, 0x2F]);
        assert(ctx.zone2.points[2].curY == (refined ? 64 : 0));
    }
    assert(roundedMulDiv(1, 127, 4) == 32 && roundedMulDiv(-1, 127, 4) == -32);
    assert(roundedMulDiv(1, 127, -4) == -32 && roundedMulDiv(-1, 127, -4) == 32);
    assert(roundedMulDiv(5, 7, 0) == 0);

    // Subtracting already-quantized positions changes this ratio from
    // 23/555 to 12/278. Preserve it even when the reference point is a
    // rounded phantom point, rather than restoring the unrounded advance.
    auto engine = new TrueTypeHinter(null, 0, true, true, true);
    auto ctx = new Context(engine, null, null, 2048, 16);
    ctx.setVectors(0);
    const point = Pt(0, 12, 0, 12, 0, 12, false, false, true, 0, 23 * 1024);
    const reference = Pt(0, 278, 0, 278, 0, 278, false, false, true, 0, 555 * 1024);
    assert(ctx.interpolationOriginalDistance(point, reference, false) == -532 * 1024);
    assert(ctx.interpolationOriginalDistance(point, reference, true) == -266);
}

unittest
{
    assert(roundToGrid(32, 0) == 64 && roundToGrid(-32, 0) == -64);
    assert(roundToHalfGrid(48, 0) == 32 && roundToHalfGrid(-48, 0) == -32);
    assert(roundToHalfGrid(64, 0) == 96 && roundToHalfGrid(-64, 0) == -96);
    assert(roundToDoubleGrid(40, 0) == 32 && roundToDoubleGrid(-40, 0) == -32);
    assert(roundDownToGrid(-95, 0) == -64);
    assert(roundUpToGrid(-65, 0) == -128);
    assert(roundToGrid(20, 16) == 64 && roundToGrid(-20, 16) == -64);
    assert(roundToGrid(10, -50) == 0);
    foreach (distance; 1 .. 256)
    {
        assert(roundToGrid(-distance, 0) == -roundToGrid(distance, 0));
        assert(roundToHalfGrid(-distance, 0) == -roundToHalfGrid(distance, 0));
        assert(roundToDoubleGrid(-distance, 0) == -roundToDoubleGrid(distance, 0));
    }
}

unittest
{
    auto engine = new TrueTypeHinter(null);
    auto ctx = new Context(engine, [0L, 0L], [0L, 0L], 1024, 13);
    engine.runProgram(ctx, cast(ubyte[]) [0xB8, 0x1f, 0xff, 0x88]);
    assert(ctx.stack == [35L | (1L << 12)],
        "Grayscale hinting must not advertise ClearType capabilities");
    // A false branch must execute its ELSE body, including nested branches.
    engine.runProgram(ctx, cast(ubyte[]) [0xB0, 0, 0x58, 0xB0, 11,
        0x1B, 0xB0, 0, 0x58, 0xB0, 22, 0x1B, 0xB0, 33, 0x59, 0x59]);
    assert(ctx.stack == [33L]);
    engine.runProgram(ctx, cast(ubyte[]) [0xB0, 1, 0x58, 0xB0, 11,
        0x1B, 0xB0, 22, 0x59]);
    assert(ctx.stack == [11L]);
    engine.runProgram(ctx, cast(ubyte[]) [0xB0, 3, 0x1C, 0xB0, 11, 0xB0, 22]);
    assert(ctx.stack == [22L]);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 3, 1, 0x78, 0xB0, 11, 0xB0, 22]);
    assert(ctx.stack == [22L]);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 3, 0, 0x79, 0xB0, 11, 0xB0, 22]);
    assert(ctx.stack == [22L]);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 3, 0, 0x78, 0xB0, 11, 0xB0, 22]);
    assert(ctx.stack == [11L, 22L]);
    // Function 7 pushes 42. LOOPCALL consumes the function before the count.
    engine.runProgram(ctx, cast(ubyte[]) [0xB0, 7, 0x2C, 0xB0, 42, 0x2D,
        0xB1, 3, 7, 0x2A]);
    assert(ctx.stack == [42L, 42L, 42L]);
    // Store and CVT writes consume value before location.
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 1, 99, 0x42, 0xB0, 1, 0x43]);
    assert(ctx.storage[1] == 99 && ctx.stack == [99L]);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 1, 96, 0x44, 0xB0, 1, 0x45]);
    assert(ctx.cvt[1] == 96 && ctx.stack == [96L]);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 1, 128, 0x70]);
    assert(ctx.cvt[1] == 104);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 96, 128, 0x63]);
    assert(ctx.stack == [192L]);
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 192, 128, 0x62]);
    assert(ctx.stack == [96L]);
    // DELTA consumes each pair exactly once, including inactive ppem cases.
    engine.runProgram(ctx, cast(ubyte[]) [0xB3, 77, 0x48, 1, 1, 0x73]);
    assert(ctx.stack == [77L] && ctx.cvt[1] == 112);
    engine.runProgram(ctx, cast(ubyte[]) [0xB3, 77, 0x58, 1, 1, 0x73]);
    assert(ctx.stack == [77L] && ctx.cvt[1] == 112);
    ctx.pixelSize = 40;
    engine.runProgram(ctx, cast(ubyte[]) [0xB3, 77, 0x48, 1, 1, 0x73]);
    assert(ctx.stack == [77L] && ctx.cvt[1] == 112);
    // The original-distance vector follows an axis change as well.
    ctx.setVectors(0);
    assert(ctx.dualProject2(64, 128, 0, 0) == 128);
    ctx.setProjection(1);
    assert(ctx.dualProject2(64, 128, 0, 0) == 64);
    // Moving along a diagonal freedom vector still achieves the requested
    // distance along the horizontal projection vector.
    ctx.setFreedomVector(1, 1);
    ctx.zone0.points.length = 1;
    ctx.movePoint(ctx.zone0, 0, 64);
    assert(ctx.zone0.points[0].curX == 64 && ctx.zone0.points[0].curY == 64);
    ctx.setVectors(1);
    ctx.cvt[1] = 192;
    engine.runProgram(ctx, cast(ubyte[]) [0xB1, 0, 1, 0x3E]);
    assert(ctx.zone0.points[0].curX == 192, "MIAP must read CVT index before point");
    ctx.pixelSize = 13;
    engine.runProgram(ctx, cast(ubyte[]) [0xB3, 77, 0x48, 0, 1, 0x5D]);
    assert(ctx.stack == [77L] && ctx.zone0.points[0].curX == 200);
}

unittest
{
    // Garbage instructions must abort hinting cleanly.
    auto hinter = new TrueTypeHinter(cast(immutable(ubyte)[]) []);
    HintInput input;
    input.unitsPerEm = 2048;
    input.pixelSize = 16;
    input.xs = [0, 0, 500, 500];
    input.ys = [0, 700, 700, 0];
    input.onCurve = [true, true, true, true];
    input.contours = [3];
    input.lsb = 50;
    input.advance = 600;
    input.tsb = 0;
    input.vadvance = 700;
    bool threw = false;
    try
    {
        input.instructions = cast(ubyte[]) [0x40, 5, 1, 2, 3];
        hinter.hint(input);
    }
    catch (HintAbort)
    {
        threw = true;
    }
    assert(threw, "garbage instructions must abort hinting");

    // No instructions: the outline should pass through unchanged.
    threw = false;
    try
    {
        input.instructions = null;
        auto result = hinter.hint(input);
        assert(result.xs.length == 4, "hinted outline keeps point count");
        assert(result.xs26Dot6[2] == 250 && result.ys26Dot6[1] == 350,
            "Scaling must retain F26Dot6 coordinates at small sizes");
    }
    catch (Exception)
    {
        threw = true;
    }
    assert(!threw, "unhinted pass-through must succeed");

    // MDAP moves through ZP0; ZP2 must observe that same glyph point.
    input.instructions = cast(ubyte[]) [0xB0, 2, 0x2F];
    auto rounded = hinter.hint(input);
    assert(rounded.xs26Dot6[2] == 256, "Zone pointers must share glyph points");
    input.prep = cast(ubyte[]) [0x7A]; // ROFF in the size program.
    auto prepared = new TrueTypeHinter(null);
    assert(prepared.hint(input).xs26Dot6[2] == 250,
        "Glyphs inherit the size program's rounding state");
    input.prep = cast(ubyte[]) [0x7A, 0xB1, 2, 2, 0x8E];
    auto reset = new TrueTypeHinter(null);
    assert(reset.hint(input).xs26Dot6[2] == 256,
        "INSTCTRL selector 2 restores default graphics state for glyphs");
    input.prep = null;

    // A two-entry CVT contains signed 16-bit FWORDs, not one 32-bit value.
    ubyte[] font = new ubyte[32];
    font[5] = 1;
    font[12 .. 16] = cast(ubyte[]) ['c', 'v', 't', ' '];
    font[23] = 28;
    font[27] = 4;
    font[28 .. 32] = cast(ubyte[]) [0xff, 0x80, 0x01, 0x00];
    auto cvtHinter = new TrueTypeHinter(font.idup);
    input.unitsPerEm = 1024;
    input.instructions = null;
    cvtHinter.hint(input);
    assert(cvtHinter._cvt == [-128L, 256L]);
    assert(scaleDesignUnits(1024, 13, 2048) == 416);
    assert(scaleDesignUnits(-1024, 13, 2048) == -416);

    ubyte[] gaspFont = new ubyte[36];
    gaspFont[5] = 1;
    gaspFont[12 .. 16] = cast(ubyte[]) ['g', 'a', 's', 'p'];
    gaspFont[23] = 28; gaspFont[27] = 8;
    gaspFont[28 .. 36] = cast(ubyte[]) [0, 1, 0, 1, 0xff, 0xff, 0, 8];
    input.instructions = cast(ubyte[]) [0xB0, 2, 0x2F];
    auto noGridFit = new TrueTypeHinter(gaspFont.idup, 0, true);
    assert(noGridFit.hint(input).xs26Dot6[2] == 500,
        "Natural mode must respect a font's disabled gasp grid-fitting flag");
    assert(noGridFit._naturalSymmetric && !noGridFit._naturalGridFit);
}

unittest
{
    // A glyph-local definition must never leak to the next glyph.
    auto engine = new TrueTypeHinter(null);
    auto glyph = new Context(engine, null, null, 2048, 16, true);
    assert(glyph.fdefs.ptr is engine._fdefs.ptr && glyph.idefs.ptr is engine._idefs.ptr);
    engine.runProgram(glyph, cast(ubyte[]) [0xB0, 7, 0x2C, 0xB0, 42, 0x2D,
        0xB0, 7, 0x2B, 0xB0, 0x90, 0x89, 0x2D]);
    assert(glyph.pop() == 42 && glyph.fdefs[7].active && glyph.idefs[0x90].active);
    auto next = new Context(engine, null, null, 2048, 16, true);
    assert(!next.fdefs[7].active && !next.idefs[0x90].active);
}
