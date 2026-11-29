import Toybox.Activity;
import Toybox.ActivityMonitor;
import Toybox.Application;
import Toybox.Attention;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.Position;
import Toybox.Sensor;
import Toybox.System;
import Toybox.Time;
import Toybox.Timer;
import Toybox.WatchUi;

// The server address comes from the app setting "Server URL" (resources/properties/properties.xml),
// editable on the phone in the Connect IQ app without reinstalling. A real watch reaches the internet
// only through the Garmin Connect app on the phone (Bluetooth) and needs an HTTPS address.
const DEFAULT_SERVER = "http://127.0.0.1:8765";

function serverUrl() as String {
    var v = Application.Properties.getValue("serverUrl");
    if (v instanceof String && v.length() > 7) {
        var last = v.substring(v.length() - 1, v.length());
        var trimmed = v.substring(0, v.length() - 1);
        if (last != null && last.equals("/") && trimmed != null) {
            return trimmed;                      // drop a trailing slash
        }
        return v;
    }
    return DEFAULT_SERVER;
}

// Request options with the secret key (setting "Key"); the cloud relay refuses requests without it.
function jsonPostOptions() as {
        :method as Communications.HttpRequestMethod,
        :headers as Dictionary,
        :responseType as Communications.HttpResponseContentType } {
    var headers = { "Content-Type" => Communications.REQUEST_CONTENT_TYPE_JSON } as Dictionary<Object, Object>;
    var key = Application.Properties.getValue("apiKey");
    if (key instanceof String && key.length() > 0) {
        headers["X-Key"] = key;
    }
    return {
        :method => Communications.HTTP_REQUEST_METHOD_POST,
        :headers => headers,
        :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
    };
}

enum {
    STATE_IDLE,
    STATE_RECORDING,
    STATE_PAUSED,
    STATE_SENDING,
    STATE_SENT,
    STATE_FAILED
}

// Holds the walk state: stopwatch, GPS, track, connection to the website and final upload.
class Session {

    private const CHUNK = 100;                   // points per upload request (keeps each request small)
    private const LIVE_EVERY = 3;                // s between live updates while walking
    private const HELLO_EVERY = 4;               // s between "watch is here" signals while the app is open
    private const NET_STALE = 15000;             // ms without a good reply before "Web" turns red

    var state as Number = STATE_IDLE;
    var gpsQuality as Number = Position.QUALITY_NOT_AVAILABLE;
    var track as Track = new Track();
    var elapsedMs as Number = 0;
    var sentChunks as Number = 0;
    var totalChunks as Number = 0;
    var errorCode as Number = 0;
    var netCode as Number = 0;                   // last reply code from the server (-104 = no phone)
    var hrNow as Number? = null;                 // heart rate now (bpm)
    var hrBars as Array<Number> = [] as Array<Number>;   // average bpm of the last 8 x 15 s, oldest first
    private const HR_BUCKET = 15;                // s per bar
    private const HR_BARS = 8;
    private var _hrSum as Number = 0;
    var milestoneKm as Number = 0;               // last full km reached in this run
    var milestoneAt as Number? = null;           // getTimer() when it was reached (the coach says it for a while)
    private var _hrN as Number = 0;

    private var _accumMs as Number = 0;          // walking time before the current (unpaused) segment
    private var _segStart as Number = 0;         // getTimer() when the current segment started
    private var _startEpoch as Number = 0;
    private var _timer as Timer.Timer? = null;
    private var _lastPress as Number? = null;
    private var _lastNetOk as Number? = null;    // getTimer() of the last good reply

    // Latest GPS fix, only kept for the live update (nothing is stored per update)
    private var _pos as Position.Location? = null;
    private var _speed as Float? = null;
    private var _heading as Float? = null;       // radians, direction of travel from GPS
    private var _ticks as Number = 0;
    private var _netBusy as Boolean = false;
    (:debug) private var _sim as Object? = null; // simulator builds: the made-up run (SimRun)

    function initialize() {
        simInit();
    }

