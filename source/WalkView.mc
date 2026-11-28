import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Position;
import Toybox.WatchUi;

class WalkView extends WatchUi.View {

    private var _s as Session;
    // Button bounds, computed once in onLayout
    private var _bx as Number = 0;
    private var _by as Number = 0;
    private var _bw as Number = 0;
    private var _bh as Number = 0;

    function initialize(session as Session) {
        View.initialize();
        _s = session;
    }

    function onLayout(dc as Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        _bw = w * 42 / 100;
        _bh = h * 14 / 100;
        _bx = (w - _bw) / 2;
        _by = h * 74 / 100;
    }

    // 0 = nothing, 1 = main button, 2 = STOP (only exists while paused). Generous touch area.
    function hitButton(x as Number, y as Number) as Number {
        if (y < _by - 20 || y > _by + _bh + 20) {
            return 0;
        }
        if (_s.state == STATE_PAUSED) {
            var cx = _bx + _bw / 2;
            var reach = _bh * 2 + 30;
            if (x >= cx - reach && x < cx) {
                return 1;                        // left circle: resume
            }
            return (x >= cx && x <= cx + reach) ? 2 : 0;   // right circle: stop
        }
        return (x >= _bx - 20 && x <= _bx + _bw + 20) ? 1 : 0;
    }

