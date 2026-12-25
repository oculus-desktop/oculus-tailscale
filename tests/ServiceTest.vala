/* The service against a fake `tailscale` command, a fake pkexec, and stand-ins on a private bus for NetworkManager
 * and the notification server. */

string dir;
FakeNetworkManager network;
FakeNotifications notifications;
GLib.Application app;
Tailscale.Controller controller;

const string NM = "org.freedesktop.NetworkManager";

[DBus (name = "org.freedesktop.Notifications")]
public class FakeNotifications : Object {
    [DBus (visible = false)]
    public string seen = "";
    private uint32 next = 0;

    public uint32 notify (string app_name, uint32 replaces, string icon, string summary, string body,
                          string[] actions, HashTable<string, Variant> hints, int timeout) throws Error {
        seen += "%s: %s [%s]\n".printf (summary, body, string.joinv (",", actions));
        return ++next;
    }

    public void close_notification (uint32 id) throws Error {}

    public string[] get_capabilities () throws Error {
        return { "actions", "body" };
    }
}

[DBus (name = "org.freedesktop.NetworkManager.Connection.Active")]
public class FakeConnection : Object {
    public string id { get; construct; }

    public FakeConnection (string id) {
        Object (id: id);
    }
}

[DBus (name = "org.freedesktop.NetworkManager")]
public class FakeNetworkManager : Object {
    [DBus (visible = false)]
    public DBusConnection bus;
    public ObjectPath primary_connection { owned get; set; default = new ObjectPath ("/nm/active/1"); }
    public uint32 connectivity { get; set; default = 4; }
    public uint32 state { get; set; default = 70; }

    [DBus (visible = false)]
    public void announce (string property, Variant value) {
        var changed = new VariantBuilder (VariantType.VARDICT);
        changed.add ("{sv}", property, value);
        try {
            bus.emit_signal (null, "/org/freedesktop/NetworkManager", "org.freedesktop.DBus.Properties",
                             "PropertiesChanged",
                             new Variant ("(s@a{sv}@as)", NM, changed.end (), new Variant.strv ({})));
        } catch (Error e) {
            error (e.message);
        }
    }
}

/* Files the fake command reads and writes */
void put (string name, string contents) {
    try {
        FileUtils.set_contents (Path.build_filename (dir, name), contents);
    } catch (FileError e) {
        error (e.message);
    }
}

string slurp (string name) {
    try {
        string contents;
        FileUtils.get_contents (Path.build_filename (dir, name), out contents);
        return contents;
    } catch (FileError e) {
        return "";
    }
}

void append (string name, string line) {
    // In place: replacing the file would leave the command following the old one
    var stream = FileStream.open (Path.build_filename (dir, name), "a");
    stream.puts (line + "\n");
}

bool called (string command) {
    return command + "\n" in slurp ("calls");
}

delegate bool Condition ();

void wait_for (owned Condition done, int seconds = 10) {
    var until = get_monotonic_time () + seconds * TimeSpan.SECOND;
    while (!done ()) {
        assert (get_monotonic_time () < until);
        if (!MainContext.default ().iteration (false)) {
            Thread.usleep (1000);
        }
    }
}

const string FAKE_TAILSCALE = """#!/bin/sh
d="$FAKE_DIR"
echo "$*" >> "$d/calls"
# Long-running commands end with the test
forever() { exec tail -n0 -f --pid="$TEST_PID" "$1"; }
case "$1 $2" in
  "status --json")
    [ ! -f "$d/daemon-down" ] || { echo "failed to connect to local tailscaled; it is not running" >&2; exit 1; }
    cat "$d/status.json" ;;
  "debug prefs") cat "$d/prefs.json" ;;
  "debug watch-ipn-bus") touch "$d/ipn"; forever "$d/ipn" ;;
  "serve status") cat "$d/serve.json" 2>/dev/null || echo '{}' ;;
  "file get") touch "$d/inbox"; forever "$d/inbox" ;;
  "file cp")
    [ ! -f "$d/cp-fails" ] || { echo "no such peer" >&2; exit 1; } ;;
  netcheck*) echo "UDP: true" ;;
  up*)
    [ ! -f "$d/up-fails" ] || { echo "backend refused" >&2; exit 1; }
    cp "$d/status-login.json" "$d/status.json"; forever /dev/null ;;
  set*)
    case "$2" in
      --exit-node=*) printf '{"ExitNodeIP": "%s", "OperatorUser": ""}' "${2#--exit-node=}" > "$d/prefs.json" ;;
    esac ;;
esac
""";

