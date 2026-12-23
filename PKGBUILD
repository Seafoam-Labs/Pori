# Maintainer: Zoey Bauer <zoey.erin.bauer@gmail.com>
# Maintainer: Caroline Snyder <hirpeng@gmail.com>
pkgbase=pori
pkgname=('pori' 'pori-tui')
pkgver=0.2.0
pkgrel=2
pkgdesc="Pori: Systemd Mount Manager"
arch=('x86_64')
url="https://github.com/Seafoam-Labs/Pori"
license=('GPL-3.0-only')
makedepends=('zig>=0.17')

# Source tarball from GitHub release
source=("${pkgbase}-${pkgver}.tar.gz::https://github.com/Seafoam-Labs/Pori/archive/v${pkgver}.tar.gz")

sha256sums=('SKIP')

build() {
  cd "$srcdir/Pori-${pkgver}/Pori.Ui"

  zig build --verbose \
    --prefix "$srcdir/Pori-${pkgver}/out-ui" \
    --cache-dir "$srcdir/zig-cache" \
    -Dcpu=baseline \
    -Doptimize=ReleaseSafe

  cd "$srcdir/Pori-${pkgver}/Pori.Tui"

  zig build --verbose \
    --prefix "$srcdir/Pori-${pkgver}/out-tui" \
    --cache-dir "$srcdir/zig-cache" \
    -Dcpu=baseline \
    -Doptimize=ReleaseSafe
}

package_pori() {
  pkgdesc="Pori: Systemd Mount Manager (GTK4 graphical interface)"
  depends=(
    'gtk4'
    'glib2'
    'hicolor-icon-theme'
    'glibc'
    'polkit'
    'udisks2'
  )
  provides=('pori')

  cd "$srcdir/Pori-${pkgver}"

  # Install pori binary
  install -Dm755 out-ui/bin/pori "$pkgdir/usr/bin/pori"

  # Install icon
  install -Dm644 Pori.Ui/assets/pori.png "$pkgdir/usr/share/icons/hicolor/512x512/apps/pori.png"

  # Install desktop entry
  cat <<'EOF' | install -Dm644 /dev/stdin "$pkgdir/usr/share/applications/com.pori.app.desktop"
[Desktop Entry]
Name=Pori
Comment=Systemd Mount Manager
Exec=/usr/bin/pori
Icon=pori
Type=Application
Categories=System;Utility;
Terminal=false
EOF
}

package_pori-tui() {
  pkgdesc="Pori: Systemd Mount Manager (terminal interface)"
  depends=(
    'glib2'
    'glibc'
    'polkit'
    'udisks2'
  )

  cd "$srcdir/Pori-${pkgver}"

  # Install pori-tui binary
  install -Dm755 out-tui/bin/pori-tui "$pkgdir/usr/bin/pori-tui"

  # Install desktop entry (launches in a terminal)
  cat <<'EOF' | install -Dm644 /dev/stdin "$pkgdir/usr/share/applications/com.pori.tui.desktop"
[Desktop Entry]
Name=Pori (Terminal)
Comment=Systemd Mount Manager (terminal interface)
Exec=/usr/bin/pori-tui
Icon=utilities-terminal
Type=Application
Categories=System;Utility;
Terminal=true
EOF
}