    // ---- Simulator run (debug builds only; release builds get the empty versions below) ----
    (:debug)
    private function simInit() as Void {
        _sim = new SimRun();
        gpsQuality = Position.QUALITY_GOOD;
    }
    (:debug)
    private function simActive() as Boolean {
        return _sim != null;
    }
    // One second of the made-up run: position, speed, heading go through the same path as real GPS.
    (:debug)
    private function simTick() as Void {
        var sim = _sim as SimRun;
        sim.tick(state == STATE_RECORDING);
        gpsQuality = Position.QUALITY_GOOD;
        if (state == STATE_RECORDING) {
            _pos = sim.location();
            _speed = sim.speed;
            _heading = sim.heading;
            track.addPoint(sim.lat, sim.lon, System.getTimer());
        }
    }
    (:debug)
    private function simHeartRate() as Number? {
        return (_sim as SimRun).hr;
    }
    (:debug)
    private function simSteps() as Number? {
        return (_sim as SimRun).steps;
    }
    (:release)
    private function simInit() as Void {
    }
    (:release)
    private function simActive() as Boolean {
        return false;
    }
    (:release)
    private function simTick() as Void {
    }
    (:release)
    private function simHeartRate() as Number? {
        return null;
    }
    (:release)
    private function simSteps() as Number? {
        return null;
    }

    // ---- App open / close ------------------------------------------------------

    // Called when the app opens: GPS on, and one 1-second timer for the clock and the website link.
    function open() as Void {
        enableGps();
        Sensor.setEnabledSensors([Sensor.SENSOR_HEARTRATE]);   // live heart rate for the website, before and during a walk
        var t = new Timer.Timer();
        t.start(method(:onTick), 1000, true);
        _timer = t;
        sendHello();
    }

    function close() as Void {
        var t = _timer;
        if (t != null) {
            t.stop();
            _timer = null;
        }
        Position.enableLocationEvents(Position.LOCATION_DISABLE, method(:onPosition));
        Sensor.setEnabledSensors([]);
    }

    // Today's steps, as counted by the watch itself.
    function steps() as Number? {
        if (simActive()) {
            return simSteps();
        }
        var info = ActivityMonitor.getInfo();
        return info != null ? info.steps : null;
    }

    // Wrist heart rate (bpm) or null: the sensor reading, else the activity's value.
    private function readHeartRate() as Number? {
        if (simActive()) {
            return simHeartRate();
        }
        var s = Sensor.getInfo();
        if (s has :heartRate && s.heartRate != null) {
            return s.heartRate;
        }
        var info = Activity.getActivityInfo();
        return info != null ? info.currentHeartRate : null;
    }

    // ---- GPS -------------------------------------------------------------

    // Use every satellite system the watch has (multi-band if possible): a much faster first fix
    // than GPS alone. Older devices fall back to the simple call.
    private function enableGps() as Void {
        if (Position has :hasConfigurationSupport) {
            var configs = [
                Position.CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1_L5,
                Position.CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1,
                Position.CONFIGURATION_GPS_GALILEO,
                Position.CONFIGURATION_GPS
            ];
            for (var i = 0; i < configs.size(); i++) {
                if (Position.hasConfigurationSupport(configs[i])) {
                    Position.enableLocationEvents({
                        :acquisitionType => Position.LOCATION_CONTINUOUS,
                        :configuration => configs[i]
                    }, method(:onPosition));
                    return;
                }
            }
        }
        Position.enableLocationEvents(Position.LOCATION_CONTINUOUS, method(:onPosition));
    }

    function onPosition(info as Position.Info) as Void {
        if (simActive()) {
            return;                              // the simulator run supplies the position
        }
        gpsQuality = info.accuracy;
        // Accept POOR fixes too (the simulator's GPX playback and weak real signals report POOR);
        // Track filters jitter (min 8 m step) and glitches (max speed).
        if (state == STATE_RECORDING && info.accuracy >= Position.QUALITY_POOR) {
            var pos = info.position;
            if (pos != null) {
                _pos = pos;
                _speed = info.speed;
                _heading = info.heading;
                var deg = pos.toDegrees();
                track.addPoint(deg[0], deg[1], System.getTimer());
            }
        }
        WatchUi.requestUpdate();
    }

    function gpsReady() as Boolean {
        return gpsQuality >= Position.QUALITY_POOR;
    }

    // True when the server answered recently (needs the phone's Garmin Connect app + internet).
    function online() as Boolean {
        var t = _lastNetOk;
        if (t == null) {
            return false;
        }
        var age = System.getTimer() - t;
        return age >= 0 && age < NET_STALE;
    }

