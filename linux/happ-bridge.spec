%global debug_package %{nil}
%global __strip /usr/bin/true
Name: happ-bridge
Version: 1.4.2
Release: 1
Summary: Desktop tunnel through Happ on Android
License: GPL-3.0-or-later
ExclusiveArch: x86_64
Requires: gtk3 python3-gobject python3 polkit iproute nftables systemd systemd-resolved /usr/bin/curl

%description
GTK desktop interface to sing-box for Android Wi-Fi hotspots.

%install
cd %{_sourcedir}
install -Dm755 happ-bridge %{buildroot}/usr/bin/happ-bridge
install -Dm755 control %{buildroot}/usr/libexec/happ-bridge/control
install -Dm755 sing-box %{buildroot}/usr/libexec/happ-bridge/sing-box
install -Dm644 Tunnel.json %{buildroot}/usr/libexec/happ-bridge/Tunnel.json
install -Dm644 LICENSE %{buildroot}/usr/share/licenses/happ-bridge/LICENSE
install -Dm644 happ-bridge.service %{buildroot}/usr/lib/systemd/system/happ-bridge.service
install -Dm644 happ-bridge.desktop %{buildroot}/usr/share/applications/happ-bridge.desktop
install -Dm644 happ-bridge.png %{buildroot}/usr/share/icons/hicolor/256x256/apps/happ-bridge.png

%preun
if [ "$1" = 0 ] && [ -d /run/systemd/system ]; then
    /usr/libexec/happ-bridge/control stop || exit 1
fi

%files
/usr/bin/happ-bridge
/usr/libexec/happ-bridge
/usr/lib/systemd/system/happ-bridge.service
/usr/share/applications/happ-bridge.desktop
/usr/share/icons/hicolor/256x256/apps/happ-bridge.png
%license /usr/share/licenses/happ-bridge/LICENSE
