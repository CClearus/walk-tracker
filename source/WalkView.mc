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

        // GPS status
        var q = _s.gpsQuality;
        var gpsColor = Graphics.COLOR_RED;
        var gpsText = "GPS searching";
        if (q >= Position.QUALITY_USABLE) {
            gpsColor = Graphics.COLOR_GREEN;
            gpsText = "GPS ready";
        } else if (q >= Position.QUALITY_POOR) {
            gpsColor = Graphics.COLOR_YELLOW;
            gpsText = "GPS weak";
        }
        dc.setColor(gpsColor, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(cx - 62, h * 15 / 100, 6);
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx - 50, h * 15 / 100, Graphics.FONT_XTINY, gpsText, Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER);

        // Stopwatch
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, h * 32 / 100, Graphics.FONT_NUMBER_MEDIUM, formatTime(_s.elapsedMs / 1000), c);

        // Distance
        var km = _s.track.distance / 1000.0;
        dc.setColor(0x8FD19E, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, h * 50 / 100, Graphics.FONT_LARGE, km.format("%.2f") + " km", c);

        // Status line
        dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, h * 63 / 100, Graphics.FONT_XTINY, statusText(), c);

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

    private function statusText() as String {
        var st = _s.state;
        if (st == STATE_RECORDING) {
            return _s.track.count + " points";
        } else if (st == STATE_PAUSED) {
            return "Paused";
        } else if (st == STATE_SENDING) {
            return "Sending " + (_s.sentChunks + 1) + "/" + _s.totalChunks;
        } else if (st == STATE_SENT) {
            return "Sent to PC, memory freed";
        } else if (st == STATE_FAILED) {
            return "Send failed (" + _s.errorCode + ")";
        }
        return "Press START to walk";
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
