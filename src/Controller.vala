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
    /* JSON array of problems Tailscale reports (no route to DNS servers, a firewall blocking it, ...). */
    public string health { get; private set; default = "[]"; }
    /* JSON array of {url, target, funnel}: what this computer shares with the tailnet (or the internet). */
    public string shares { get; private set; default = "[]"; }
    /* The network (connection) the computer is on, and its exit node rule: "", "off" or an exit node address. */
    public string current_network { get; private set; default = ""; }
    public string current_network_rule { get; private set; default = ""; }
    /* The Headscale server signed in to instead of Tailscale's; "" for Tailscale. Set with the pkexec helper. */
    public string server { get; private set; default = ""; }
    /* A parent manages this computer: turning Tailscale off, signing out and changing the server need them. */
    public bool managed { get; private set; default = false; }

    private const string SERVER_FILE = "/etc/oculus/tailscale-server";
    private const string MANAGED_MARKER = "/etc/oculus/family-managed";
    private FileMonitor? settings_monitor = null;

    private unowned GLib.Application app;
    private Settings settings;
    private Subprocess? login_process = null;
    private Subprocess? watcher = null;
    private NetworkRules network_rules;
    private uint refresh_source = 0;
    private bool refreshing = false;
    private bool refresh_again = false;

    private DBusConnection? connection = null;
    private HashTable<string, Variant> sent = new HashTable<string, Variant> (str_hash, str_equal);
    private GenericSet<string> pending = new GenericSet<string> (str_hash, str_equal);
    private uint changed_source = 0;

    private const string OBJECT_PATH = "/com/oculusdesktop/Tailscale1";

    public Controller (GLib.Application app) {
        this.app = app;
        settings = new Settings ("com.oculusdesktop.tailscale");
        exit_node_paused = settings.get_string ("paused-exit-node") != "";
        network_rules = new NetworkRules (this);

        read_system_settings ();
        try {
            settings_monitor = File.new_for_path (Path.get_dirname (SERVER_FILE)).monitor_directory (FileMonitorFlags.NONE);
            settings_monitor.changed.connect (() => {
                read_system_settings ();
                schedule_refresh ();
            });
        } catch (Error e) {
            debug ("Not watching the Tailscale settings: %s", e.message);
        }
    }

    private void read_system_settings () {
        try {
            string contents;
            FileUtils.get_contents (SERVER_FILE, out contents);
            server = contents.strip ();
        } catch (FileError e) {
            // Not set: Tailscale's own server. A failed read leaves contents null, so don't use it
            server = "";
        }
        managed = FileUtils.test (MANAGED_MARKER, FileTest.EXISTS);
    }

    /* Vala exports properties but never emits PropertiesChanged, which is how clients keep their copies current. */
    [DBus (visible = false)]
    public void export (DBusConnection bus) throws IOError {
        bus.register_object (OBJECT_PATH, this);
        connection = bus;
        notify.connect ((pspec) => {
            pending.add (pspec.name);
            if (changed_source == 0) {
                changed_source = Idle.add (emit_changed);
            }
        });
    }

    private bool emit_changed () {
        changed_source = 0;

        var changed = new VariantBuilder (VariantType.VARDICT);
        var count = 0;
        pending.foreach ((property) => {
            string name;
            Variant value;
            switch (property) {
                case "state": name = "State"; value = state; break;
                case "auth-url": name = "AuthURL"; value = auth_url; break;
                case "self-name": name = "SelfName"; value = self_name; break;
                case "self-ip": name = "SelfIP"; value = self_ip; break;
                case "tailnet": name = "Tailnet"; value = tailnet; break;
                case "magic-dns": name = "MagicDNS"; value = magic_dns; break;
                case "magic-dns-suffix": name = "MagicDNSSuffix"; value = magic_dns_suffix; break;
                case "exit-node": name = "ExitNode"; value = exit_node; break;
                case "exit-node-allow-lan": name = "ExitNodeAllowLAN"; value = exit_node_allow_lan; break;
                case "exit-node-paused": name = "ExitNodePaused"; value = exit_node_paused; break;
                case "ssh": name = "SSH"; value = ssh; break;
                case "peers": name = "Peers"; value = peers; break;
                case "health": name = "Health"; value = health; break;
                case "shares": name = "Shares"; value = shares; break;
                case "current-network": name = "CurrentNetwork"; value = current_network; break;
                case "current-network-rule": name = "CurrentNetworkRule"; value = current_network_rule; break;
                case "server": name = "Server"; value = server; break;
                case "managed": name = "Managed"; value = managed; break;
                default: return;
            }

            if (sent[name] == null || !sent[name].equal (value)) {
                sent[name] = value;
                changed.add ("{sv}", name, value);
                count++;
            }
        });
        pending.remove_all ();

        if (count > 0) {
            try {
                connection.emit_signal (
                    null, OBJECT_PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                    new Variant ("(s@a{sv}@as)", "com.oculusdesktop.Tailscale1", changed.end (), new Variant.strv ({}))
                );
            } catch (GLib.Error e) {
                warning ("Could not announce a change: %s", e.message);
            }
        }
        return Source.REMOVE;
    }

    [DBus (visible = false)]
    public void update_network (string name, string rule) {
        current_network = name;
        current_network_rule = rule;
    }

    [DBus (visible = false)]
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
                yield refresh_shares ();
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

        var health_builder = new Json.Builder ();
        health_builder.begin_array ();
        if (root.has_member ("Health") && !root.get_null_member ("Health")) {
            foreach (var item in root.get_array_member ("Health").get_elements ()) {
                health_builder.add_string_value (item.get_string ());
            }
        }
        health_builder.end_array ();
        var health_generator = new Json.Generator ();
        health_generator.root = health_builder.get_root ();
        health = health_generator.to_data (null);

        exit_node = exit_ip;
        exit_node_paused = settings.get_string ("paused-exit-node") != "";
        state = new_state == "" ? "Disabled" : new_state;
    }

    private static string strip_trailing_dot (string name) {
        return name.has_suffix (".") ? name.substring (0, name.length - 1) : name;
    }

    /* ---- D-Bus methods ---- */

    public async void up () throws GLib.Error {
        refuse_if_managed ();
        yield ensure_operator ();
        yield refresh ();

        if (login_process != null) {
            login_process.force_exit ();
        }
        // `tailscale up` keeps running until the user finishes signing in; the sign-in link shows up as AuthURL.
        string[] command = { "tailscale", "up" };
        if (state == "NeedsLogin" && server != "") {
            /* Naming a server means naming every other non-default setting too, so start from the defaults.
             * (`tailscale login` would not need that, but it refuses anyone but root.) */
            command = { "tailscale", "up", "--reset", "--login-server=%s".printf (server),
                        "--operator=%s".printf (Environment.get_user_name ()) };
        }
        login_process = new Subprocess.newv (command, SubprocessFlags.STDOUT_SILENCE | SubprocessFlags.STDERR_PIPE);
        var current = login_process;
        var finished = false;
        string failure = "";
        current.communicate_utf8_async.begin (null, null, (obj, res) => {
            try {
                string? stdout_text, stderr_text;
                current.communicate_utf8_async.end (res, out stdout_text, out stderr_text);
                failure = (stderr_text ?? "").strip ();
            } catch (GLib.Error e) {
                failure = e.message;
            }
            finished = true;
            if (login_process == current) {
                login_process = null;
            }
            schedule_refresh ();
        });

        // Stay until there is something to report: the link, a connection, or why `tailscale up` gave up.
        for (var i = 0; i < 40 && !finished; i++) {
            Timeout.add (250, up.callback);
            yield;
            yield refresh ();
            if (auth_url != "" || state == "Running") {
                break;
            }
        }

        if (finished && login_process == null && !current.get_successful ()) {
            throw new Failure.COMMAND_FAILED (failure);
        }
    }

    /* Everything unprivileged here needs this user to be tailscaled's operator. The helper grants that, but
     * tailscaled forgets it when it restarts while signed out, so check before every sign-in. */
    private async void ensure_operator () throws GLib.Error {
        try {
            var parser = new Json.Parser ();
            parser.load_from_data (yield cli ({ "debug", "prefs" }));
            if (json_str (parser.get_root ().get_object (), "OperatorUser") == Environment.get_user_name ()) {
                return;
            }
        } catch (Failure e) {
            // tailscaled is not running: the helper starts it too
            debug ("Could not read prefs: %s", e.message);
        }

        var helper = new Subprocess (SubprocessFlags.STDERR_PIPE, "pkexec", "/usr/libexec/oculus-tailscale", "enable");
        string? stderr_text;
        yield helper.communicate_utf8_async (null, null, null, out stderr_text);
        if (!helper.get_successful ()) {
            // 126 and 127: the authentication prompt was dismissed
            var status = helper.get_exit_status ();
            throw new Failure.COMMAND_FAILED (status == 126 || status == 127
                ? _("Permission to manage Tailscale was not granted.")
                : (stderr_text ?? "").strip ());
        }
    }

    private void refuse_if_managed () throws GLib.Error {
        read_system_settings ();
        if (managed) {
            throw new Failure.COMMAND_FAILED (_("Tailscale is managed by your parent on this computer."));
        }
    }

    public async void down () throws GLib.Error {
        refuse_if_managed ();
        yield cli ({ "down" });
        yield refresh ();
    }

    public async void logout () throws GLib.Error {
        refuse_if_managed ();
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
            notification.set_icon (new ThemedIcon ("com.oculusdesktop.tailscale"));
            app.send_notification (null, notification);
        } catch (GLib.Error e) {
            var notification = new Notification (_("Could not send files"));
            notification.set_body (e.message);
            notification.set_icon (new ThemedIcon ("com.oculusdesktop.tailscale"));
            notification.set_priority (NotificationPriority.HIGH);
            app.send_notification (null, notification);
            throw e;
        }
    }

    /* ---- Sharing (Tailscale Serve and Funnel) ---- */

    private async void refresh_shares () {
        var builder = new Json.Builder ();
        builder.begin_array ();
        try {
            var output = yield cli ({ "serve", "status", "--json" });
            if (output.strip () != "" && output.strip () != "{}") {
                var parser = new Json.Parser ();
                parser.load_from_data (output);
                var root = parser.get_root ().get_object ();
                var funnel = root.has_member ("AllowFunnel") && !root.get_null_member ("AllowFunnel")
                    ? root.get_object_member ("AllowFunnel") : null;

                if (root.has_member ("Web") && !root.get_null_member ("Web")) {
                    var web = root.get_object_member ("Web");
                    foreach (var host in web.get_members ()) {
                        var handlers = web.get_object_member (host).get_object_member ("Handlers");
                        foreach (var path in handlers.get_members ()) {
                            var handler = handlers.get_object_member (path);
                            var target = json_str (handler, "Path");
                            if (target == "") {
                                target = json_str (handler, "Proxy");
                            }

                            builder.begin_object ();
                            builder.set_member_name ("url").add_string_value ("https://%s%s".printf (host.replace (":443", ""), path));
                            builder.set_member_name ("target").add_string_value (target);
                            builder.set_member_name ("funnel").add_boolean_value (funnel != null && json_bool (funnel, host));
                            builder.end_object ();
                        }
                    }
                }
            }
        } catch (GLib.Error e) {
            debug ("Could not read the shares: %s", e.message);
        }
        builder.end_array ();

        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        shares = generator.to_data (null);
    }

    /* Shares a folder with the tailnet over HTTPS; with `funnel` it is reachable from the whole internet. */
    public async void share_folder (string path, bool funnel) throws GLib.Error {
        yield cli ({ funnel ? "funnel" : "serve", "--bg", "--yes", path });
        yield refresh ();
    }

    public async void stop_sharing () throws GLib.Error {
        try {
            yield cli ({ "funnel", "reset" });
        } catch (GLib.Error e) {
            debug ("funnel reset: %s", e.message);
        }
        yield cli ({ "serve", "reset" });
        yield refresh ();
    }

    /* ---- Diagnostics ---- */

    /* The report of `tailscale netcheck`: UDP and IPv4/IPv6 reachability, the nearest relay and latencies. */
    public async string netcheck () throws GLib.Error {
        return yield cli ({ "netcheck" });
    }

    /* ---- Exit node per network ---- */

    public void set_network_rule (string network, string rule) throws GLib.Error {
        network_rules.set_rule (network, rule);
        if (network == current_network) {
            current_network_rule = rule;
        }
    }
}

