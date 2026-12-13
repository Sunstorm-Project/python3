PKG_CODE="SSTpy3"
VERSION="3.14.11"
URL="https://www.python.org/ftp/python/${VERSION}/Python-${VERSION}.tgz"
SHA256="f5ef0f2eee3292c1f4bc08318f5325fa1fbb050d1f1182ec44f261492281a1c4"
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Build strategy: three-stage (same pattern as perl).
#
#   Stage 1 — host build (here, Linux):
#     Configure and build a native x86_64 Linux CPython with the TARGET
#     prefix (/opt/sst).  This produces the full standard library (.py files),
#     compiled bytecode (.pyc), and _sysconfigdata with target info.  The
#     host binary is discarded afterwards.
#
#   Stage 2 — cross-compile attempt (here, Linux):
#     Python 3.13 supports --with-build-python for cross-compilation.
#     We point it at the host python3 from Stage 1, configure for
#     sparc-sun-solaris2.7, and build a SPARC ELF python3 binary.  If it
#     succeeds, the stub is replaced with the real SPARC binary and the
#     finalize step skips its native build entirely.
#
#   Stage 3 — native fallback (finalize job, Solaris VM):
#     If Stage 2 fails or produces the wrong binary, a stub script is left
#     in place.  build-packages.yml detects the marker file and builds
#     python3 natively on the running Solaris 7 VM.  The resulting SPARC
#     binary replaces the stub before make-packages.sh --finalize packs
#     the .pkg.