const string STATUS = """{
  "BackendState": "Running", "AuthURL": "",
  "Self": {"HostName": "desk", "UserID": 7, "TailscaleIPs": ["fd7a::1", "100.64.0.1"]},
  "CurrentTailnet": {"Name": "home.example", "MagicDNSSuffix": "tail1.ts.net"},
  "Health": ["DNS is not reachable"],
  "Peer": {
    "k2": {"ID": "n2", "HostName": "zed", "DNSName": "zed.tail1.ts.net.", "TailscaleIPs": ["100.64.0.2"],
           "OS": "linux", "Online": false, "ExitNodeOption": true, "UserID": 9, "Relay": "fra", "CurAddr": ""},
    "k1": {"ID": "n1", "HostName": "Alpha", "DNSName": "alpha.tail1.ts.net.", "TailscaleIPs": ["fd7a::3"],
           "OS": "android", "Online": true, "ExitNodeOption": false, "UserID": 7, "CurAddr": "10.0.0.5:41641"}
  }
}""";

const string LOGIN = """{"BackendState": "NeedsLogin", "AuthURL": "https://login.example/a/b"}""";

void set_running () {
    put ("status.json", STATUS);
    put ("prefs.json", """{"CorpDNS": true, "ExitNodeAllowLANAccess": true, "RunSSH": true, "ExitNodeID": "",
                         "ExitNodeIP": "", "OperatorUser": ""}""");
}

/* Runs an async call to its end */
delegate void Start (AsyncReadyCallback done);
AsyncResult run_async (Start start) {
    AsyncResult? result = null;
    start ((obj, res) => result = res);
    wait_for (() => result != null, 20);
    return result;
}

/* Lets a refresh the service asked of itself finish: asking during one returns at once */
void settle () {
    var until = get_monotonic_time () + 600000;
    while (get_monotonic_time () < until) {
        if (!MainContext.default ().iteration (false)) {
            Thread.usleep (1000);
        }
    }
}

void refresh () {
    settle ();
    var result = run_async ((done) => controller.refresh.begin (done));
    try {
        controller.refresh.end (result);
    } catch (Error e) {
        error (e.message);
    }
}

