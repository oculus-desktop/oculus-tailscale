# Built only for `meson test`
service_test = executable(
    'test-service',
    'ServiceTest.vala',
    service_sources,
    dependencies: [glib_dep, gio_dep, gio_unix_dep, json_dep, meson.get_compiler('vala').find_library('posix')],
    build_by_default: false,
)

# A bus of its own, standing in for both the session and the system bus
dbus_run_session = find_program('dbus-run-session', required: false)
if dbus_run_session.found()
    test('service', dbus_run_session, args: ['--', service_test], timeout: 90,
         env: ['SCHEMA_FILE=' + meson.project_source_root() / 'data' / 'com.oculusdesktop.tailscale.gschema.xml'])
endif
