#!/bin/sh
# Mevcut OpenStick çekirdeğine (6.12.1-cpr, Mio-sha512 paketi) EK modüller derler.
# Çekirdeğin kendisi değişmez: aynı kaynak, cihazdan alınmış aynı .config ve aynı
# derleyici (Alpine GCC 15.2) ile derlenip yalnızca cihazda OLMAYAN .ko dosyaları paketlenir.
#
# Alpine konteynerinde çalışır (GitHub Actions: .github/workflows/build-modules.yml):
#   docker run --rm -v "$PWD:/w" -w /w alpine:3.23 sh kernel/build-modules.sh
#
# Çıktı: out/modules-6.12.1-cpr.tar.gz  (updates/... altında yeni .ko'lar)
set -eu

KREPO=https://github.com/msm8916-mainline/linux.git
KBRANCH=msm8916/6.12.1
KSHA=1728ab7f6075                       # dal 2024-11-23'ten beri bu commit'te
CPR_PATCH=https://raw.githubusercontent.com/Mio-sha512/OpenStick-Kernel-Compiler/48df98003cbbac1527055e9b69028a4660bcfdb4/patches/cpr-6.12.1.patch
KREL=6.12.1-cpr
VERMAGIC="$KREL SMP preempt mod_unload aarch64"

# Eklenecek sürücüler (=m)
EXTRA="USB_ACM USB_SERIAL_CH341 USB_SERIAL_FTDI_SIO USB_SERIAL_PL2303
       MT7601U MT76x0U MT76x2U RTW88 RTW88_8821CU RTW88_8822BU"

# Boş ama TANIMLI olmalı: aksi hâlde git ağacından derlenince sürüme "+" eklenir
# (6.12.1-cpr+) ve modüller cihazdaki 6.12.1-cpr çekirdeğine yüklenmez.
export LOCALVERSION=

ROOT=$(pwd)
B=$ROOT/build; OUT=$ROOT/out
mkdir -p "$B" "$OUT"

apk add --no-cache build-base bash bc bison flex perl python3 linux-headers \
    openssl-dev elfutils-dev gmp-dev mpc1-dev mpfr-dev git curl diffutils \
    findutils xz zstd kmod tar gzip

gcc --version | head -1
gcc --version | head -1 | grep -q ' 15\.2\.' || { echo "HATA: GCC 15.2 bekleniyordu (cihaz çekirdeği onunla derlendi)"; exit 1; }

# 1) Kaynak
if [ ! -d "$B/linux/.git" ]; then
    git clone --depth 1 -b "$KBRANCH" "$KREPO" "$B/linux"
fi
cd "$B/linux"
git rev-parse HEAD | grep -q "^$KSHA" || { echo "HATA: $KBRANCH beklenmeyen commit: $(git rev-parse HEAD)"; exit 1; }
git reset -q --hard && git clean -qfdx
curl -fsSL "$CPR_PATCH" | git apply

# 2) Ayar: cihazın kendi .config'i + yeni modüller
cp "$ROOT/kernel/stick-$KREL.config" .config
# --keep-case: MT76x0U gibi küçük harfli semboller büyük harfe çevrilmesin
for s in $EXTRA; do ./scripts/config --file .config --keep-case --module "$s"; done
make olddefconfig
for s in $EXTRA; do grep -q "^CONFIG_$s=m" .config || { echo "HATA: CONFIG_$s modül olarak açılamadı"; exit 1; }; done

# 3) Güvenlik kontrolü: mevcut ayarların HİÇBİRİ değişmemeli.
#    İzin verilen tek değişiklik: yeni bir sembolün "m" olması ya da
#    yalnızca yeni modüllerin içini etkileyen yeni bool seçenekleri (aşağıda yazdırılır).
python3 - "$ROOT/kernel/stick-$KREL.config" .config <<'PY'
import re, sys
def load(p):
    d = {}
    for l in open(p):
        m = re.match(r'^(CONFIG_\w+)=(.*)$', l)
        if m: d[m[1]] = m[2]; continue
        m = re.match(r'^# (CONFIG_\w+) is not set$', l)
        if m: d[m[1]] = 'n'
    return d