void test_status () {
    set_running ();
    put ("serve.json", """{"Web": {"desk.tail1.ts.net:443": {"Handlers": {"/": {"Path": "/home/a/Public"},
                            "/api": {"Proxy": "http://127.0.0.1:3000"}}}},
                          "AllowFunnel": {"desk.tail1.ts.net:443": true}}""");
    refresh ();
    assert (controller.state == "Running");
    assert (controller.self_name == "desk");
    // IPv4 is preferred
    assert (controller.self_ip == "100.64.0.1");
    assert (controller.tailnet == "home.example");
    assert (controller.magic_dns_suffix == "tail1.ts.net");
    assert (controller.magic_dns && controller.exit_node_allow_lan && controller.ssh);
    assert (controller.exit_node == "");
    assert (controller.health == """["DNS is not reachable"]""");

    var parser = new Json.Parser ();
    try {
        parser.load_from_data (controller.peers);
    } catch (Error e) {
        error (e.message);
    }
    var peers = parser.get_root ().get_array ();
    assert (peers.get_length () == 2);
    // Sorted by name whatever its case
    var alpha = peers.get_object_element (0);
    var zed = peers.get_object_element (1);
    assert (alpha.get_string_member ("name") == "Alpha");
    assert (alpha.get_string_member ("dns_name") == "alpha.tail1.ts.net");
    assert (alpha.get_string_member ("ip") == "fd7a::3");
    assert (alpha.get_boolean_member ("direct") && alpha.get_boolean_member ("owner"));
    assert (!zed.get_boolean_member ("direct") && !zed.get_boolean_member ("owner"));
    assert (zed.get_string_member ("relay") == "fra");

    assert ("\"url\":\"https://desk.tail1.ts.net/api\"" in controller.shares);
    assert ("\"target\":\"/home/a/Public\"" in controller.shares);
    assert ("\"funnel\":true" in controller.shares);
    put ("serve.json", "{}");

    // The daemon going away clears what was known
    put ("daemon-down", "");
    refresh ();
    FileUtils.remove (Path.build_filename (dir, "daemon-down"));
    assert (controller.state == "Disabled");
    assert (controller.peers == "[]" && controller.self_ip == "" && controller.tailnet == "");
}

void test_not_installed () {
    var path = Environment.get_variable ("PATH");
    Environment.set_variable ("PATH", "/nonexistent", true);
    refresh ();
    Environment.set_variable ("PATH", path, true);
    assert (controller.state == "Unavailable");
}

void test_commands () {
    set_running ();
    put ("calls", "");
    var down = run_async ((done) => controller.down.begin (done));
    var logout = run_async ((done) => controller.logout.begin (done));
    var dns = run_async ((done) => controller.change_accept_dns.begin (false, done));
    var ssh = run_async ((done) => controller.change_ssh.begin (true, done));
    var lan = run_async ((done) => controller.change_exit_node_allow_lan.begin (true, done));
    var share = run_async ((done) => controller.share_folder.begin ("/srv/x", true, done));
    var tailnet_share = run_async ((done) => controller.share_folder.begin ("/srv/y", false, done));
    var stop = run_async ((done) => controller.stop_sharing.begin (done));
    var check = run_async ((done) => controller.netcheck.begin (done));
    try {
        controller.down.end (down);
        controller.logout.end (logout);
        controller.change_accept_dns.end (dns);
        controller.change_ssh.end (ssh);
        controller.change_exit_node_allow_lan.end (lan);
        controller.share_folder.end (share);
        controller.share_folder.end (tailnet_share);
        controller.stop_sharing.end (stop);
        assert (controller.netcheck.end (check) == "UDP: true\n");
    } catch (Error e) {
        error (e.message);
    }
    assert (called ("down") && called ("logout"));
    assert (called ("set --accept-dns=false") && called ("set --ssh=true"));
    assert (called ("set --exit-node-allow-lan-access=true"));
    assert (called ("funnel --bg --yes /srv/x") && called ("serve --bg --yes /srv/y"));
    assert (called ("funnel reset") && called ("serve reset"));
}

void test_sign_in () {
    put ("status.json", """{"BackendState": "NeedsLogin"}""");
    put ("prefs.json", "{}");
    put ("status-login.json", LOGIN);
    put ("calls", "");
    put ("pkexec-status", "0");
    var result = run_async ((done) => controller.up.begin (done));
    try {
        controller.up.end (result);
    } catch (Error e) {
        error (e.message);
    }
    // Not yet the operator: the helper was asked, then the link came out
    assert (called ("pkexec /usr/libexec/oculus-tailscale enable"));
    assert (called ("up"));
    assert (controller.auth_url == "https://login.example/a/b");

    // Already the operator: no password prompt
    put ("prefs.json", "{\"OperatorUser\": \"%s\"}".printf (Environment.get_user_name ()));
    put ("status.json", """{"BackendState": "NeedsLogin"}""");
    put ("calls", "");
    put ("up-fails", "");
    var refused = run_async ((done) => controller.up.begin (done));
    try {
        controller.up.end (refused);
        assert_not_reached ();
    } catch (Error e) {
        assert (e.message.has_suffix ("backend refused"));
    }
    FileUtils.remove (Path.build_filename (dir, "up-fails"));
    assert (!("pkexec" in slurp ("calls")));

    // The prompt dismissed
    put ("prefs.json", "{}");
    put ("pkexec-status", "126");
    var dismissed = run_async ((done) => controller.up.begin (done));
    try {
        controller.up.end (dismissed);
        assert_not_reached ();
    } catch (Error e) {
        assert (e.message == "Permission to manage Tailscale was not granted.");
    }
}

