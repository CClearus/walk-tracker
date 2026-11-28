import Toybox.Lang;
import Toybox.Math;
import Toybox.Position;

// Simulator only (debug builds, i.e. run.bat): a made-up run so the simulator behaves like a watch
// on a real run, without loading a GPX file. Release builds (build-watch.bat, the real watch) leave
// this class out completely. It runs laps of an oval around Lumphini Park, Bangkok, at an easy pace
// that drifts a little, with a heart rate that climbs while running and settles when paused.
(:debug)
class SimRun {
    private const LAT0 = 13.7307d;          // oval centre
    private const LON0 = 100.5418d;
    private const RX = 420.0d;              // m, east-west half axis
    private const RY = 300.0d;              // m, north-south half axis

    var lat as Double = LAT0 + RY / 111320.0d;   // start on the north edge of the oval
    var lon as Double = LON0;
    var speed as Float = 0.0f;              // m/s
    var heading as Float = 0.0f;            // radians from north
    var hr as Number = 72;                  // bpm
    var steps as Number = 0;                // steps since the simulator app opened
    private var _stepF as Float = 0.0f;

    private var _angle as Double = 0.0d;    // position on the oval
    private var _hrF as Float = 72.0f;
    private var _t as Number = 0;

    function initialize() {
    }

    // One second of time. moving = recording (not paused).
    function tick(moving as Boolean) as Void {
        _t++;
        if (moving) {
            // 5'20"-6'20" per km, drifting slowly
            speed = (2.85f + 0.25f * Math.sin(_t / 37.0f).toFloat() + (Math.rand() % 11 - 5) / 100.0f).toFloat();
            var circ = 2.0d * Math.PI * Math.sqrt((RX * RX + RY * RY) / 2.0d);   // oval length (approx.)
            _angle += 2.0d * Math.PI * speed / circ;
            var x = RX * Math.sin(_angle);
            var y = RY * Math.cos(_angle);
            lat = LAT0 + y / 111320.0d;
            lon = LON0 + x / (111320.0d * Math.cos(LAT0 * Math.PI / 180.0d));
            // direction of travel = tangent of the oval
            heading = Math.atan2(RX * Math.cos(_angle), -RY * Math.sin(_angle)).toFloat();
            approach(148.0f + 10.0f * Math.sin(_t / 53.0f).toFloat(), 0.04f);
            _stepF += 2.8f;                 // ~168 steps a minute
            steps = _stepF.toNumber();
        } else {
            speed = 0.0f;
            approach(_t < 5 ? 72.0f : 95.0f, 0.03f);
        }
        hr = (_hrF + (Math.rand() % 5 - 2)).toNumber();
    }

    private function approach(target as Float, k as Float) as Void {
        _hrF = _hrF + (target - _hrF) * k;
    }

    function location() as Position.Location {
        return new Position.Location({ :latitude => lat, :longitude => lon, :format => :degrees });
    }
}
