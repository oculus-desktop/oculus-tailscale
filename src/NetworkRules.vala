/* Per-network exit node rules: "on this Wi-Fi use that exit node", "on that one never". The rule for the network
 * the computer is connected to is applied when the connection changes. A rule is "" (leave it alone), "off" (no exit
 * node here) or the address of an exit node. Networks are told apart by their NetworkManager connection name. */
public class Tailscale.NetworkRules : Object {
    private unowned Controller controller;
    private Settings settings;
    private DBusProxy? manager = null;
    private string last_applied = "";

    public NetworkRules (Controller controller) {
        this.controller = controller;
        settings = new Settings ("com.oculusdesktop.tailscale");
        connect_manager.begin ();
    }

    private async void connect_manager () {
        try {
            manager = yield DBusProxy.create_for_bus (
                BusType.SYSTEM, DBusProxyFlags.NONE, null,
                "org.freedesktop.NetworkManager", "/org/freedesktop/NetworkManager", "org.freedesktop.NetworkManager"
            );
            manager.g_properties_changed.connect ((changed) => {
                if (changed.lookup_value ("PrimaryConnection", null) != null) {
                    update.begin ();
                }
            });
            yield update ();
        } catch (Error e) {
            debug ("NetworkManager is not available: %s", e.message);
        }

        controller.notify["state"].connect (() => {
            if (controller.state == "Running") {
                apply_current ();
            }
        });
    }

    /* Name of the connection currently carrying the default route, "" when offline. */
    private async string primary_name () {
        var path = manager != null ? manager.get_cached_property ("PrimaryConnection") : null;
        if (path == null || path.get_string () == "/") {
            return "";
        }

        try {
            var active = yield DBusProxy.create_for_bus (
                BusType.SYSTEM, DBusProxyFlags.NONE, null,
                "org.freedesktop.NetworkManager", path.get_string (),
                "org.freedesktop.NetworkManager.Connection.Active"
            );
            var id = active.get_cached_property ("Id");
            return id != null ? id.get_string () : "";
        } catch (Error e) {
            return "";
        }
    }

    private async void update () {
        var name = yield primary_name ();
        controller.update_network (name, rule_for (name));
        if (name != "" && name != last_applied) {
            last_applied = name;
            apply_current ();
        }
    }

    public string rule_for (string network) {
        var rules = settings.get_value ("network-exit-rules");
        string? value;
        return rules.lookup (network, "s", out value) && value != null ? value : "";
    }

    public void set_rule (string network, string rule) {
        var builder = new VariantBuilder (new VariantType ("a{ss}"));
        var rules = settings.get_value ("network-exit-rules");
        var iter = rules.iterator ();
        string key, value;
        while (iter.next ("{ss}", out key, out value)) {
            if (key != network) {
                builder.add ("{ss}", key, value);
            }
        }
        if (rule != "") {
            builder.add ("{ss}", network, rule);
        }
        settings.set_value ("network-exit-rules", builder.end ());
    }

    private void apply_current () {
        if (controller.state != "Running" || controller.current_network == "" || controller.exit_node_paused) {
            return;
        }

        var rule = rule_for (controller.current_network);
        if (rule == "") {
            return;
        }

        var wanted = rule == "off" ? "" : rule;
        if (wanted != controller.exit_node) {
            controller.change_exit_node.begin (wanted, (obj, res) => {
                try {
                    controller.change_exit_node.end (res);
                } catch (Error e) {
                    warning ("Could not apply the exit node rule: %s", e.message);
                }
            });
        }
    }
}