void test_exit_node_pause () {
    set_running ();
    put ("prefs.json", """{"ExitNodeIP": "100.64.0.2"}""");
    refresh ();
    assert (controller.exit_node == "100.64.0.2");

    put ("calls", "");
    var paused = run_async ((done) => controller.pause_exit_node.begin (done));
    assert (controller.exit_node_paused && controller.exit_node == "");
    assert (called ("set --exit-node="));
    var resumed = run_async ((done) => controller.resume_exit_node.begin (done));
    try {
        controller.pause_exit_node.end (paused);
        controller.resume_exit_node.end (resumed);
    } catch (Error e) {
        error (e.message);
    }
    assert (called ("set --exit-node=100.64.0.2"));
    assert (!controller.exit_node_paused && controller.exit_node == "100.64.0.2");
    assert (new Settings ("com.oculusdesktop.tailscale").get_string ("paused-exit-node") == "");
}

void test_captive_portal () {
    set_running ();
    put ("prefs.json", """{"ExitNodeIP": "100.64.0.2"}""");
    refresh ();
    var captive = new Tailscale.Captive (app, controller);
    notifications.seen = "";

    // A sign-in page appears: the exit node is switched off and remembered
    network.connectivity = 2;
    network.announce ("Connectivity", new Variant.uint32 (2));
    wait_for (() => controller.exit_node_paused && controller.exit_node == ""
              && "Exit node paused" in notifications.seen);

    network.connectivity = 4;
    network.announce ("Connectivity", new Variant.uint32 (4));
    wait_for (() => !controller.exit_node_paused && controller.exit_node == "100.64.0.2"
              && "Exit node restored" in notifications.seen);
    assert (captive != null);
}

void test_send_files () {
    set_running ();
    notifications.seen = "";
    put ("calls", "");
    var sent = run_async ((done) => controller.send_files.begin ("zed", { "/a", "/b c" }, done));
    try {
        controller.send_files.end (sent);
    } catch (Error e) {
        error (e.message);
    }
    assert (called ("file cp /a /b c zed:"));
    wait_for (() => "Files sent: Sent 2 files to zed." in notifications.seen);

    put ("cp-fails", "");
    var failed = run_async ((done) => controller.send_files.begin ("zed", { "/a" }, done));
    FileUtils.remove (Path.build_filename (dir, "cp-fails"));
    try {
        controller.send_files.end (failed);
        assert_not_reached ();
    } catch (Error e) {
        assert (e is Tailscale.Failure.COMMAND_FAILED);
    }
    wait_for (() => "Could not send files: no such peer" in notifications.seen);
}

void test_receiver () {
    set_running ();
    // Watches the state from here on
    var receiver = new Tailscale.Receiver (app, controller);
    put ("status.json", """{"BackendState": "Stopped"}""");
    refresh ();
    put ("calls", "");
    set_running ();
    refresh ();
    wait_for (() => "file get --loop --verbose --conflict=rename" in slurp ("calls")
              && FileUtils.test (Path.build_filename (dir, "inbox"), FileTest.EXISTS));

    notifications.seen = "";
    // Time for tail to open the file before it is written to
    Thread.usleep (300000);
    append ("inbox", "waiting for files");
    append ("inbox", "wrote photo.jpg as /tmp/photo.jpg (12 bytes)");
    wait_for (() => "File received" in notifications.seen);
    assert ("“photo.jpg” was saved to your Downloads folder." in notifications.seen);
    assert ("Show in Files" in notifications.seen && "Open" in notifications.seen);

    // Switched off: the receiver is stopped
    put ("status.json", """{"BackendState": "Stopped"}""");
    refresh ();
    assert (receiver != null && controller.state == "Stopped");
}

