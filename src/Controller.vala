/* Owns everything known about Tailscale and exposes it on the session bus as com.oculusdesktop.Tailscale1.
 * Settings, Files, onboarding and the panel are thin clients of this object. The peer list is a JSON string
 * (array of {id, name, dns_name, ip, ips, os, online, exit_node_option, exit_node, relay, direct, owner}). */
[DBus (name = "com.oculusdesktop.Tailscale1")]
public class Tailscale.Controller : Object {
    /* "Running", "Stopped" (signed in, switched off), "NeedsLogin", "NeedsMachineAuth", "Starting",
     * "Disabled" (tailscaled is not running) or "Unavailable" (tailscale is not installed). */
    public string state { get; private set; default = "Disabled"; }
    [DBus (name = "AuthURL")]
    public string auth_url { get; private set; default = ""; }
    public string self_name { get; private set; default = ""; }
    [DBus (name = "SelfIP")]
    public string self_ip { get; private set; default = ""; }
    public string tailnet { get; private set; default = ""; }
    [DBus (name = "MagicDNS")]
    public bool magic_dns { get; private set; default = false; }
    [DBus (name = "MagicDNSSuffix")]
    public string magic_dns_suffix { get; private set; default = ""; }
    public string exit_node { get; private set; default = ""; }
    [DBus (name = "ExitNodeAllowLAN")]
    public bool exit_node_allow_lan { get; private set; default = false; }
    public bool exit_node_paused { get; private set; default = false; }
    [DBus (name = "SSH")]
    public bool ssh { get; private set; default = false; }
    public string peers { get; private set; default = "[]"; }

    private unowned GLib.Application app;
    private Settings settings;
    private Subprocess? login_process = null;
    private Subprocess? watcher = null;
    private uint refresh_source = 0;
    private bool refreshing = false;
    private bool refresh_again = false;

    public Controller (GLib.Application app) {
        this.app = app;
        settings = new Settings ("com.oculusdesktop.tailscale");
        exit_node_paused = settings.get_string ("paused-exit-node") != "";
    }

    public async void start () {
        try {
            yield refresh ();
        } catch (GLib.Error e) {
            warning ("%s", e.message);
        }
        watch.begin ();
    }

    /* tailscaled pushes every change on its IPN bus; each message just triggers a (debounced) re-read. */
    private async void watch () {
        while (true) {
            try {
                watcher = new Subprocess (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_SILENCE,
                                          "tailscale", "debug", "watch-ipn-bus");
                var reader = new DataInputStream (watcher.get_stdout_pipe ());
                while ((yield reader.read_line_async ()) != null) {
                    schedule_refresh ();
                }
            } catch (Error e) {
                debug ("IPN bus watcher: %s", e.message);
            }

            watcher = null;
            schedule_refresh ();

            var wait = new TimeoutSource.seconds (3);
            wait.set_callback (() => {
                watch.callback ();
                return Source.REMOVE;
            });
            wait.attach (null);
            yield;
        }
    }

    private void schedule_refresh () {
        if (refresh_source != 0) {
            return;
        }
        refresh_source = Timeout.add (250, () => {
            refresh_source = 0;
            refresh.begin ();
            return Source.REMOVE;
        });
    }

    public async void refresh () throws GLib.Error {
        if (refreshing) {
            refresh_again = true;
            return;
        }
        refreshing = true;

        do {
            refresh_again = false;
            try {
                var status = yield cli ({ "status", "--json" });
                string prefs = "{}";
                try {
                    prefs = yield cli ({ "debug", "prefs" });
                } catch (GLib.Error e) {
                    debug ("Could not read prefs: %s", e.message);
                }
                apply (status, prefs);
            } catch (Failure e) {
                clear (e.code == Failure.UNAVAILABLE ? "Unavailable" : "Disabled");
            } catch (GLib.Error e) {
                warning ("Could not read the Tailscale status: %s", e.message);
            }
        } while (refresh_again);

        refreshing = false;
    }