build_python3() {
    banner "Building: python3 ${VERSION}"
    local staging_dest="${STAGING}/python3"
    local source_dir_name="Python-${VERSION}"
    local source_tarball="${SOURCES}/${source_dir_name}.tgz"
    local host_install_dir="${WORK}/python3-host-install"
    local host_build_dir="${WORK}/${source_dir_name}"
    local cross_build_dir="${WORK}/python3-cross-build"

    rm -rf "${staging_dest}" "${host_build_dir}" "${host_install_dir}" "${cross_build_dir}"

    # Ensure dependency headers and libraries are in the sysroot
    ensure_deps python3

    download "${URL}" "${source_tarball}"
    verify_sha256 "${source_tarball}" "${SHA256}"
    cd "$WORK" && tar xf "${source_tarball}"

    # ==================================================================
    # Stage 1: Host build (native x86_64 Linux)
    #
    # Build a full CPython on the build host.  This produces:
    #   - lib/python3.14/ with .py stdlib and .pyc bytecode
    #   - a host python3 binary needed by Stage 2's --with-build-python
    # ==================================================================
    log "  Stage 1: Configuring python3 (host build, target prefix ${PREFIX})..."
    cd "${host_build_dir}"

    # Run Stage 1 (host build) inside a subshell that unsets the SPARC-
    # sysroot pkg-config exports from common.sh.  Python's setup.py auto-
    # probes optional modules (lzma, zlib, sqlite, ...) via pkg-config,
    # which returns -L/opt/sysroot-build/opt/sst/lib pointing at SPARC
    # libraries; host gcc then refuses them as "skipping incompatible".
    # Clearing these vars lets Stage 1 pick up host-native libs from
    # the default system pkg-config paths.
    #
    # Also override the SPARC cross toolchain env vars from common.sh
    # (CC/CXX/AR/AS/LD/RANLIB/STRIP/NM) so Stage 1 actually uses /usr/bin
    # gcc/g++ for the x86_64 host build.  Without this, configure runs
    # `checking whether the C compiler works... no` because the SPARC
    # cross-gcc emits SPARC ELF the host can't run.
    (
        unset PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_LIBDIR PKG_CONFIG_PATH
        unset CC CXX AR AS LD RANLIB STRIP NM CPPFLAGS CFLAGS CXXFLAGS LDFLAGS LIBS
        ./configure \
            --prefix="${PREFIX}" \
            --disable-optimizations \
            --with-ensurepip=no \
            --disable-ipv6 \
            --without-doc-strings \
            > "${LOGS}/python3-host-configure.log" 2>&1
    ) || { log "  Host configure FAILED. Last 50 lines:"; tail -50 "${LOGS}/python3-host-configure.log"; return 1; }

    log "  Stage 1: Building python3 (host)..."
    (
        unset PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_LIBDIR PKG_CONFIG_PATH
        unset CC CXX AR AS LD RANLIB STRIP NM CPPFLAGS CFLAGS CXXFLAGS LDFLAGS LIBS
        logged_make "${LOGS}/python3-host-make.log" -j"${NPROC}"
    )

    log "  Stage 1: Installing python3 to host staging area..."
    (
        unset PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_LIBDIR PKG_CONFIG_PATH
        unset CC CXX AR AS LD RANLIB STRIP NM CPPFLAGS CFLAGS CXXFLAGS LDFLAGS LIBS
        logged_make "${LOGS}/python3-host-install.log" install DESTDIR="${host_install_dir}"
    )

    local host_python_binary="${host_install_dir}${PREFIX}/bin/python3"
    if [ ! -x "${host_python_binary}" ]; then
        log "  ERROR: Host python3 binary not found at ${host_python_binary}"
        return 1
    fi
    log "  Stage 1: Host python3 binary: $(file "${host_python_binary}")"

    # ==================================================================
    # Stage 2: Cross-compile (x86_64 → SPARC Solaris 7)
    #
    # Use --with-build-python pointing to the host binary from Stage 1.
    # Python's cross-compilation support uses the build python to run
    # freeze_importlib, generate bytecode, etc.
    # ==================================================================
    local cross_compile_succeeded=false

    if _try_cross_python3 "${host_python_binary}" "${staging_dest}"; then
        cross_compile_succeeded=true
        log "  Stage 2 cross-compile succeeded — finalize step will skip native python3 build"
    else
        log "  Stage 2 cross-compile skipped or failed — preparing stub for native build"

        # Fall back to using the host-built stdlib with stub binaries.
        # Copy the entire host install tree as our staging base.
        mkdir -p "${staging_dest}"
        cp -a "${host_install_dir}/." "${staging_dest}/"
    fi

    # ==================================================================
    # Replace all python3 binaries with stubs unless cross-compile succeeded
    # ==================================================================
    if [ "${cross_compile_succeeded}" = "false" ]; then
        local python_bin_dir="${staging_dest}${PREFIX}/bin"
        local binary_name
        for binary_name in python3 python3.14; do
            if [ -f "${python_bin_dir}/${binary_name}" ]; then
                rm -f "${python_bin_dir}/${binary_name}"
            fi
            cat > "${python_bin_dir}/${binary_name}" << 'STUB'
#!/bin/sh
echo "python3: SPARC native binary not yet installed." >&2
echo "         Run the build-packages finalize step on the Solaris VM." >&2
exit 1
STUB
            chmod 755 "${python_bin_dir}/${binary_name}"
        done

        # Preserve the source tarball path so the finalize step can copy it
        # to Solaris without re-downloading.
        local marker_file="${staging_dest}${PREFIX}/lib/.python3-native-build-src"
        echo "${source_tarball}" > "${marker_file}"
        log "  Wrote native-build marker: ${marker_file}"

        # Purge x86_64-linux-gnu compiled extension modules + static archives
        # that the host build leaves behind.  These are wrong-arch for
        # Solaris SPARC and pkg_staging()'s artifact-integrity check flags
        # every one of them.  The finalize VM will rebuild them natively.
        local staging_python_lib="${staging_dest}${PREFIX}/lib/python3.14"
        if [ -d "${staging_python_lib}/lib-dynload" ]; then
            find "${staging_python_lib}/lib-dynload" -name '*.cpython-*-x86_64-linux-gnu.so' -delete
        fi
        rm -rf "${staging_dest}${PREFIX}/lib/python3.14/config-3.14-x86_64-linux-gnu"
        rm -f  "${staging_dest}${PREFIX}/lib/libpython3.14.a"
    fi

    # Remove test suite to save space (~30 MB)
    rm -rf "${staging_dest}${PREFIX}/lib/python3.14/test"
    rm -rf "${staging_dest}${PREFIX}/lib/python3.14/ctypes/test"
    rm -rf "${staging_dest}${PREFIX}/lib/python3.14/distutils/tests"
    rm -rf "${staging_dest}${PREFIX}/lib/python3.14/idlelib/idle_test"
    rm -rf "${staging_dest}${PREFIX}/lib/python3.14/lib2to3/tests"
    rm -rf "${staging_dest}${PREFIX}/lib/python3.14/unittest/test"
    rm -rf "${staging_dest}${PREFIX}/lib/python3.14/sqlite3/test"
    rm -rf "${staging_dest}${PREFIX}/lib/python3.14/tkinter/test"

    pkg_staging "${PKG_CODE}" "${VERSION}" "${staging_dest}" "${PACKAGES_DIR}/python3"
}

