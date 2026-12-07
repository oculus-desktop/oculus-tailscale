/* Thin async wrapper around the `tailscale` command line client. */
namespace Tailscale {
    public errordomain Failure {
        UNAVAILABLE,
        NOT_RUNNING,
        COMMAND_FAILED
    }

    public async string cli (string[] args) throws GLib.Error {
        string[] argv = { "tailscale" };
        foreach (unowned string arg in args) {
            argv += arg;
        }

        Subprocess process;
        try {
            process = new Subprocess.newv (argv, SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_PIPE);
        } catch (GLib.Error e) {
            throw new Failure.UNAVAILABLE ("tailscale is not installed: %s", e.message);
        }

        string? stdout_text, stderr_text;
        yield process.communicate_utf8_async (null, null, out stdout_text, out stderr_text);

        if (!process.get_successful ()) {
            var message = (stderr_text ?? "").strip ();
            if ("failed to connect to local" in message || "tailscaled" in message && "running" in message) {
                throw new Failure.NOT_RUNNING (message);
            }
            throw new Failure.COMMAND_FAILED (message);
        }

        return stdout_text ?? "";
    }

    /* A JSON string member, or "" when it is missing or null. */
    public string json_str (Json.Object obj, string member) {
        if (!obj.has_member (member) || obj.get_null_member (member)) {
            return "";
        }
        return obj.get_string_member (member);
    }

    public bool json_bool (Json.Object obj, string member) {
        if (!obj.has_member (member) || obj.get_null_member (member)) {
            return false;
        }
        return obj.get_boolean_member (member);
    }

    /* The first tailnet address of a node, IPv4 preferred. */
    public string first_ip (Json.Object node) {
        if (!node.has_member ("TailscaleIPs") || node.get_null_member ("TailscaleIPs")) {
            return "";
        }

        string fallback = "";
        foreach (var element in node.get_array_member ("TailscaleIPs").get_elements ()) {
            var ip = element.get_string ();
            if (!(":" in ip)) {
                return ip;
            }
            if (fallback == "") {
                fallback = ip;
            }
        }
        return fallback;
    }
}