void test_network_rules () {
    set_running ();
    refresh ();
    wait_for (() => controller.current_network == "Cafe");
    try {
        controller.set_network_rule ("Home", "100.64.0.9");
        controller.set_network_rule ("Cafe", "off");
        controller.set_network_rule ("Home", "");
        controller.set_network_rule ("Work", "100.64.0.2");
    } catch (Error e) {
        error (e.message);
    }
    assert (controller.current_network_rule == "off");
    var rules = new Settings ("com.oculusdesktop.tailscale").get_value ("network-exit-rules");
    assert (rules.n_children () == 2);

    // Connecting to a network with a rule applies it
    put ("calls", "");
    network.primary_connection = new ObjectPath ("/nm/active/2");
    network.announce ("PrimaryConnection", new Variant.object_path ("/nm/active/2"));
    wait_for (() => controller.current_network == "Work" && called ("set --exit-node=100.64.0.2"));
    wait_for (() => controller.exit_node == "100.64.0.2");

    network.primary_connection = new ObjectPath ("/");
    network.announce ("PrimaryConnection", new Variant.object_path ("/"));
    wait_for (() => controller.current_network == "" && controller.current_network_rule == "");
}

void test_bus () {
    set_running ();
    refresh ();
    DBusConnection bus;
    try {
        bus = Bus.get_sync (BusType.SESSION);
        controller.export (bus);
    } catch (Error e) {
        error (e.message);
    }
    var announced = new HashTable<string, Variant> (str_hash, str_equal);
    bus.signal_subscribe (null, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                          "/com/oculusdesktop/Tailscale1", null, DBusSignalFlags.NONE,
                          (c, sender, path, iface, name, parameters) => {
        var iter = parameters.get_child_value (1).iterator ();
        string key;
        Variant value;
        while (iter.next ("{sv}", out key, out value)) {
            announced[key] = value;
        }
    });
    put ("status.json", """{"BackendState": "Stopped", "Self": {"HostName": "renamed"}}""");
    refresh ();
    wait_for (() => announced["State"] != null && announced["SelfName"] != null);
    assert (announced["State"].get_string () == "Stopped");
    assert (announced["SelfName"].get_string () == "renamed");
    assert (announced["SelfIP"].get_string () == "");
    // Only what changed
    assert (announced["Managed"] == null);
}

/* The watcher's output makes the service read the status again */
void test_watch () {
    set_running ();
    var done = run_async ((ready) => controller.start.begin (ready));
    controller.start.end (done);
    assert (controller.state == "Running");
    wait_for (() => FileUtils.test (Path.build_filename (dir, "ipn"), FileTest.EXISTS));
    Thread.usleep (300000);
    put ("status.json", """{"BackendState": "NeedsMachineAuth"}""");
    append ("ipn", "{}");
    wait_for (() => controller.state == "NeedsMachineAuth");
}

/* GIO's network monitor asks NetworkManager synchronously, so the stand-ins answer from a thread of their own */
void serve_in_thread () {
    var ready = new AsyncQueue<string> ();
    new Thread<void> ("services", () => {
        var context = new MainContext ();
        context.push_thread_default ();
        try {
            var bus = Bus.get_sync (BusType.SESSION);
            network.bus = bus;
            bus.register_object ("/org/freedesktop/NetworkManager", network);
            bus.register_object ("/nm/active/1", new FakeConnection ("Cafe"));
            bus.register_object ("/nm/active/2", new FakeConnection ("Work"));
            bus.register_object ("/org/freedesktop/Notifications", notifications);
        } catch (Error e) {
            error (e.message);
        }
        var owned_names = 0;
        foreach (unowned var name in new string[] { NM, "org.freedesktop.Notifications" }) {
            Bus.own_name (BusType.SESSION, name, BusNameOwnerFlags.NONE, null, () => {
                if (++owned_names == 2) {
                    ready.push ("");
                }
            }, () => error ("a name was lost"));
        }
        new MainLoop (context).run ();
    });
    ready.pop ();
}

