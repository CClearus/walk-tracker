import Toybox.Application;
import Toybox.Lang;
import Toybox.WatchUi;

class WalkApp extends Application.AppBase {

    private var _session as Session = new Session();

    function initialize() {
        AppBase.initialize();
    }

    // GPS and the website link start as soon as the app opens, so the watch has a fix (and the
    // website shows it as connected) before you press START.
    function onStart(state as Dictionary?) as Void {
        _session.open();
    }

    function onStop(state as Dictionary?) as Void {
        _session.close();
    }

    function getInitialView() as [Views] or [Views, InputDelegates] {
        var view = new WalkView(_session);
        return [view, new WalkDelegate(_session, view)];
    }
}
