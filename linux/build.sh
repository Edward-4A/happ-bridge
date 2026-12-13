#!/bin/bash
set -euo pipefail
dnf -y install rpm-build desktop-file-utils xorg-x11-server-Xvfb tar gzip
cd /project
curl -fsSL --retry 3 https://github.com/SagerNet/sing-box/releases/download/v1.14.9/sing-box-1.14.9-linux-amd64.tar.gz -o /tmp/engine.tgz
echo '24cadd90f6907ea0c5786a7dd61a3bfc1aa6b6fd0c4455fcf8737b57f6018f33  /tmp/engine.tgz' | sha256sum -c -
mkdir /tmp/source
tar xzf /tmp/engine.tgz -C /tmp/source --strip-components=1
cp linux/* src/Tunnel.json /tmp/source/
rpmbuild -bb --define '_sourcedir /tmp/source' --define '_topdir /tmp/rpm' linux/happ-bridge.spec
cp /tmp/rpm/RPMS/x86_64/*.rpm .
dnf install -y ./happ-bridge-*.rpm
desktop-file-validate /usr/share/applications/happ-bridge.desktop
Xvfb :99 &
sleep 1
DISPLAY=:99 python3 linux/test.py
