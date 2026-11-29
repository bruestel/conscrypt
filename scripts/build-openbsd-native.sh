#!/bin/sh
#
# Builds the Conscrypt JNI library on the current host (meant for OpenBSD,
# but works on any Unix with clang/gcc). Given a conscrypt-openjdk-uber jar,
# it also adds the library to a copy of that jar, so the jar runs on this
# platform too.
#
# Usage:
#   scripts/build-openbsd-native.sh                      # only build the library
#   scripts/build-openbsd-native.sh <conscrypt-openjdk-uber-X.jar> [output.jar]
#
# With a jar, run it from a checkout of the Conscrypt version the jar was built
# from (e.g. the 2.6.20260113 branch for conscrypt-openjdk-uber-2.6.0-20260113.jar).
# The library ends up in $WORK_DIR/libconscrypt_openjdk_jni-<os>-<arch>.so.
#
# Requirements (OpenBSD):
#   pkg_add git cmake ninja jdk          # jdk-17 or jdk-21; clang++ is in base
#
# Environment overrides:
#   JAVA_HOME      JDK to use (default: guessed from /usr/local/jdk-*)
#   CXX            C++ compiler (default: c++)
#   BORINGSSL_REV  BoringSSL commit (default: BoringSSL-Version from the jar)
#   BORINGSSL_DIR  existing BoringSSL checkout to use instead of cloning
#   NO_ASM=1       build BoringSSL without assembly (if the asm build fails)
#   WORK_DIR       build directory (default: ./build-native-<os>-<arch>)
#   JOBS           parallel compile jobs

set -eu

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*"; }

IN_JAR=${1:-}
if [ -n "$IN_JAR" ]; then
    [ -f "$IN_JAR" ] || die "jar not found: $IN_JAR"
    case $IN_JAR in /*) ;; *) IN_JAR=$PWD/$IN_JAR ;; esac
fi

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$SCRIPT_DIR/.." && pwd)
JNI_SRC=$REPO/common/src/jni
[ -d "$JNI_SRC/main/cpp/conscrypt" ] || die "Conscrypt JNI sources not found under $JNI_SRC"

# --- Platform names, as Conscrypt's HostProperties computes them ------------

case $(uname -s) in
    OpenBSD) OS=openbsd ;;
    FreeBSD) OS=freebsd ;;
    NetBSD)  OS=netbsd ;;
    Linux)   OS=linux ;;
    *) die "unsupported OS: $(uname -s)" ;;
esac
case $(uname -m) in
    amd64|x86_64)  ARCH=x86_64 ;;
    arm64|aarch64) ARCH=aarch_64 ;;
    *) die "unsupported architecture: $(uname -m)" ;;
esac
LIB_NAME=libconscrypt_openjdk_jni-$OS-$ARCH.so

OUT_JAR=
if [ -n "$IN_JAR" ]; then
    if [ $# -ge 2 ]; then
        OUT_JAR=$2
    else
        OUT_JAR=$(dirname "$IN_JAR")/$(basename "$IN_JAR" .jar)-$OS-$ARCH.jar
    fi
    case $OUT_JAR in /*) ;; *) OUT_JAR=$PWD/$OUT_JAR ;; esac
    [ "$OUT_JAR" != "$IN_JAR" ] || die "output jar must differ from input jar"
fi

WORK_DIR=${WORK_DIR:-$PWD/build-native-$OS-$ARCH}
mkdir -p "$WORK_DIR"
WORK_DIR=$(cd "$WORK_DIR" && pwd)

CXX=${CXX:-c++}
if [ -z "${JOBS:-}" ]; then
    JOBS=$(sysctl -n hw.ncpuonline 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
fi

# --- Tools ------------------------------------------------------------------

if [ -z "${JAVA_HOME:-}" ]; then
    for d in /usr/local/jdk-25 /usr/local/jdk-21 /usr/local/jdk-17 /usr/local/jdk-11; do
        if [ -x "$d/bin/javac" ]; then JAVA_HOME=$d; break; fi
    done
fi
if [ -z "${JAVA_HOME:-}" ] && command -v javac >/dev/null 2>&1; then
    JAVA_HOME=$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")
fi
[ -n "${JAVA_HOME:-}" ] && [ -f "$JAVA_HOME/include/jni.h" ] ||
    die "no JDK found, set JAVA_HOME (needs include/jni.h)"
JNI_MD=$(find "$JAVA_HOME/include" -name jni_md.h | head -n 1)
[ -n "$JNI_MD" ] || die "jni_md.h not found under $JAVA_HOME/include"
JNI_MD_DIR=$(dirname "$JNI_MD")

for tool in cmake ninja "$CXX"; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' not found"
done
if [ -z "${BORINGSSL_DIR:-}" ]; then
    command -v git >/dev/null 2>&1 || die "'git' not found (needed to clone BoringSSL)"
fi

info "Platform:  $OS-$ARCH"
info "JDK:       $JAVA_HOME"
info "Compiler:  $(command -v "$CXX")"

# --- Read the jar manifest ----------------------------------------------------

JAR_BORINGSSL=
if [ -n "$IN_JAR" ]; then
    mkdir -p "$WORK_DIR/manifest"
    (cd "$WORK_DIR/manifest" && "$JAVA_HOME/bin/jar" xf "$IN_JAR" META-INF/MANIFEST.MF)
    MANIFEST=$WORK_DIR/manifest/META-INF/MANIFEST.MF
    manifest_value() {
        sed -n "s/^$1: *//p" "$MANIFEST" | tr -d '\r'
    }
    JAR_VERSION=$(manifest_value Implementation-Version)
    JAR_BORINGSSL=$(manifest_value BoringSSL-Version)
    REPO_VERSION=$(sed -n 's/^ *version *= *"\(.*\)".*/\1/p' "$REPO/build.gradle" | head -n 1)

    info "Jar:       $(basename "$IN_JAR") (version ${JAR_VERSION:-unknown})"
    if [ -n "$JAR_VERSION" ] && [ -n "$REPO_VERSION" ] && [ "$JAR_VERSION" != "$REPO_VERSION" ]; then
        echo "warning: jar version $JAR_VERSION differs from source version $REPO_VERSION;" >&2
        echo "         the JNI code must match the jar's Java classes." >&2
    fi

    if unzip_list=$("$JAVA_HOME/bin/jar" tf "$IN_JAR") &&
            echo "$unzip_list" | grep -q '^META-INF/.*\.\(SF\|RSA\|EC\|DSA\)$'; then
        die "the jar is signed; adding a file would break the signature"
    fi
