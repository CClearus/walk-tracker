import Toybox.Application;
import Toybox.Lang;
import Toybox.WatchUi;

class WalkApp extends Application.AppBase {

    private var _session as Session = new Session();

    function initialize() {
        AppBase.initialize();
    }

    // GPS starts as soon as the app opens, so it has a fix before you press START.
    function onStart(state as Dictionary?) as Void {
        _session.enableGps();
    }

    function onStop(state as Dictionary?) as Void {
        _session.disableGps();
    }

    function getInitialView() as [Views] or [Views, InputDelegates] {
        var view = new WalkView(_session);
        return [view, new WalkDelegate(_session, view)];
    }
}
