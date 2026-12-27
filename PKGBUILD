# Maintainer: bojanstrkovski-21 <bojanstrkovski.21@gmail.com>
# Local Arch package of butterview-arch. From the repository root:
#   makepkg -s
# makepkg requires this file to stay in the root. Sources, the package
# tree, and the finished package go in build/. makepkg reads those three
# paths after this file is sourced, so the directory has to exist here.
# The compiler is Arch extra/zig (0.17). Zig is not a runtime dependency.
if [[ -z ${startdir} ]]; then
  echo "PKGBUILD: run makepkg from the repository root" >&2
  exit 1
fi
if [[ ! -d ${startdir}/build ]]; then
  mkdir -p "${startdir}/build"
fi
BUILDDIR="${startdir}/build"
PKGDEST="${startdir}/build"
SRCDEST="${startdir}/build"

pkgname=butterview
pkgver=0.6.3
pkgrel=1
pkgdesc="Small, fast image viewer on SDL3"
arch=('x86_64')
url="https://justaguy.dev/drew/butterview"
license=('GPL-3.0-or-later')
depends=(
  'sdl3'
  'sdl3_image'
  'sdl3_ttf'
  'libjpeg-turbo'
  'dbus'
  'fontconfig'
)
makedepends=(
  'zig>=0.17.1'
  'pkgconf'
  'imagemagick'
  'librsvg'
)
optdepends=(
  'wl-clipboard: copy an image on Wayland'
  'xclip: copy an image on X11'
  'glib2: gio trash'
  'xdg-utils: show a file in the folder'
)
options=('!debug' '!lto')

prepare() {
  mkdir -p "$srcdir/$pkgname"
  tar -C "$startdir/butterview-arch" \
    --exclude zig-out --exclude .zig-cache --exclude .deps \
    -cf - . | tar -C "$srcdir/$pkgname" -xf -
}

build() {
  cd "$srcdir/$pkgname"
  zig build \
    -Doptimize=ReleaseSafe \
    -Dversion="$pkgver" \
    --prefix "$srcdir/stage/usr"
}

package() {
  cd "$srcdir/$pkgname"
  cp -a "$srcdir/stage/usr/." "$pkgdir/usr/"
  install -Dm644 data/butterview.1 "$pkgdir/usr/share/man/man1/butterview.1"
  install -Dm644 data/butterview.desktop "$pkgdir/usr/share/applications/butterview.desktop"
  install -Dm644 data/butterview.svg "$pkgdir/usr/share/icons/hicolor/scalable/apps/butterview.svg"
  local s
  for s in 48 128 256; do
    install -d "$pkgdir/usr/share/icons/hicolor/${s}x${s}/apps"
    magick -background none -density 300 data/butterview.svg -resize "${s}x${s}" \
      "$pkgdir/usr/share/icons/hicolor/${s}x${s}/apps/butterview.png"
  done
  install -Dm644 README.md "$pkgdir/usr/share/doc/butterview/README.md"
  install -Dm644 data/butterview.conf.example "$pkgdir/usr/share/doc/butterview/butterview.conf.example"
}