fi

# --- BoringSSL ----------------------------------------------------------------

BORINGSSL_REV=${BORINGSSL_REV:-$JAR_BORINGSSL}
if [ -n "${BORINGSSL_DIR:-}" ]; then
    BSSL=$BORINGSSL_DIR
else
    BSSL=$WORK_DIR/boringssl
    if [ ! -d "$BSSL/.git" ]; then
        info "Cloning BoringSSL"
        git clone --filter=blob:none --no-checkout \
            https://boringssl.googlesource.com/boringssl "$BSSL"
    fi
    if [ -n "$BORINGSSL_REV" ]; then
        info "Checking out BoringSSL $BORINGSSL_REV"
        git -C "$BSSL" fetch --quiet origin "$BORINGSSL_REV" 2>/dev/null || true
        git -C "$BSSL" checkout --quiet --force "$BORINGSSL_REV"
    else
        echo "warning: no BoringSSL revision given, using main" >&2
        git -C "$BSSL" checkout --quiet --force origin/HEAD
    fi
fi
[ -f "$BSSL/CMakeLists.txt" ] || die "no BoringSSL sources in $BSSL"

BSSL_BUILD=$WORK_DIR/boringssl-build
CMAKE_ARGS="-DCMAKE_POSITION_INDEPENDENT_CODE=TRUE -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF"
[ "${NO_ASM:-0}" = 1 ] && CMAKE_ARGS="$CMAKE_ARGS -DOPENSSL_NO_ASM=1"

info "Building BoringSSL"
# shellcheck disable=SC2086
cmake -S "$BSSL" -B "$BSSL_BUILD" -GNinja $CMAKE_ARGS >/dev/null
ninja -C "$BSSL_BUILD" -j "$JOBS" ssl crypto

