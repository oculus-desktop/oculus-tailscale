/* Captive portals (hotel, airport and café Wi-Fi) cannot be signed in to through an exit node: the portal only answers
 * on the local network. While the network reports a portal the exit node is switched off, so the sign-in page opens
 * (the panel launches the captive assistant for it), and it is switched back on once the network is fully online. */
public class Tailscale.Captive : Object {
    private unowned GLib.Application app;
    private unowned Controller controller;

    public Captive (GLib.Application app, Controller controller) {
        this.app = app;
        this.controller = controller;

        var monitor = NetworkMonitor.get_default ();
        monitor.notify["connectivity"].connect (check);
        // Handles a restart (or crash) while an exit node was paused.
        controller.notify["state"].connect (check);
        check ();
    }

    private void check () {
        var connectivity = NetworkMonitor.get_default ().connectivity;
        if (connectivity == NetworkConnectivity.PORTAL && controller.exit_node != "") {
            pause.begin ();
        } else if (connectivity == NetworkConnectivity.FULL && controller.exit_node_paused) {
            resume.begin ();
        }
    }

    private async void pause () {
        try {
            yield controller.pause_exit_node ();

            // The panel starts the assistant as soon as the portal is detected, which can be a moment before the exit
            // node is off, and the assistant quits when its first page fails to load. Starting it again now is
            // harmless when it is still running (it only has one window) and recovers that case.
            var assistant = new DesktopAppInfo ("com.oculusdesktop.capnet-assist.desktop");
            if (assistant != null) {
                assistant.launch (null, null);
            }

            var notification = new Notification (_("Exit node paused"));
            notification.set_body (_("Sign in to this network. Your exit node turns back on once you are online."));
            notification.set_icon (new ThemedIcon ("com.oculusdesktop.tailscale"));
            app.send_notification ("exit-node-paused", notification);
        } catch (Error e) {
            warning ("Could not pause the exit node: %s", e.message);
        }
    }

    private async void resume () {
        try {
            yield controller.resume_exit_node ();
            app.withdraw_notification ("exit-node-paused");

            var notification = new Notification (_("Exit node restored"));
            notification.set_body (_("You are online again and your exit node is back on."));
            notification.set_icon (new ThemedIcon ("com.oculusdesktop.tailscale"));
            app.send_notification ("exit-node-resumed", notification);
        } catch (Error e) {
            warning ("Could not restore the exit node: %s", e.message);
        }
    }
}
