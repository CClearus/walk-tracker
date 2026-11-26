import Toybox.Activity;
import Toybox.Application;
import Toybox.Attention;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.Position;
import Toybox.System;
import Toybox.Time;
import Toybox.Timer;
import Toybox.WatchUi;

// The PC server address comes from the app setting "Server URL" (resources/properties.xml),
// editable on the phone in the Connect IQ / Garmin Connect app without reinstalling.
// Default http://127.0.0.1:8765 = server.py on this PC, for the simulator. A real watch talks
// through your phone and needs a public HTTPS address (tunnel.bat), see README.md.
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

// Holds the walk state: stopwatch, GPS, track, live updates and final upload.
class Session {

    private const CHUNK = 100;                   // points per upload request (keeps each request small)
    private const LIVE_EVERY = 3;                // seconds between live updates to the website

    var state as Number = STATE_IDLE;
    var gpsQuality as Number = Position.QUALITY_NOT_AVAILABLE;
    var track as Track = new Track();
    var elapsedMs as Number = 0;
    var sentChunks as Number = 0;
    var totalChunks as Number = 0;
    var errorCode as Number = 0;

    private var _accumMs as Number = 0;          // walking time before the current (unpaused) segment
    private var _segStart as Number = 0;         // getTimer() when the current segment started
    private var _startEpoch as Number = 0;
    private var _timer as Timer.Timer? = null;
    private var _lastPress as Number? = null;

    // Latest GPS fix, only kept for the live update (nothing is stored per update)
    private var _pos as Position.Location? = null;
    private var _speed as Float? = null;
    private var _heading as Float? = null;       // radians, direction of travel from GPS
    private var _ticks as Number = 0;
    private var _liveBusy as Boolean = false;

    function initialize() {
    }

    // ---- GPS -------------------------------------------------------------

    function enableGps() as Void {
        Position.enableLocationEvents(Position.LOCATION_CONTINUOUS, method(:onPosition));
    }

    function disableGps() as Void {
        Position.enableLocationEvents(Position.LOCATION_DISABLE, method(:onPosition));
    }

    function onPosition(info as Position.Info) as Void {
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

    // ---- Start / stop ------------------------------------------------------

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

    private function start() as Void {
        track.begin();
        elapsedMs = 0;
        _ticks = 0;
        _pos = null;
        _speed = null;
        _accumMs = 0;
        _segStart = System.getTimer();
        _startEpoch = Time.now().value();
        state = STATE_RECORDING;
        var t = new Timer.Timer();
        t.start(method(:onTick), 1000, true);
        _timer = t;
        buzz();
        sendLive();
        WatchUi.requestUpdate();
    }

    // Keeps running while paused, so live updates (and remote RESUME/STOP) keep flowing.
    function onTick() as Void {
        updateElapsed();
        _ticks++;
        if (_ticks % LIVE_EVERY == 0) {
            sendLive();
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
        var t = _timer;
        if (t != null) {
            t.stop();
            _timer = null;
        }
        _pos = null;
        buzz();
        sentChunks = 0;
        totalChunks = (track.count + CHUNK - 1) / CHUNK;
        if (totalChunks == 0) {
            totalChunks = 1;                     // still send the summary (time) even without GPS points
        }
        upload();
    }

    // ---- Live updates (while recording) -------------------------------------

    // A tiny request: position + totals. Skipped if the previous one hasn't answered yet,
    // so requests never pile up when the connection is slow.
    private function sendLive() as Void {
        if (_liveBusy) {
            return;
        }
        var params = {
            "id" => _startEpoch,
            "t" => elapsedMs / 1000,
            "dist" => track.distance.toNumber(),
            "paused" => state == STATE_PAUSED ? 1 : 0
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
        var info = Activity.getActivityInfo();
        if (info != null) {
            var hr = info.currentHeartRate;
            if (hr != null) {
                params["hr"] = hr;
            }
        }
        _liveBusy = true;
        Communications.makeWebRequest(serverUrl() + "/api/live", params, jsonPostOptions(), method(:onLiveResponse));
    }

    // Errors are ignored: the next update just tries again.
    // The reply can carry a command from the website's pause / stop buttons.
    function onLiveResponse(code as Number, data as Dictionary or String or Null) as Void {
        _liveBusy = false;
        if (code != 200 || !(data instanceof Dictionary)) {
            return;
        }
        var cmd = data["cmd"];
        if (!(cmd instanceof String)) {
            return;
        }
        if (cmd.equals("pause") && state == STATE_RECORDING) {
            pause();
        } else if (cmd.equals("resume") && state == STATE_PAUSED) {
            resume();
        } else if (cmd.equals("stop") && (state == STATE_RECORDING || state == STATE_PAUSED)) {
            stop();
        }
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
        if (code == 200) {
            sentChunks++;
            if (sentChunks < totalChunks) {
                sendNext();
                WatchUi.requestUpdate();
                return;
            }
            track.clear();                       // everything is on the PC: free the watch memory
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