LIBSSL=$(find "$BSSL_BUILD" -name libssl.a | head -n 1)
LIBCRYPTO=$(find "$BSSL_BUILD" -name libcrypto.a | head -n 1)
[ -n "$LIBSSL" ] && [ -n "$LIBCRYPTO" ] || die "libssl.a/libcrypto.a not found after build"

# --- Conscrypt JNI library ----------------------------------------------------

OBJ_DIR=$WORK_DIR/obj
rm -rf "$OBJ_DIR"
mkdir -p "$OBJ_DIR"

info "Compiling Conscrypt JNI sources"
for src in "$JNI_SRC"/main/cpp/conscrypt/*.cc; do
    obj=$OBJ_DIR/$(basename "$src" .cc).o
    echo "    $(basename "$src")"
    "$CXX" -c "$src" -o "$obj" \
        -std=c++17 -O2 -fPIC -fvisibility=hidden -Wall \
        -DCONSCRYPT_OPENJDK \
        -I"$JNI_SRC/main/include" \
        -I"$JNI_SRC/unbundled/include" \
        -I"$BSSL/include" \
        -I"$JAVA_HOME/include" \
        -I"$JNI_MD_DIR"
done

LIB=$WORK_DIR/$LIB_NAME
info "Linking $LIB_NAME"
case $OS in
    linux)
        STDLIB_ARGS="-static-libstdc++ -static-libgcc -lpthread" ;;
    openbsd)
        # OpenBSD bumps shared library majors between releases, so the library
        # must not record any of them as NEEDED. The C++ runtime is linked
        # statically. libm is not used at all (--as-needed drops the -lm the
        # driver adds). The pthread functions come from libc and from the
        # libpthread the JVM has already loaded, the same way libc itself is
        # resolved.
        STDLIB_ARGS="-Wl,--as-needed -nostdlib++ /usr/lib/libc++.a /usr/lib/libc++abi.a" ;;
    *)
        STDLIB_ARGS="-lpthread" ;;
esac
# shellcheck disable=SC2086
"$CXX" -shared -o "$LIB" "$OBJ_DIR"/*.o "$LIBSSL" "$LIBCRYPTO" \
    -Wl,--exclude-libs,ALL $STDLIB_ARGS
strip "$LIB" 2>/dev/null || true

if command -v readelf >/dev/null 2>&1; then
    info "Shared library dependencies:"
    readelf -d "$LIB" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/    \1/p'
fi

if [ -z "$IN_JAR" ]; then
    info "Done: $LIB"
    exit 0
fi

# --- Patch the jar ------------------------------------------------------------

info "Writing $OUT_JAR"
STAGE=$WORK_DIR/stage
rm -rf "$STAGE"
mkdir -p "$STAGE/META-INF/native"
cp "$LIB" "$STAGE/META-INF/native/$LIB_NAME"
cp "$IN_JAR" "$OUT_JAR"
"$JAVA_HOME/bin/jar" uf "$OUT_JAR" -C "$STAGE" "META-INF/native/$LIB_NAME"

# --- Smoke test ---------------------------------------------------------------

info "Testing the jar"
TEST_DIR=$WORK_DIR/test
mkdir -p "$TEST_DIR"
cat > "$TEST_DIR/ConscryptCheck.java" <<'EOF'
import java.security.Security;
import javax.net.ssl.SSLContext;
import org.conscrypt.Conscrypt;

public class ConscryptCheck {
    public static void main(String[] args) throws Exception {
        Conscrypt.checkAvailability();
        Security.insertProviderAt(Conscrypt.newProvider(), 1);
        SSLContext ctx = SSLContext.getInstance("TLSv1.3");
        ctx.init(null, null, null);
        System.out.println("Conscrypt " + Conscrypt.version().major() + "."
                + Conscrypt.version().minor() + "." + Conscrypt.version().patch()
                + " OK, TLS provider: " + ctx.getProvider().getName());
    }
}
EOF
"$JAVA_HOME/bin/java" -cp "$OUT_JAR" "$TEST_DIR/ConscryptCheck.java" ||
    die "smoke test failed (the jar was still written to $OUT_JAR)"

info "Done: $OUT_JAR"
