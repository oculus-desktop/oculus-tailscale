public class Tailscale.Application : GLib.Application {
    private Controller controller;
    private Receiver receiver;
    private Captive captive;

    public Application () {
        Object (
            application_id: "com.oculusdesktop.tailscale",
            flags: ApplicationFlags.IS_SERVICE
        );
    }

    public override bool dbus_register (DBusConnection connection, string object_path) throws Error {
        base.dbus_register (connection, object_path);

        controller = new Controller (this);
        connection.register_object ("/com/oculusdesktop/Tailscale1", controller);
        return true;
    }

    protected override void startup () {
        base.startup ();
        // A service that only answers D-Bus calls would exit after its idle timeout; this one also receives
        // files and watches the network, so it stays up for the whole session.
        hold ();

        var show = new SimpleAction ("show-in-files", VariantType.STRING);
        show.activate.connect ((target) => show_in_files (target.get_string ()));
        add_action (show);

        var open = new SimpleAction ("open", VariantType.STRING);
        open.activate.connect ((target) => open_path (target.get_string ()));
        add_action (open);

        receiver = new Receiver (this, controller);
        captive = new Captive (this, controller);
        controller.start.begin ();
    }

    protected override void activate () {
    }

    private void show_in_files (string path) {
        var uri = File.new_for_path (path).get_uri ();
        Bus.get.begin (BusType.SESSION, null, (obj, res) => {
            try {
                var bus = Bus.get.end (res);
                bus.call.begin (
                    "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
                    "org.freedesktop.FileManager1", "ShowItems",
                    new Variant ("(ass)", new string[] { uri }, ""),
                    null, DBusCallFlags.NONE, -1, null
                );
            } catch (Error e) {
                warning ("Could not ask the file manager to show %s: %s", path, e.message);
                open_path (Path.get_dirname (path));
            }
        });
    }

    private void open_path (string path) {
        try {
            AppInfo.launch_default_for_uri (File.new_for_path (path).get_uri (), null);
        } catch (Error e) {
            warning ("Could not open %s: %s", path, e.message);
        }
    }

    public static int main (string[] args) {
        return new Application ().run (args);
    }
}