    private void clear (string new_state) {
        state = new_state;
        auth_url = "";
        self_name = "";
        self_ip = "";
        tailnet = "";
        magic_dns_suffix = "";
        exit_node = "";
        peers = "[]";
    }

    private void apply (string status_json, string prefs_json) throws GLib.Error {
        var parser = new Json.Parser ();
        parser.load_from_data (status_json);
        var root = parser.get_root ().get_object ();

        var self = root.has_member ("Self") && !root.get_null_member ("Self") ? root.get_object_member ("Self") : null;
        var new_state = json_str (root, "BackendState");
        auth_url = json_str (root, "AuthURL");
        self_name = self != null ? json_str (self, "HostName") : "";
        self_ip = self != null ? first_ip (self) : "";

        if (root.has_member ("CurrentTailnet") && !root.get_null_member ("CurrentTailnet")) {
            var net = root.get_object_member ("CurrentTailnet");
            tailnet = json_str (net, "Name");
            magic_dns_suffix = json_str (net, "MagicDNSSuffix");
        } else {
            tailnet = "";
            magic_dns_suffix = json_str (root, "MagicDNSSuffix");
        }

        // Preferences: MagicDNS ("CorpDNS"), the chosen exit node, LAN access and Tailscale SSH.
        string exit_ip = "";
        string exit_id = "";
        var prefs_parser = new Json.Parser ();
        prefs_parser.load_from_data (prefs_json);
        var prefs = prefs_parser.get_root ().get_object ();
        magic_dns = json_bool (prefs, "CorpDNS");
        exit_node_allow_lan = json_bool (prefs, "ExitNodeAllowLANAccess");
        ssh = json_bool (prefs, "RunSSH");
        exit_ip = json_str (prefs, "ExitNodeIP");
        exit_id = json_str (prefs, "ExitNodeID");

        var builder = new Json.Builder ();
        builder.begin_array ();
        if (root.has_member ("Peer") && !root.get_null_member ("Peer")) {
            var peer_map = root.get_object_member ("Peer");
            var members = peer_map.get_members ();
            var nodes = new GLib.List<Json.Object> ();
            foreach (var key in members) {
                nodes.prepend (peer_map.get_object_member (key));
            }
            nodes.sort ((a, b) => strcmp (json_str (a, "HostName").down (), json_str (b, "HostName").down ()));

            foreach (var node in nodes) {
                var ip = first_ip (node);
                var active_exit = json_bool (node, "ExitNode") || (exit_id != "" && json_str (node, "ID") == exit_id);
                if (active_exit && exit_ip == "") {
                    exit_ip = ip;
                }

                builder.begin_object ();
                builder.set_member_name ("id").add_string_value (json_str (node, "ID"));
                builder.set_member_name ("name").add_string_value (json_str (node, "HostName"));
                builder.set_member_name ("dns_name").add_string_value (strip_trailing_dot (json_str (node, "DNSName")));
                builder.set_member_name ("ip").add_string_value (ip);
                builder.set_member_name ("os").add_string_value (json_str (node, "OS"));
                builder.set_member_name ("online").add_boolean_value (json_bool (node, "Online"));
                builder.set_member_name ("exit_node_option").add_boolean_value (json_bool (node, "ExitNodeOption"));
                builder.set_member_name ("exit_node").add_boolean_value (active_exit);
                builder.set_member_name ("relay").add_string_value (json_str (node, "Relay"));
                builder.set_member_name ("direct").add_boolean_value (json_str (node, "CurAddr") != "");
                builder.set_member_name ("owner").add_boolean_value (self != null && node.has_member ("UserID") && self.has_member ("UserID") && node.get_int_member ("UserID") == self.get_int_member ("UserID"));
                builder.end_object ();
            }
        }
        builder.end_array ();

        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        peers = generator.to_data (null);

        exit_node = exit_ip;
        exit_node_paused = settings.get_string ("paused-exit-node") != "";
        state = new_state == "" ? "Disabled" : new_state;
    }

