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
    private var _panda as BitmapResource? = null;   // the mascot's face for the coach line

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
        _by = h * 76 / 100;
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

    // Colours: black ground, lime for anything active, quiet greys for labels
    private const LIME = 0xA6E85F;
    private const TRACK = 0x16261B;   // ring track / dividers
    private const GREY = 0x8A9A8C;
    private const RED = 0xE5484D;
    private const AMBER = 0xE0B341;

    function onUpdate(dc as Dc) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var cx = w / 2;
        var cy = h / 2;
        var c = Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER;
        var lj = Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER;
        var st = _s.state;

        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();

        // Edge ring: a thin dark track; during a run a lime arc fills it once per km
        var rr = w / 2 - 5;
        dc.setPenWidth(5);
        dc.setColor(TRACK, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, rr);
        if (st == STATE_RECORDING || st == STATE_PAUSED) {
            var frac = (_s.track.distance.toNumber() % 1000) / 1000.0;
            if (frac > 0.005) {
                dc.setColor(st == STATE_PAUSED ? GREY : LIME, Graphics.COLOR_TRANSPARENT);
                dc.drawArc(cx, cy, rr, Graphics.ARC_CLOCKWISE, 90, 90 - frac * 360);
            }
        }
        dc.setPenWidth(1);

        // Status: two small dots, GPS and WEB (lime ok, amber weak, red missing)
        var q = _s.gpsQuality;
        var gpsColor = q >= Position.QUALITY_USABLE ? LIME : (q >= Position.QUALITY_POOR ? AMBER : RED);
        var ly = h * 15 / 100;
        dc.setColor(gpsColor, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx - 62, ly, 4);
        dc.setColor(GREY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx - 53, ly, Graphics.FONT_XTINY, "GPS", lj);
        dc.setColor(_s.online() ? LIME : RED, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx + 12, ly, 4);
        dc.setColor(GREY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx + 21, ly, Graphics.FONT_XTINY, "WEB", lj);

        // Time
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, h * 30 / 100, Graphics.FONT_NUMBER_MEDIUM, formatTime(_s.elapsedMs / 1000), c);

        // Distance: lime number, grey unit, centred together
        var kmText = (_s.track.distance / 1000.0).format("%.2f");
        var nw = dc.getTextWidthInPixels(kmText, Graphics.FONT_MEDIUM);
        var uw = dc.getTextWidthInPixels(" km", Graphics.FONT_XTINY);
        var dx = cx - (nw + uw) / 2;
        var dy = h * 44 / 100;
        dc.setColor(LIME, Graphics.COLOR_TRANSPARENT);
        dc.drawText(dx, dy, Graphics.FONT_MEDIUM, kmText, lj);
        dc.setColor(GREY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(dx + nw, dy + 4, Graphics.FONT_XTINY, " km", lj);

        // Heart rate | steps: two quiet columns with a hairline between
        var ry = h * 57 / 100;
        var lh = dc.getFontHeight(Graphics.FONT_XTINY);
        var vh = dc.getFontHeight(Graphics.FONT_SMALL);
        var hr = _s.hrNow;
        var steps = _s.steps();
        dc.setColor(TRACK, Graphics.COLOR_TRANSPARENT);
        dc.fillRectangle(cx, ry - vh / 2, 1, vh / 2 + lh + 2);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx - 56, ry, Graphics.FONT_SMALL, hr != null ? hr.toString() : "--", c);
        dc.drawText(cx + 56, ry, Graphics.FONT_SMALL, steps != null ? steps.toString() : "--", c);
        dc.setColor(GREY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx - 56, ry + vh / 2 + lh / 2 - 2, Graphics.FONT_XTINY, "BPM", c);
        dc.drawText(cx + 56, ry + vh / 2 + lh / 2 - 2, Graphics.FONT_XTINY, "STEPS", c);

        // Something to fix (no GPS, no phone, upload failed) gets one grey line; otherwise nothing
        var problem = statusText();
        if (problem != null) {
            dc.setColor(GREY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, h * 71 / 100, Graphics.FONT_XTINY, problem, c);
        }

        // Buttons: lime START, lime-outlined STOP; while paused a lime resume and an outlined stop
        if (st == STATE_PAUSED) {
            var r = _bh * 55 / 100;
            var y = _by + _bh / 2;
            var lx = cx - r - 12;
            var rx = cx + r + 12;
            dc.setColor(LIME, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(lx, y, r);
            dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
            dc.fillPolygon([[lx - r / 3 + 2, y - r / 2], [lx - r / 3 + 2, y + r / 2], [lx + r / 2 + 2, y]]);
            dc.setColor(LIME, Graphics.COLOR_TRANSPARENT);
            dc.setPenWidth(3);
            dc.drawCircle(rx, y, r - 1);
            dc.setPenWidth(1);
            var sq = r * 2 / 5;
            dc.fillRoundedRectangle(rx - sq, y - sq, sq * 2, sq * 2, 3);
            return;
        }
        if (st == STATE_RECORDING) {
            drawButton(dc, "STOP", LIME, true);
        } else if (st == STATE_SENDING) {
            drawButton(dc, "...", GREY, true);
        } else if (st == STATE_FAILED) {
            drawButton(dc, "RETRY", AMBER, true);
        } else {
            drawButton(dc, "START", LIME, false);
        }
    }

    // A pill: filled (black text) or outlined (text in the outline colour)
    private function drawButton(dc as Dc, label as String, color as Number, outline as Boolean) as Void {
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        if (outline) {
            dc.setPenWidth(3);
            dc.drawRoundedRectangle(_bx + 1, _by + 1, _bw - 2, _bh - 2, _bh / 2);
            dc.setPenWidth(1);
        } else {
            dc.fillRoundedRectangle(_bx, _by, _bw, _bh, _bh / 2);
            dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        }
        dc.drawText(_bx + _bw / 2, _by + _bh / 2, Graphics.FONT_SMALL, label,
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

    // Panda coach (hidden for now: onUpdate doesn't call it; load Rez.Drawables.Panda in onLayout to bring it back)
    private function drawCoach(dc as Dc, cx as Number, y as Number) as Void {
        var msg = statusText();
        var warn = msg != null;
        if (msg == null) {
            msg = coachText();
        }
        var tw = dc.getTextWidthInPixels(msg, Graphics.FONT_XTINY);
        var panda = _panda;
        var pw = panda != null ? panda.getWidth() : 0;
        var x = cx - (pw + 8 + tw) / 2;
        if (panda != null) {
            dc.drawBitmap(x, y - panda.getHeight() / 2, panda);
        }
        dc.setColor(warn ? Graphics.COLOR_LT_GRAY : 0xC6F55A, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x + pw + 8, y, Graphics.FONT_XTINY, msg, Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    // What the panda says when nothing needs fixing: cheers before, during and after a run
    private function coachText() as String {
        var st = _s.state;
        var t = System.getTimer() / 1000;
        if (st == STATE_RECORDING) {
            var at = _s.milestoneAt;
            if (at != null && System.getTimer() - at >= 0 && System.getTimer() - at < 10000) {
                return _s.milestoneKm + " km! Panda's proud!";
            }
            var run = ["You're doing great!", "Panda runs with you", "Keep that pace!"];
            return run[(t / 10) % run.size()];
        } else if (st == STATE_PAUSED) {
            return "Catch your breath...";
        } else if (st == STATE_SENT) {
            return "Great run! See you soon";
        }
        var idle = ["Let's run together!", "Panda's ready. You?", "One more run today?"];
        return idle[(t / 6) % idle.size()];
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
            return null;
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
