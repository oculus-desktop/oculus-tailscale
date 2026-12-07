dbus_service_config = configuration_data()
dbus_service_config.set('bindir', bindir)
configure_file(
    input: 'com.oculusdesktop.tailscale.service.in',
    output: 'com.oculusdesktop.tailscale.service',
    configuration: dbus_service_config,
    install_dir: get_option('datadir') / 'dbus-1' / 'services'
)
