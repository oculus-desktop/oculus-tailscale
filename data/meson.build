systemd_user_unit_dir = get_option('systemduserunitdir')
if systemd_user_unit_dir != 'no'
    systemd_dep = dependency('systemd')

    if systemd_user_unit_dir == ''
        systemd_user_unit_dir = systemd_dep.get_variable('systemduserunitdir', pkgconfig_define: ['prefix', prefix])
    endif

    service_config = configuration_data()
    service_config.set('bindir', bindir)

    configure_file(
        input: 'com.oculusdesktop.tailscale.service.in',
        output: 'com.oculusdesktop.tailscale.service',
        configuration: service_config,
        install_dir: systemd_user_unit_dir
    )
endif

install_data(
    'com.oculusdesktop.tailscale.desktop',
    install_dir: get_option('datadir') / 'applications'
)

install_data(
    'com.oculusdesktop.tailscale.gschema.xml',
    install_dir: get_option('datadir') / 'glib-2.0' / 'schemas'
)

dbus_service_config = configuration_data()
dbus_service_config.set('bindir', bindir)
configure_file(
    input: 'com.oculusdesktop.tailscale.dbus.service.in',
    output: 'com.oculusdesktop.tailscale.service',
    configuration: dbus_service_config,
    install_dir: get_option('datadir') / 'dbus-1' / 'services'
)