# _try_cross_python3 <host_python_binary> <staging_dest>
#
# Attempt to cross-compile the python3 binary for SPARC Solaris 7 using
# Python 3.13's --with-build-python support.  Returns 0 on success
# (staging_dest has a valid SPARC ELF python3 binary), non-zero on failure.
_try_cross_python3() {
    local host_python_binary="$1"
    local staging_dest="$2"
    local source_dir_name="Python-${VERSION}"
    local cross_source_dir="${WORK}/python3-cross-src"
    local cross_build_dir="${WORK}/python3-cross-build"

    log "  Stage 2: Cross-compiling SPARC python3 binary..."

    # Extract a fresh source tree for the cross build.
    # Remove the host build directory first — Stage 1 built in
    # ${WORK}/${source_dir_name} and left .o files, the python
    # executable, and frozen_modules/*.h behind.  If we extract the
    # tarball (which also creates ${WORK}/${source_dir_name}) on top
    # of the old tree, tar merges rather than replaces, and the stale
    # Stage 1 artifacts survive into the cross source dir.  Python's
    # out-of-tree build then rejects the "not clean" source tree.
    rm -rf "${cross_source_dir}" "${cross_build_dir}" "${WORK}/${source_dir_name}"
    cd "$WORK" && tar xf "${SOURCES}/${source_dir_name}.tgz"
    mv "${WORK}/${source_dir_name}" "${cross_source_dir}"
    patch -d "${cross_source_dir}" -p1 < "${PKG_DIR}/perfmap-nofollow.patch" || return 1

    mkdir -p "${cross_build_dir}"
    cd "${cross_build_dir}"

    # ==========================================================================
    # Patch configure.ac: Python 3.13 has hard-coded cross-compile whitelists
    # that reject sparc-sun-solaris2.7.  Two patches needed:
    #   1. MACHDEP platform whitelist (lines ~320-345)
    #   2. _PYTHON_HOST_PLATFORM whitelist (lines ~740-784)
    # ==========================================================================
    log "    Patching configure.ac for Solaris cross-compilation..."
    cd "${cross_source_dir}"

    # Python 3.13 has two hard-coded cross-compile whitelists in configure.ac
    # that reject sparc-sun-solaris2.7, each shaped as:
    #     *)
    #         # for now, limit cross builds to known configurations
    #         MACHDEP="unknown"
    #         AC_MSG_ERROR([cross build not supported for $host])
    #     esac
    # The first (MACHDEP) ends with `\tac_sys_release=`; the second
    # (_PYTHON_HOST_PLATFORM) ends with `\t_PYTHON_HOST_PLATFORM=`.
    # We insert a new `*-*-solaris*|*-sun-sunos*)` arm BEFORE the `*)`
    # catch-all in each. Using perl multi-line regex anchored on the
    # trailing context so the two arms get the right body variable
    # (ac_sys_system vs _host_ident) and we don't land inside the `*)`
    # arm's own body (which is the bug with sed -i '/AC_MSG_ERROR/i').
    perl -0777 -i -pe '
        s{(\n\t)\*\)\n\t\t\# for now, limit cross builds to known configurations\n\t\tMACHDEP="unknown"\n\t\tAC_MSG_ERROR\(\[cross build not supported for \$host\]\)\n\tesac\n\tac_sys_release=}{$1*-*-solaris*|*-sun-sunos*)\n\t\tac_sys_system=SunOS\n\t\t;;$1*)\n\t\t# for now, limit cross builds to known configurations\n\t\tMACHDEP="unknown"\n\t\tAC_MSG_ERROR([cross build not supported for \$host])\n\tesac\n\tac_sys_release=};
        s{(\n\t)\*\)\n\t\t\# for now, limit cross builds to known configurations\n\t\tMACHDEP="unknown"\n\t\tAC_MSG_ERROR\(\[cross build not supported for \$host\]\)\n\tesac\n\t_PYTHON_HOST_PLATFORM=}{$1*-*-solaris*|*-sun-sunos*)\n\t\t_host_ident=\$host_cpu\n\t\t;;$1*)\n\t\t# for now, limit cross builds to known configurations\n\t\tMACHDEP="unknown"\n\t\tAC_MSG_ERROR([cross build not supported for \$host])\n\tesac\n\t_PYTHON_HOST_PLATFORM=};
    ' configure.ac

    # Verify both patches actually landed — perl -pe silently no-ops on
    # a non-match, which would let a broken configure.ac through.
    if ! grep -q '\*-\*-solaris\*|\*-sun-sunos\*)' configure.ac; then
        log "    ERROR: configure.ac Solaris arm insertion did not match"
        log "    Upstream Python configure.ac may have changed the catch-all shape"
        return 1
    fi

    # Regenerate configure from patched configure.ac
    # Python 3.13 requires autoconf-archive for autoreconf
    if ! dpkg -s autoconf-archive >/dev/null 2>&1; then
        log "    Installing autoconf-archive..."
        apt-get update -qq && apt-get install -y -qq autoconf-archive >/dev/null 2>&1 || true
    fi
    log "    Regenerating configure script..."
    if ! autoreconf -fi > "${LOGS}/python3-autoreconf.log" 2>&1; then
        log "    autoreconf FAILED — patching generated configure directly"
        tail -20 "${LOGS}/python3-autoreconf.log"
        # Fallback: patch the generated configure script directly.
        # The generated configure has two catch-all blocks shaped:
        #     *)
        #         # for now, limit cross builds to known configurations
        #         MACHDEP="unknown"
        #         as_fn_error ... "cross build not supported for $host" ...
        #     esac
        # The first ends with `ac_sys_release=`, the second with
        # `_PYTHON_HOST_PLATFORM=`.  Insert a Solaris arm before each
        # `*)` catch-all using perl (sed can't match multi-line).
        perl -0777 -i -pe '
            s{(\t)\*\)\n\t\t# for now, limit cross builds to known configurations\n\t\tMACHDEP="unknown"\n\t\tas_fn_error [^\n]+\n\tesac\n\tac_sys_release=}{$1*-*-solaris*|*-sun-sunos*)\n\t\tac_sys_system=SunOS\n\t\t;;\n$1*)\n\t\t# for now, limit cross builds to known configurations\n\t\tMACHDEP="unknown"\n\t\tas_fn_error \$? "cross build not supported for \$host" "\$LINENO" 5\n\tesac\n\tac_sys_release=}s;
            s{(\t)\*\)\n\t\t# for now, limit cross builds to known configurations\n\t\tMACHDEP="unknown"\n\t\tas_fn_error [^\n]+\n\tesac\n\t_PYTHON_HOST_PLATFORM=}{$1*-*-solaris*|*-sun-sunos*)\n\t\t_host_ident=\$host_cpu\n\t\t;;\n$1*)\n\t\t# for now, limit cross builds to known configurations\n\t\tMACHDEP="unknown"\n\t\tas_fn_error \$? "cross build not supported for \$host" "\$LINENO" 5\n\tesac\n\t_PYTHON_HOST_PLATFORM=}s;
        ' "${cross_source_dir}/configure"
        if ! grep -q 'solaris\*|' "${cross_source_dir}/configure"; then
            log "    WARNING: configure fallback patch did not match — Stage 2 will fail"
        fi
    fi

    # Patch Lib/sysconfig/__init__.py for Solaris cross-build.
    # When _PYTHON_HOST_PLATFORM is set, get_platform() parses osname/machine
    # out of it and sets release=None. The sunos branch then unconditionally
    # reads release[0] → TypeError during `make pybuilddir.txt` which runs
    # `python -m sysconfig --generate-posix-vars` with
    # _PYTHON_HOST_PLATFORM=sunos-sparc. Return the env var directly when
    # release is None instead of trying to transform it.
    local sysconfig_py="${cross_source_dir}/Lib/sysconfig/__init__.py"
    perl -i -pe '
        if (!$done && /^(\s+)elif osname\[:5\] == "sunos":/) {
            my $ind = $1;
            $_ .= "${ind}    if release is None:\n";
            $_ .= "${ind}        return os.environ[\"_PYTHON_HOST_PLATFORM\"]\n";
            $done = 1;
        }
    ' "${sysconfig_py}"
    if ! grep -q 'if release is None:' "${sysconfig_py}"; then
        log "    ERROR: sysconfig.py sunos-cross patch did not match"
        log "    Upstream get_platform() layout may have changed"
        return 1
    fi

    cd "${cross_build_dir}"

    local cross_cppflags="${COMMON_CPPFLAGS}"
    local cross_cflags="${COMMON_CFLAGS}"
    local cross_ldflags="${COMMON_LDFLAGS}"
    local cross_libs="${COMMON_LIBS}"

    log "    Configuring python3 for cross-compilation..."
    # Loads the libsolcompat-provided POSIX function probes (faccessat,
    # accept4, getentropy, openpty, ...), Linux-only =no probes
    # (epoll_create, sendfile, ...), and the IPv6 / strerror probes.
    # Anything python3-specific (interpreter ABI probes, struct dirent
    # quirks, /dev/ptmx file checks) stays inline below.
    source_sst_cache
    # Solaris 7 link.h pulls in libelf.h, which rejects 64-bit file offsets.
    # Keep Python large-file support and omit the optional ctypes DLL iterator.
    export ac_cv_func_dl_iterate_phdr=no
    # ncurses pkg-config embeds the build sysroot in its rpath. Use the
    # target libraries directly with the common /opt/sst/lib runtime path.
    export CURSES_LIBS="-lncursesw" PANEL_LIBS="-lpanelw -lncursesw"
    export LINKFORSHARED="-Wl,--export-dynamic"
    "${cross_source_dir}/configure" \
        --host="${TARGET}" \
        --build="${BUILD}" \
        --prefix="${PREFIX}" \
        --with-sysroot="${SYSROOT}" \
        --with-build-python="${host_python_binary}" \
        --with-system-expat \
        --with-system-ffi \
        --with-ensurepip=no \
        --disable-ipv6 \
        --disable-optimizations \
        --without-doc-strings \
        CC="${CC}" \
        CXX="${CXX}" \
        AR="${AR}" \
        AS="${AS}" \
        LD="${LD}" \
        RANLIB="${RANLIB}" \
        STRIP="${STRIP}" \
        NM="${NM}" \
        CPPFLAGS="${cross_cppflags}" \
        CFLAGS="${cross_cflags}" \
        LDFLAGS="${cross_ldflags}" \
        LIBREADLINE_LIBS="-lreadline -lncurses" \
        LIBS="${cross_libs} -lposix4 -lpthread" \
        LDSHARED="${CC} -shared" \
        LDCXXSHARED="${CXX} -shared" \
        BLDSHARED="${CC} -shared" \
        > "${LOGS}/python3-cross-configure.log" 2>&1 \
    || {
        log "    Cross configure FAILED. Last 50 lines:"
        tail -50 "${LOGS}/python3-cross-configure.log"
        return 1
    }

    log "    Building python3 (cross)..."
    if ! make -j"${NPROC}" > "${LOGS}/python3-cross-make.log" 2>&1; then
        log "    Cross make FAILED. Last 50 lines:"
        tail -50 "${LOGS}/python3-cross-make.log"
        return 1
    fi

    # Verify the output is genuinely a SPARC ELF binary
    local cross_python_binary="${cross_build_dir}/python"
    if [ ! -f "${cross_python_binary}" ]; then
        cross_python_binary="${cross_build_dir}/python3"
    fi
    if [ ! -f "${cross_python_binary}" ]; then
        log "    Cross-compiled python3 binary not found in ${cross_build_dir}"
        return 1
    fi

    if ! file "${cross_python_binary}" 2>/dev/null | grep -qi sparc; then
        log "    Built binary is not SPARC ELF ($(file "${cross_python_binary}" 2>/dev/null)) — Stage 2 discarded"
        return 1
    fi

    log "    Cross-compiled binary verified: $(file "${cross_python_binary}" | sed 's/.*: //')"

    # Install the cross-built tree to staging
    log "    Installing cross-built python3 to staging..."
    if ! make install DESTDIR="${staging_dest}" > "${LOGS}/python3-cross-install.log" 2>&1; then
        log "    Cross install FAILED. Last 30 lines:"
        tail -30 "${LOGS}/python3-cross-install.log"
        return 1
    fi

    # Strip sysroot paths from _sysconfigdata so pip works on target hardware.
    # The cross-compile embeds --sysroot=/opt/sysroot-build which doesn't exist
    # on the real SPARCstation.
    log "    Cleaning sysroot paths from _sysconfigdata..."
    local sysconfigdata_file
    for sysconfigdata_file in "${staging_dest}${PREFIX}"/lib/python3.14/_sysconfigdata_*.py; do
        if [ -f "${sysconfigdata_file}" ]; then
            sed -i "s|--sysroot=${SYSROOT}||g" "${sysconfigdata_file}"
            sed -i "s|${SYSROOT}||g" "${sysconfigdata_file}"
            log "    Cleaned: $(basename "${sysconfigdata_file}")"
        fi
    done

    # Resolve the upstream python3 symlink when checking the installed ELF.
    local python_bin_dir="${staging_dest}${PREFIX}/bin"
    local installed_python="${python_bin_dir}/python3"
    if [ -f "${installed_python}" ] && file -L "${installed_python}" 2>/dev/null | grep -qi sparc; then
        log "    Installed: $(file -L "${installed_python}" | sed 's/.*: //')"
        return 0
    fi

    # Keep the actual interpreter at the versioned path and point the
    # unversioned entry at it. Remove both entries before copying so an
    # existing symlink cannot redirect the destination.
    log "    Installed binary is not SPARC ELF — restoring the cross-built interpreter"
    rm -f "${installed_python}" "${python_bin_dir}/python3.14" || return 1
    install -m 0755 "${cross_python_binary}" "${python_bin_dir}/python3.14" || return 1
    ln -s python3.14 "${installed_python}" || return 1

    return 0
}