    // ---- Buttons -------------------------------------------------------------

    // Main button: START -> STOP -> (sending) -> START again. RESUME when paused, RETRY if the upload failed.
    function onButton() as Void {
        if (debounced()) {
            return;
        }
        if (state == STATE_RECORDING) {
            stop();
        } else if (state == STATE_PAUSED) {
            resume();
        } else if (state == STATE_FAILED) {
            upload();
        } else if (state != STATE_SENDING) {
            start();
        }
    }

    // Second button, only shown while paused.
    function onStopButton() as Void {
        if (!debounced() && state == STATE_PAUSED) {
            stop();
        }
    }

    // Debounce accidental double taps. getTimer() can be negative (it wraps after ~25 days
    // of uptime), so compare differences only, and never block the very first press.
    private function debounced() as Boolean {
        var now = System.getTimer();
        var last = _lastPress;
        if (last != null && now - last >= 0 && now - last < 700) {
            return true;
        }
        _lastPress = now;
        return false;
    }

    function isBusy() as Boolean {
        return state == STATE_RECORDING || state == STATE_PAUSED || state == STATE_SENDING;
    }

    // ---- Walk ----------------------------------------------------------------

    private function start() as Void {
        track.begin();
        elapsedMs = 0;
        _ticks = 0;
        _pos = null;
        _speed = null;
        _accumMs = 0;
        _segStart = System.getTimer();
        _startEpoch = Time.now().value();
        milestoneKm = 0;
        milestoneAt = null;
        state = STATE_RECORDING;
        buzz();
        _netBusy = false;                        // the first live update goes out right away
        sendLive();
        WatchUi.requestUpdate();
    }

    function onTick() as Void {
        if (simActive()) {
            simTick();
        }
        // heart rate for the watch screen: the value now and one bar per 15 s
        var hr = readHeartRate();
        hrNow = hr;
        if (hr != null && hr > 0) {
            _hrSum += hr;
            _hrN++;
        }
        if (state == STATE_RECORDING) {
            var fullKm = (track.distance / 1000).toNumber();
            if (fullKm > milestoneKm) {
                milestoneKm = fullKm;
                milestoneAt = System.getTimer();
                buzz();
            }
        }
        if (_ticks % HR_BUCKET == HR_BUCKET - 1 && _hrN > 0) {
            hrBars.add(_hrSum / _hrN);
            if (hrBars.size() > HR_BARS) {
                hrBars = hrBars.slice(1, null);
            }
            _hrSum = 0;
            _hrN = 0;
        }
        updateElapsed();
        _ticks++;
        if (state == STATE_RECORDING || state == STATE_PAUSED) {
            if (_ticks % LIVE_EVERY == 0) {
                sendLive();                      // keeps going while paused: remote RESUME/STOP still arrive
            }
        } else if (state != STATE_SENDING && _ticks % HELLO_EVERY == 0) {
            sendHello();
        }
        WatchUi.requestUpdate();
    }

    private function updateElapsed() as Void {
        if (state == STATE_RECORDING) {
            elapsedMs = _accumMs + (System.getTimer() - _segStart);
        }
    }

    private function pause() as Void {
        updateElapsed();
        _accumMs = elapsedMs;
        state = STATE_PAUSED;
        _speed = 0.0f;
        buzz();
        sendLive();
        WatchUi.requestUpdate();
    }

    private function resume() as Void {
        _segStart = System.getTimer();
        state = STATE_RECORDING;
        track.breakSegment();
        buzz();
        sendLive();
        WatchUi.requestUpdate();
    }

    private function stop() as Void {
        updateElapsed();
        _pos = null;
        buzz();
        sentChunks = 0;
        totalChunks = (track.count + CHUNK - 1) / CHUNK;
        if (totalChunks == 0) {
            totalChunks = 1;                     // still send the summary (time) even without GPS points
        }
        upload();
    }

    // ---- Link to the website ------------------------------------------------------

