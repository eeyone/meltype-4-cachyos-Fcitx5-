pkgname=meltype-bin
pkgver=1.5.0
pkgrel=2
pkgdesc="Meltype IME binary"
arch=('x86_64')
url="https://github.com/yksr-melt/Meltype"
license=('GPL3')
depends=('gtk4' 'python-gobject')
source=("meltype_${pkgver}_amd64.deb")
sha256sums=('SKIP')

package() {
    bsdtar -xf data.tar.* -C "${pkgdir}/"

    # Debian の x86_64-linux-gnu ディレクトリを Arch 標準の /usr/lib に統合
    if [ -d "${pkgdir}/usr/lib/x86_64-linux-gnu" ]; then
        mkdir -p "${pkgdir}/usr/lib"
        cp -a "${pkgdir}/usr/lib/x86_64-linux-gnu/." "${pkgdir}/usr/lib/"
        rm -rf "${pkgdir}/usr/lib/x86_64-linux-gnu"
    fi
}
