/* Taildrop: keeps `tailscale file get --loop` running while the tailnet is up, so files other devices send to this
 * computer land in ~/Downloads by themselves, and tells the user about each one. */
public class Tailscale.Receiver : Object {
    private unowned GLib.Application app;
    private unowned Controller controller;
    private Subprocess? process = null;
    private Regex wrote_regex;

    public Receiver (GLib.Application app, Controller controller) {
        this.app = app;
        this.controller = controller;

        try {
            wrote_regex = new Regex ("wrote (.+) as (.+) \\((\\d+) bytes\\)");
        } catch (RegexError e) {
            critical ("%s", e.message);
        }

        controller.notify["state"].connect (sync);
    }

    private void sync () {
        if (controller.state == "Running") {
            start.begin ();
        } else {
            stop ();
        }
    }

    private string downloads_dir () {
        var dir = Environment.get_user_special_dir (UserDirectory.DOWNLOAD);
        return dir ?? Path.build_filename (Environment.get_home_dir (), "Downloads");
    }

    private async void start () {
        if (process != null) {
            return;
        }

        var dir = downloads_dir ();
        DirUtils.create_with_parents (dir, 0755);

        try {
            process = new Subprocess (
                SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_MERGE,
                "tailscale", "file", "get", "--loop", "--verbose", "--conflict=rename", dir
            );
        } catch (Error e) {
            warning ("Could not start the file receiver: %s", e.message);
            return;
        }

        var current = process;
        var reader = new DataInputStream (current.get_stdout_pipe ());
        try {
            string? line;
            while ((line = yield reader.read_line_async ()) != null) {
                handle_line (line);
            }
        } catch (Error e) {
            debug ("File receiver stream ended: %s", e.message);
        }

        if (process == current) {
            process = null;
            // Still supposed to be running: tailscaled restarted or the command exited, so try again shortly.
            if (controller.state == "Running") {
                Timeout.add_seconds (5, () => {
                    sync ();
                    return Source.REMOVE;
                });
            }
        }
    }

    private void stop () {
        if (process != null) {
            var old = process;
            process = null;
            old.force_exit ();
        }
    }

    private void handle_line (string line) {
        MatchInfo info;
        if (!wrote_regex.match (line, 0, out info)) {
            return;
        }

        var name = info.fetch (1);
        var path = info.fetch (2);
        if (!Path.is_absolute (path)) {
            path = Path.build_filename (downloads_dir (), path);
        }

        var notification = new Notification (_("File received"));
        notification.set_body (_("“%s” was saved to your Downloads folder.").printf (name));
        notification.set_icon (new ThemedIcon ("com.oculusdesktop.tailscale"));
        notification.set_priority (NotificationPriority.NORMAL);
        notification.set_default_action_and_target_value ("app.show-in-files", new Variant.string (path));
        notification.add_button_with_target_value (_("Show in Files"), "app.show-in-files", new Variant.string (path));
        notification.add_button_with_target_value (_("Open"), "app.open", new Variant.string (path));
        app.send_notification ("received-%s".printf (Uuid.string_random ()), notification);
    }
}
