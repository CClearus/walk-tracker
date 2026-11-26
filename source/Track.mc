import Toybox.Lang;
import Toybox.Math;

// Memory-light GPS track.
// Each point is stored as 2 x int32 (latitude/longitude * 100000, ~1 m precision)
// packed into ONE pre-allocated ByteArray = 8 bytes per point.
// A normal Monkey C Array of Floats would cost several times more per value.
// Memory is bounded: when the buffer is full we drop every second point
// and double the minimum spacing, so a long walk never runs out of RAM.
class Track {

    const CAPACITY = 1500;                       // 1500 points x 8 B = 12 KB max
    private const SCALE = 100000.0d;
    private const DEG2RAD = 0.017453292519943295d;
    private const EARTH_R = 6371000.0d;

    private var _buf as ByteArray? = null;
    var count as Number = 0;
    var distance as Float = 0.0f;                // meters
    private var _minStep as Float = 8.0f;        // meters between stored points (filters GPS jitter)
    private var _lastLat as Number = 0;
    private var _lastLon as Number = 0;
    private var _lastMs as Number = 0;
    private const MAX_SPEED = 12.0f;             // m/s (43 km/h): faster jumps are GPS glitches
    private var _break as Boolean = false;       // next point starts a new segment (after a pause)

    function initialize() {
    }

    function begin() as Void {
        _buf = new [CAPACITY * 8]b;
        count = 0;
        distance = 0.0f;
        _minStep = 8.0f;
        _break = false;
    }

    // Called on resume: whatever distance was covered while paused is not counted.
    function breakSegment() as Void {
        _break = true;
    }

    // Free the memory (called after the walk was sent).
    function clear() as Void {
        _buf = null;
        count = 0;
    }

    // nowMs = System.getTimer(), used to reject impossible jumps from weak GPS fixes.
    function addPoint(latDeg as Double, lonDeg as Double, nowMs as Number) as Void {
        var buf = _buf;
        if (buf == null) {
            return;
        }
        var lat = (latDeg * SCALE).toNumber();
        var lon = (lonDeg * SCALE).toNumber();

        if (count > 0 && _break) {
            _break = false;                      // first fix after a pause: new anchor, no distance
        } else if (count > 0) {
            var d = metersBetween(_lastLat, _lastLon, lat, lon);
            if (d < _minStep) {
                return;                          // not moved enough: ignore (jitter)
            }
            var dt = nowMs - _lastMs;            // wrap-safe difference
            if (dt > 0 && d * 1000 > MAX_SPEED * dt) {
                return;                          // too fast to be real: GPS glitch
            }
            distance += d;
        }
        _lastMs = nowMs;
        if (count == CAPACITY) {
            decimate(buf);
        }
        write(buf, count, lat, lon);
        count++;
        _lastLat = lat;
        _lastLon = lon;
    }

    // Returns points [from, from+n) as a flat array: [lat0, lon0, lat1, lon1, ...] (ints, deg*1e5)
    function getChunk(from as Number, n as Number) as Array<Number> {
        var out = new Array<Number>[n * 2];
        var buf = _buf;
        if (buf == null) {
            return out;
        }
        for (var i = 0; i < n; i++) {
            var o = (from + i) * 8;
            out[i * 2] = read(buf, o);
            out[i * 2 + 1] = read(buf, o + 4);
        }
        return out;
    }

    // Keep every second point, halving memory use, and double the spacing from now on.
    private function decimate(buf as ByteArray) as Void {
        var keep = 0;
        for (var i = 0; i < count; i += 2) {
            var o = i * 8;
            write(buf, keep, read(buf, o), read(buf, o + 4));
            keep++;
        }
        count = keep;
        _minStep *= 2;
    }

    private function write(buf as ByteArray, idx as Number, lat as Number, lon as Number) as Void {
        var o = idx * 8;
        buf.encodeNumber(lat, Lang.NUMBER_FORMAT_SINT32, { :offset => o, :endianness => Lang.ENDIAN_LITTLE });
        buf.encodeNumber(lon, Lang.NUMBER_FORMAT_SINT32, { :offset => o + 4, :endianness => Lang.ENDIAN_LITTLE });
    }

    private function read(buf as ByteArray, offset as Number) as Number {
        return buf.decodeNumber(Lang.NUMBER_FORMAT_SINT32, { :offset => offset, :endianness => Lang.ENDIAN_LITTLE }) as Number;
    }

    // Equirectangular approximation: accurate for the short steps between GPS fixes.
    private function metersBetween(lat1 as Number, lon1 as Number, lat2 as Number, lon2 as Number) as Float {
        var k = DEG2RAD / SCALE;
        var x = (lon2 - lon1) * k * Math.cos((lat1 + lat2) * 0.5d * k);
        var y = (lat2 - lat1) * k;
        return (Math.sqrt(x * x + y * y) * EARTH_R).toFloat();
    }
}