old, new = load(sys.argv[1]), load(sys.argv[2])
# Derleme ortamının otomatik tespitleri: koda etkisi yok (Rust bu çekirdekte kapalı,
# GCC sürümü yukarıda ayrıca 15.2 olarak doğrulanıyor). Yalnızca yazdırılır.
ENV = re.compile(r'^CONFIG_(CC_VERSION_TEXT|CC_CAN_LINK(_STATIC)?|RUSTC_\w+|RUST_IS_AVAILABLE|BINDGEN_VERSION_TEXT|PAHOLE_VERSION)$')
assert old.get('CONFIG_RUST', 'n') == 'n', 'CONFIG_RUST açık: Rust tespitleri göz ardı edilemez'
# Yalnızca yeni modüllerin KENDİ kodunu etkileyen bool seçenekler (kaynakta doğrulandı):
#   MT76_LEDS: mt76 içinde IS_ENABLED() ile LED kodu; gömülü çekirdeğe dokunmaz.
ALLOW_NEW_Y = {'CONFIG_MT76_LEDS'}
bad, added, env = [], [], []
for k in sorted(set(old) | set(new)):
    if ENV.match(k) and old.get(k, 'n') != new.get(k, 'n'):
        env.append(f'{k}: {old.get(k, "(yok)")} -> {new.get(k, "(yok)")}')
old = {k: v for k, v in old.items() if not ENV.match(k)}
new = {k: v for k, v in new.items() if not ENV.match(k)}
if env: print('Derleme ortamı farkları (zararsız):\n  ' + '\n  '.join(env))
for k, v in old.items():
    nv = new.get(k, 'n')
    if nv == v: continue
    if v == 'n' and nv == 'm': added.append(f'{k}=m'); continue
    bad.append(f'{k}: {v} -> {nv}')
for k, v in new.items():
    if k not in old and v != 'n':
        if v == 'm' or (v == 'y' and k in ALLOW_NEW_Y): added.append(f'{k}={v}')
        else: bad.append(f'{k}: (yok) -> {v}')
print('Yeni modüller:\n  ' + '\n  '.join(sorted(added)))
if bad:
    print('HATA: çekirdeğe gömülü ayarlar değişiyor, bu yolla yapılamaz:\n  ' + '\n  '.join(sorted(bad)))
    sys.exit(1)
PY
grep -q "^CONFIG_LOCALVERSION=\"-cpr\"" .config

# 4) Derleme
make -j"$(nproc)" Image modules
[ "$(make -s kernelrelease)" = "$KREL" ] || { echo "HATA: kernelrelease $(make -s kernelrelease)"; exit 1; }
rm -rf "$B/mods"
make -s modules_install INSTALL_MOD_PATH="$B/mods" INSTALL_MOD_STRIP=1

# 5) Yalnızca cihazda olmayan modülleri topla
cd "$B/mods/lib/modules/$KREL"
find kernel -name '*.ko*' | sort > "$B/built.txt"
sort "$ROOT/kernel/stick-$KREL.modules" > "$B/stick.txt"
comm -23 "$B/built.txt" "$B/stick.txt" > "$B/new.txt"
echo "Cihazda olmayan modüller ($(wc -l < "$B/new.txt")):"; cat "$B/new.txt"
[ -s "$B/new.txt" ] || { echo "HATA: yeni modül yok"; exit 1; }

STAGE="$B/stage"; rm -rf "$STAGE"; mkdir -p "$STAGE/updates"
while read -r f; do
    vm=$(modinfo -F vermagic "$f")
    [ "$vm" = "$VERMAGIC" ] || { echo "HATA: $f vermagic '$vm'"; exit 1; }
    mkdir -p "$STAGE/updates/$(dirname "${f#kernel/}")"
    cp "$f" "$STAGE/updates/${f#kernel/}"
done < "$B/new.txt"
cp "$B/new.txt" "$STAGE/MODULES.txt"
for f in $(cat "$B/new.txt"); do printf '%s\t%s\n' "$(basename "$f")" "$(modinfo -F depends "$f")"; done > "$STAGE/DEPENDS.txt"
{
    echo "kernel:  $KREPO $KBRANCH @ $(git -C "$B/linux" rev-parse HEAD) + CPR patch"
    echo "config:  kernel/stick-$KREL.config + $EXTRA"
    echo "gcc:     $(gcc --version | head -1)"
    echo "tarih:   $(date -u +%FT%TZ)"
} > "$STAGE/BUILD-INFO.txt"

tar -C "$STAGE" -czf "$OUT/modules-$KREL.tar.gz" .
(cd "$OUT" && sha256sum "modules-$KREL.tar.gz" > SHA256SUMS)
ls -la "$OUT"; cat "$STAGE/DEPENDS.txt"