    private static string strip_trailing_dot (string name) {
        return name.has_suffix (".") ? name.substring (0, name.length - 1) : name;
    }

    /* ---- D-Bus methods ---- */

    public async void up () throws GLib.Error {
        if (login_process != null) {
            login_process.force_exit ();
        }
        // `tailscale up` keeps running until the user finishes signing in; the sign-in link shows up as AuthURL.
        login_process = new Subprocess (SubprocessFlags.STDOUT_SILENCE | SubprocessFlags.STDERR_SILENCE, "tailscale", "up");
        var current = login_process;
        current.wait_async.begin (null, () => {
            if (login_process == current) {
                login_process = null;
            }
            schedule_refresh ();
        });
        schedule_refresh ();
    }

    public async void down () throws GLib.Error {
        yield cli ({ "down" });
        yield refresh ();
    }

    public async void logout () throws GLib.Error {
        yield cli ({ "logout" });
        yield refresh ();
    }

    [DBus (name = "SetAcceptDNS")]
    public async void change_accept_dns (bool enabled) throws GLib.Error {
        yield cli ({ "set", "--accept-dns=%s".printf (enabled.to_string ()) });
        yield refresh ();
    }

    [DBus (name = "SetSSH")]
    public async void change_ssh (bool enabled) throws GLib.Error {
        yield cli ({ "set", "--ssh=%s".printf (enabled.to_string ()) });
        yield refresh ();
    }

    [DBus (name = "SetExitNodeAllowLAN")]
    public async void change_exit_node_allow_lan (bool enabled) throws GLib.Error {
        yield cli ({ "set", "--exit-node-allow-lan-access=%s".printf (enabled.to_string ()) });
        yield refresh ();
    }

    /* An address or name of an exit-node peer; "" switches the exit node off. */
    [DBus (name = "SetExitNode")]
    public async void change_exit_node (string node) throws GLib.Error {
        settings.set_string ("paused-exit-node", "");
        exit_node_paused = false;
        yield cli ({ "set", "--exit-node=%s".printf (node) });
        yield refresh ();
    }

    /* Switches the exit node off but remembers it, for resume_exit_node (). */
    public async void pause_exit_node () throws GLib.Error {
        if (exit_node == "") {
            return;
        }
        settings.set_string ("paused-exit-node", exit_node);
        exit_node_paused = true;
        yield cli ({ "set", "--exit-node=" });
        yield refresh ();
    }

    public async void resume_exit_node () throws GLib.Error {
        var saved = settings.get_string ("paused-exit-node");
        if (saved == "") {
            return;
        }
        yield cli ({ "set", "--exit-node=%s".printf (saved) });
        settings.set_string ("paused-exit-node", "");
        exit_node_paused = false;
        yield refresh ();
    }

    /* Sends files to another device on the tailnet (Taildrop). `device` is a peer's address or name. */
    public async void send_files (string device, string[] paths) throws GLib.Error {
        string[] args = { "file", "cp" };
        foreach (unowned var path in paths) {
            args += path;
        }
        args += device + ":";

        var count = paths.length;
        try {
            yield cli (args);

            var notification = new Notification (_("Files sent"));
            notification.set_body (ngettext ("Sent %d file to %s.", "Sent %d files to %s.", count).printf (count, device));
            notification.set_icon (new ThemedIcon ("document-send"));
            app.send_notification (null, notification);
        } catch (GLib.Error e) {
            var notification = new Notification (_("Could not send files"));
            notification.set_body (e.message);
            notification.set_icon (new ThemedIcon ("dialog-error"));
            notification.set_priority (NotificationPriority.HIGH);
            app.send_notification (null, notification);
            throw e;
        }
    }
}
