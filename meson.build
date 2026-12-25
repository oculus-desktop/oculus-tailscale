project(
    'com.oculusdesktop.tailscale',
    'vala', 'c',
    version: '27.0',
    meson_version: '>= 0.57'
)

add_global_arguments('-DGETTEXT_PACKAGE="@0@"'.format(meson.project_name()), language: 'c')

gnome = import('gnome')

prefix = get_option('prefix')
bindir = prefix / get_option('bindir')
libexecdir = prefix / get_option('libexecdir')

glib_dep = dependency('glib-2.0', version: '>=2.74')
gio_dep = dependency('gio-2.0')
gio_unix_dep = dependency('gio-unix-2.0')
json_dep = dependency('json-glib-1.0')

subdir('data')
subdir('src')

install_data(
    'libexec' / 'oculus-tailscale',
    install_dir: libexecdir,
    install_mode: 'rwxr-xr-x'
)

gnome.post_install(glib_compile_schemas: true, gtk_update_icon_cache: true)
subdir('tests')