    function onUpdate(dc as Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var cx = w / 2;
        var c = Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER;

        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();

        // Two status lights: GPS (red searching / yellow weak / green good) and Web (green = the
        // server answered through the phone recently, red = no phone / no internet)
        var q = _s.gpsQuality;
        var gpsColor = Graphics.COLOR_RED;
        if (q >= Position.QUALITY_USABLE) {
            gpsColor = Graphics.COLOR_GREEN;
        } else if (q >= Position.QUALITY_POOR) {
            gpsColor = Graphics.COLOR_YELLOW;
        }
        var ly = h * 15 / 100;
        var lj = Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER;
        dc.setColor(gpsColor, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx - 78, ly, 6);
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx - 66, ly, Graphics.FONT_XTINY, "GPS", lj);
        dc.setColor(_s.online() ? Graphics.COLOR_GREEN : Graphics.COLOR_RED, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx + 14, ly, 6);
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx + 26, ly, Graphics.FONT_XTINY, "Web", lj);

        // Stopwatch
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, h * 28 / 100, Graphics.FONT_NUMBER_MEDIUM, formatTime(_s.elapsedMs / 1000), c);

        // Distance
        var km = _s.track.distance / 1000.0;
        dc.setColor(0x8FD19E, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, h * 42 / 100, Graphics.FONT_MEDIUM, km.format("%.2f") + " km", c);

        // Heart rate and today's steps, icon + number, like the watch's own screens
        var ry = h * 52 / 100;
        drawHeart(dc, cx - 84, ry);
        var hr = _s.hrNow;
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx - 70, ry, Graphics.FONT_SMALL, hr != null ? hr.toString() : "--", lj);
        drawSteps(dc, cx + 10, ry);
        var steps = _s.steps();
        dc.drawText(cx + 26, ry, Graphics.FONT_SMALL, steps != null ? steps.toString() : "--", lj);

        // A problem to explain takes the line; otherwise the heart-rate bars (last 2 minutes)
        var problem = statusText();
        if (problem != null) {
            dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, h * 63 / 100, Graphics.FONT_XTINY, problem, c);
        } else {
            drawHrBars(dc, cx, h * 57 / 100, h * 69 / 100);
        }

        // Buttons (colours match the website: green go, peach stop)
        var st = _s.state;
        if (st == STATE_PAUSED) {
            // Two round icon buttons, like the website: green play (resume), peach square (stop)
            var r = _bh * 55 / 100;
            var y = _by + _bh / 2;
            var lx = cx - r - 12;
            var rx = cx + r + 12;
            dc.setColor(0x2E7D4F, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(lx, y, r);
            dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            dc.fillPolygon([[lx - r / 3 + 2, y - r / 2], [lx - r / 3 + 2, y + r / 2], [lx + r / 2 + 2, y]]);
            dc.setColor(0xDBA383, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(rx, y, r);
            var sq = r * 2 / 5;
            dc.setColor(0x1F3B2C, Graphics.COLOR_TRANSPARENT);
            dc.fillRoundedRectangle(rx - sq, y - sq, sq * 2, sq * 2, 4);
            return;
        }
        var label = "START";
        var color = 0x2E7D4F;
        var textColor = Graphics.COLOR_WHITE;
        if (st == STATE_RECORDING) {
            label = "STOP";
            color = 0xDBA383;
            textColor = 0x1F3B2C;
        } else if (st == STATE_SENDING) {
            label = "...";
            color = Graphics.COLOR_DK_GRAY;
        } else if (st == STATE_FAILED) {
            label = "RETRY";
            color = 0xE08A00;
        }
        drawButton(dc, _bx, _bw, label, color, textColor);
    }

    private function drawButton(dc as Dc, x as Number, w as Number, label as String, color as Number, textColor as Number) as Void {
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(x, _by, w, _bh, _bh / 2);
        dc.setColor(textColor, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x + w / 2, _by + _bh / 2, Graphics.FONT_SMALL, label,
            Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    // Heart: two circles and a point
    private function drawHeart(dc as Dc, x as Number, y as Number) as Void {
        dc.setColor(0xE5484D, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(x - 4, y - 2, 5);
        dc.fillCircle(x + 4, y - 2, 5);
        dc.fillPolygon([[x - 9, y], [x + 9, y], [x, y + 9]]);
    }

    // Steps: two footprints
    private function drawSteps(dc as Dc, x as Number, y as Number) as Void {
        dc.setColor(0x8FD19E, Graphics.COLOR_TRANSPARENT);
        dc.fillEllipse(x - 4, y + 1, 3, 6);
        dc.fillEllipse(x + 4, y - 3, 3, 6);
    }

    // Heart-rate bars: rounded, olive, the newest one bright lime (same look as the website)
    private function drawHrBars(dc as Dc, cx as Number, top as Number, bottom as Number) as Void {
        var bars = _s.hrBars;
        var n = 8;
        var bw = 14;
        var gap = 8;
        var x0 = cx - (n * bw + (n - 1) * gap) / 2;
        var lo = 999;
        var hi = 0;
        for (var i = 0; i < bars.size(); i++) {
            if (bars[i] < lo) { lo = bars[i]; }
            if (bars[i] > hi) { hi = bars[i]; }
        }
        lo -= 12;
        var span = hi - lo > 0 ? hi - lo : 1;
        var room = bottom - top;
        var empty = n - bars.size();
        for (var i = 0; i < n; i++) {
            var x = x0 + i * (bw + gap);
            if (i < empty) {
                dc.setColor(0x26331C, Graphics.COLOR_TRANSPARENT);   // no data yet
                dc.fillRoundedRectangle(x, bottom - bw, bw, bw, bw / 2);
                continue;
            }
            var v = bars[i - empty];
            var bh = bw + (v - lo) * (room - bw) / span;
            dc.setColor(i == n - 1 ? 0xC6F55A : 0x6E8F3A, Graphics.COLOR_TRANSPARENT);
            dc.fillRoundedRectangle(x, bottom - bh, bw, bh, bw / 2);
        }
    }

    // A line explaining what is going on, or null when all is well (the bars show instead)
    private function statusText() as String? {
        var st = _s.state;
        if (st == STATE_RECORDING) {
            return _s.gpsReady() ? null : "Waiting for GPS...";
        } else if (st == STATE_PAUSED) {
            return "Paused";
        } else if (st == STATE_SENDING) {
            return "Sending " + (_s.sentChunks + 1) + "/" + _s.totalChunks;
        } else if (st == STATE_SENT) {
            return "Saved, memory freed";
        } else if (st == STATE_FAILED) {
            return netProblem(_s.errorCode) + " - RETRY";
        }
        if (!_s.gpsReady()) {
            return "Go outside for GPS";
        }
        if (!_s.online()) {
            return netProblem(_s.netCode);
        }
        return null;
    }

    // Short explanation of a web request result code.
    private function netProblem(code as Number) as String {
        if (code == 0) {
            return "Connecting...";
        } else if (code == -104) {
            return "No phone: open Garmin Connect";   // BLE_CONNECTION_UNAVAILABLE
        } else if (code == 401) {
            return "Wrong key (settings)";
        } else if (code == -2 || code == -300) {
            return "Phone has no internet";
        }
        return "Web error " + code;
    }

    private function formatTime(sec as Number) as String {
        var hh = sec / 3600;
        var mm = (sec / 60) % 60;
        var ss = sec % 60;
        if (hh > 0) {
            return hh + ":" + mm.format("%02d") + ":" + ss.format("%02d");
        }
        return mm.format("%02d") + ":" + ss.format("%02d");
    }
}

class WalkDelegate extends WatchUi.BehaviorDelegate {

    private var _s as Session;
    private var _view as WalkView;

    function initialize(session as Session, view as WalkView) {
        BehaviorDelegate.initialize();
        _s = session;
        _view = view;
    }

    // Touch: only the on-screen button reacts, so a wrist bump can't stop the walk.
    function onTap(evt as ClickEvent) as Boolean {
        var xy = evt.getCoordinates();
        var b = _view.hitButton(xy[0], xy[1]);
        if (b == 1) {
            _s.onButton();
        } else if (b == 2) {
            _s.onStopButton();
        }
        return true;
    }

    // Physical START (top) button
    function onKey(evt as KeyEvent) as Boolean {
        if (evt.getKey() == WatchUi.KEY_ENTER) {
            _s.onButton();
            return true;
        }
        return false;
    }

    // Don't let BACK quit the app while walking or sending (data would be lost).
    function onBack() as Boolean {
        return _s.isBusy();
    }
}