public int main (string[] args) {
    try {
        dir = DirUtils.make_tmp ("tailscale-test-XXXXXX");
        uint8[] schema;
        File.new_for_path (Environment.get_variable ("SCHEMA_FILE")).load_contents (null, out schema, null);
        FileUtils.set_data (Path.build_filename (dir, "test.gschema.xml"), schema);
        new Subprocess (SubprocessFlags.NONE, "glib-compile-schemas", dir).wait_check ();
    } catch (Error e) {
        error (e.message);
    }
    put ("tailscale", FAKE_TAILSCALE);
    put ("pkexec", "#!/bin/sh\necho \"pkexec $*\" >> \"$FAKE_DIR/calls\"\nexit $(cat \"$FAKE_DIR/pkexec-status\")\n");
    FileUtils.chmod (Path.build_filename (dir, "tailscale"), 0755);
    FileUtils.chmod (Path.build_filename (dir, "pkexec"), 0755);

    var bus_address = Environment.get_variable ("DBUS_SESSION_BUS_ADDRESS") ?? "";
    // Nothing of the computer's own: its commands, settings, folders, network or system bus
    Environment.set_variable ("PATH", "%s:%s".printf (dir, Environment.get_variable ("PATH")), true);
    Environment.set_variable ("HOME", dir, true);
    Environment.set_variable ("XDG_DOWNLOAD_DIR", Path.build_filename (dir, "Downloads"), true);
    Environment.set_variable ("XDG_CONFIG_HOME", Path.build_filename (dir, "config"), true);
    Environment.set_variable ("FAKE_DIR", dir, true);
    Environment.set_variable ("TEST_PID", ((int) Posix.getpid ()).to_string (), true);
    Environment.set_variable ("GSETTINGS_SCHEMA_DIR", dir, true);
    Environment.set_variable ("GSETTINGS_BACKEND", "memory", true);
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", bus_address, true);
    Environment.set_variable ("GNOTIFICATION_BACKEND", "freedesktop", true);
    Environment.set_variable ("GIO_USE_NETWORK_MONITOR", "networkmanager", true);
    Environment.set_variable ("LANGUAGE", "C", true);

    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    if (bus_address == "") {
        return 77;
    }

    network = new FakeNetworkManager ();
    notifications = new FakeNotifications ();
    serve_in_thread ();
    app = new GLib.Application ("com.oculusdesktop.tailscale.Test", ApplicationFlags.NON_UNIQUE);
    try {
        app.register ();
    } catch (Error e) {
        error (e.message);
    }
    set_running ();
    put ("status.json", """{"BackendState": "Stopped"}""");
    controller = new Tailscale.Controller (app);

    Test.add_func ("/controller/status", test_status);
    Test.add_func ("/controller/not-installed", test_not_installed);
    Test.add_func ("/controller/commands", test_commands);
    Test.add_func ("/controller/sign-in", test_sign_in);
    Test.add_func ("/controller/exit-node-pause", test_exit_node_pause);
    Test.add_func ("/controller/send-files", test_send_files);
    Test.add_func ("/captive/portal", test_captive_portal);
    Test.add_func ("/network-rules/apply", test_network_rules);
    Test.add_func ("/receiver/files", test_receiver);
    Test.add_func ("/controller/bus", test_bus);
    Test.add_func ("/watch/ipn", test_watch);
    return Test.run ();
}