    // While the app is open and not walking: a tiny "watch is here" signal, so the website can show
    // the watch as connected (with its GPS state) and enable its START button.
    private function sendHello() as Void {
        if (_netBusy) {
            return;
        }
        var params = {
            "gps" => gpsQuality,
            "state" => state,
            "bat" => System.getSystemStats().battery.toNumber()
        } as Dictionary<Object, Object>;
        var hr = readHeartRate();
        if (hr != null) {
            params["hr"] = hr;
        }
        var st = steps();
        if (st != null) {
            params["steps"] = st;
        }
        _netBusy = true;
        Communications.makeWebRequest(serverUrl() + "/api/hello", params, jsonPostOptions(), method(:onNetResponse));
    }

    // While walking: position + totals. Skipped if the previous request hasn't answered yet,
    // so requests never pile up when the connection is slow.
    private function sendLive() as Void {
        if (_netBusy) {
            return;
        }
        var params = {
            "id" => _startEpoch,
            "t" => elapsedMs / 1000,
            "dist" => track.distance.toNumber(),
            "paused" => state == STATE_PAUSED ? 1 : 0,
            "gps" => gpsQuality,
            "bat" => System.getSystemStats().battery.toNumber()
        } as Dictionary<Object, Object>;
        var pos = _pos;
        if (pos != null) {
            var deg = pos.toDegrees();
            params["lat"] = (deg[0] * 100000).toNumber();
            params["lon"] = (deg[1] * 100000).toNumber();
        }
        var spd = _speed;
        if (spd != null) {
            params["spd"] = spd;
        }
        var hdg = _heading;
        if (hdg != null) {
            params["hdg"] = ((hdg * 57.29578f).toNumber() + 360) % 360;   // degrees from north
        }
        var hr = readHeartRate();
        if (hr != null) {
            params["hr"] = hr;
        }
        var st = steps();
        if (st != null) {
            params["steps"] = st;
        }
        _netBusy = true;
        Communications.makeWebRequest(serverUrl() + "/api/live", params, jsonPostOptions(), method(:onNetResponse));
    }

    // Errors are only shown (the next signal just tries again). A reply can carry a command from
    // the website: start (when idle), pause, resume, stop.
    function onNetResponse(code as Number, data as Dictionary or String or Null) as Void {
        _netBusy = false;
        netCode = code;
        if (code != 200) {
            WatchUi.requestUpdate();
            return;
        }
        _lastNetOk = System.getTimer();
        if (!(data instanceof Dictionary)) {
            return;
        }
        var cmd = data["cmd"];
        if (!(cmd instanceof String)) {
            return;
        }
        if (cmd.equals("start") && (state == STATE_IDLE || state == STATE_SENT)) {
            start();
        } else if (cmd.equals("pause") && state == STATE_RECORDING) {
            pause();
        } else if (cmd.equals("resume") && state == STATE_PAUSED) {
            resume();
        } else if (cmd.equals("stop") && (state == STATE_RECORDING || state == STATE_PAUSED)) {
            stop();
        }
        WatchUi.requestUpdate();
    }

    // ---- Final upload --------------------------------------------------------

    private function upload() as Void {
        state = STATE_SENDING;
        WatchUi.requestUpdate();
        sendNext();
    }

    private function sendNext() as Void {
        var from = sentChunks * CHUNK;
        var n = track.count - from;
        if (n > CHUNK) {
            n = CHUNK;
        }
        if (n < 0) {
            n = 0;
        }
        var params = {
            "id" => _startEpoch,
            "seq" => sentChunks,
            "total" => totalChunks,
            "start" => _startEpoch,
            "dur" => elapsedMs / 1000,
            "dist" => track.distance.toNumber(),
            "pts" => track.getChunk(from, n)
        };
        Communications.makeWebRequest(serverUrl() + "/api/walk", params, jsonPostOptions(), method(:onResponse));
    }

    function onResponse(code as Number, data as Dictionary or String or Null) as Void {
        netCode = code;
        if (code == 200) {
            _lastNetOk = System.getTimer();
            sentChunks++;
            if (sentChunks < totalChunks) {
                sendNext();
                WatchUi.requestUpdate();
                return;
            }
            track.clear();                       // everything is on the server: free the watch memory
            state = STATE_SENT;
        } else {
            errorCode = code;                    // keep the track so RETRY can resume
            state = STATE_FAILED;
        }
        WatchUi.requestUpdate();
    }

    private function buzz() as Void {
        if (Attention has :vibrate) {
            Attention.vibrate([new Attention.VibeProfile(60, 200)]);
        }
    }
}
