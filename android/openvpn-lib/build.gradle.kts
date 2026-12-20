// ics-openvpn library module.
//
// Wraps the Java + native code of schwabe/ics-openvpn (vendored at
// android/vendor/ics-openvpn) and exposes it as an android.library so the
// app module can depend on it. Upstream ships `main/` as an
// android.application with flavor dimensions (ui/skeleton x ovpn2/ovpn23),
// SWIG codegen, and compileSdk=36 / ndkVersion=29 - none of which
// match our app. Rather than patch the submodule, this wrapper re-expresses
// the same sources as a library with our toolchain pins.
//
// Namespace is intentionally de.blinkt.openvpn so OpenVPNService,
// VpnProfile, ConfigParser and the generated BuildConfig/R classes keep
// their upstream FQNs - required because libopenvpn.so and libovpnutil.so
// look up Java classes via JNI FindClass("de/blinkt/openvpn/...") at
// JNI_OnLoad time.
//
// Sources we pull from the submodule:
//   - main/src/main/java         - all core classes (OpenVPNService,
//                                   OpenVPNThread, OpenVpnManagementThread,
//                                   VpnProfile, ConfigParser, VpnStatus...)
//   - main/src/skeleton/java     - stubs (NotImplemented, ProfileEncryption,
//                                   VariantConfig) referenced by main/
//   - main/src/main/res          - strings, layouts, drawables, xml resources
//   - main/src/skeleton/res      - flavor-specific values (attrs.xml, styles)
//   - main/src/main/aidl         - AIDL for IOpenVPNServiceInternal /
//                                   IOpenVPNStatusCallback / IOpenVPNAPIService
//   - main/src/main/cpp          - C++ via CMake (openssl, openvpn 2.x, fmt,
//                                   lzo, lz4, PIE minivpn executable)
//
// What we intentionally do NOT wire up:
//   - The `ui` flavor (activities/fragments, MPAndroidChart, viewpager2)
//     - we ship our own Compose UI on top.
//   - ICSOpenVPNApplication - our PrivycsApp already owns the Application
//     class; the work it does (status listener init + notification channels)
//     is replicated in PrivycsApp.onCreate().
//   - The upstream manifest - AndroidManifest.xml below only declares the
//     two services and one activity we actually need; the rest of upstream's
//     manifest (LaunchVPN, DisconnectVPN, RemoteAction, ExternalOpenVPNService,
//     OnBootReceiver, keepVPNAlive...) is dropped.
//
// The :app module depends on this library and calls into OpenVPNService
// via VPNLaunchHelper.startOpenVpn() (a static entry that spins up the
// service with a VpnProfile).

plugins {
    id("com.android.library")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "de.blinkt.openvpn"
    compileSdk = 34

    defaultConfig {
        minSdk = 26

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        consumerProguardFiles("consumer-rules.pro")

        // BuildConfig fields the vendor code reads at runtime. We pick the
        // ovpn2 flavor (classic C OpenVPN 2.x), so openvpn3 is false. The
        // vendor CMake still compiles the OpenVPN 3 C++ client + SWIG-generated
        // Java bindings (~5 MB extra per ABI) - we simply never invoke that
        // code path. Skipping it requires patching vendor CMakeLists.txt;
        // shipping both keeps the submodule untouched and simplifies updates.
        buildConfigField("boolean", "openvpn3", "false")

        // Upstream uses two flavor dimensions (ui/skeleton x ovpn2/ovpn23) so
        // AGP synthesises BuildConfig.FLAVOR at compile time. We ship no
        // flavors at all, so BuildConfig.FLAVOR does not exist and vendor
        // code referencing it (NativeUtils.java:66,
        // StatusListener.java:114) fails to compile with "cannot find
        // symbol: variable FLAVOR". Synthesise the field manually as a
        // constant "skeleton" string - that is the minimal-UI flavor upstream
        // uses for non-app library consumers, so the guarded code paths
        // (NativeUtils library-loading variant, StatusListener test-mode
        // shortcut) behave as if built as the skeleton flavor. Both call
        // sites only check .equals("skeleton"); the actual value just needs
        // to be a stable string.
        buildConfigField("String", "FLAVOR", "\"skeleton\"")

        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
        }

        externalNativeBuild {
            cmake {
                // NOTE: Do NOT pass `-jN` here. That is an ndk-build (Make)
                // argument; CMake's configure phase rejects it with
                // "Unknown argument -j3" and the whole build aborts before
                // a single .cpp file is compiled. Ninja (the generator AGP
                // uses for CMake) auto-parallelises to nproc at build time,
                // so no explicit job count is needed.
                //
                // C++23 matches the `set(CMAKE_CXX_STANDARD 23)` in the
                // vendor CMakeLists. Specifying it here ensures AGP's own
                // default (C++14 or whatever ships with the NDK) does not
                // silently override it.
                cppFlags += "-std=c++23"
                arguments += "-DANDROID_STL=c++_static"

                // 16 KB page alignment. Play requires it from 2027-02-01
                // for apps targeting API 35+; measured on the v1.1.5.131
                // AAB, every library from this module shipped at 4 KB
                // (0x1000) while the strongSwan ones were already at
                // 0x4000 -- upstream strongSwan sets the ndk-build
                // spelling of this switch, APP_SUPPORT_FLEXIBLE_PAGE_SIZES,
                // in its own Application.mk.
                //
                // This is the NDK's own knob rather than hand-written
                // linker flags. Verified in the installed NDK's
                // build/cmake/android-legacy.toolchain.cmake -- which is
                // the DEFAULT toolchain file on r27, android.toolchain.cmake
                // falls through to it unless ANDROID_USE_LEGACY_TOOLCHAIN_FILE
                // says otherwise:
                //
                //   if(ANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES)
                //     list(APPEND ANDROID_COMPILER_FLAGS -D__BIONIC_NO_PAGE_SIZE_MACRO)
                //     if(ANDROID_ABI STREQUAL arm64-v8a OR ANDROID_ABI STREQUAL x86_64)
                //       list(APPEND ANDROID_LINKER_FLAGS -Wl,-z,max-page-size=16384)
                //     endif()
                //   endif()
                //
                // 32-bit is deliberately untouched: the NDK gates the
                // linker flag on the 64-bit ABIs only, which matches
                // Google's requirement.
                //
                // The switch also undefines the PAGE_SIZE macro. The only
                // user of it in this tree is OpenSSL's mem_sec.c, which
                // guards it (`#ifndef PAGE_SIZE` / `#define PAGE_SIZE 4096`)
                // and separately reads the real value via
                // sysconf(_SC_PAGE_SIZE) at runtime, so nothing breaks.
                arguments += "-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON"

                // NDK 27's bionic libc declares basename/dirname/daemon/
                // gettimeofday/strsep in its sysroot headers; openvpn's own
                // src/compat/compat.h redeclares them with incompatible
                // signatures (non-const char*), so the openvpn .c files
                // fail to build with "conflicting types for 'basename'".
                // Upstream OpenVPN uses autoconf's HAVE_* probes to skip
                // the redeclarations when the platform already provides
                // them - but ics-openvpn's CMake build skips that autoconf
                // dance entirely and assumes every platform needs the
                // compat shims. Telling CMake that all five symbols ARE
                // present routes openvpn around its own shims, matching
                // what the equivalent strongSwan-lib fix does for
                // HAVE_SIGWAITINFO / HAVE_GETPWNAM_R etc.
                cFlags += listOf(
                    "-DHAVE_BASENAME",
                    "-DHAVE_DIRNAME",
                    "-DHAVE_DAEMON",
                    "-DHAVE_GETTIMEOFDAY",
                    "-DHAVE_STRSEP",
                    // syshead.h:184 gates `#include <libgen.h>` behind
                    // HAVE_LIBGEN_H. Without this define, options.c and
                    // friends pick up HAVE_DIRNAME (suppressing the
                    // compat.h declaration) but never get bionic's
                    // declaration either -> "call to undeclared function
                    // 'dirname'" at options.c:3984. basename() sneaks
                    // through because <string.h> also declares it on
                    // bionic, but dirname() is libgen-only.
                    "-DHAVE_LIBGEN_H"
                )
            }
        }
    }

    // NDK 27.3 is what strongswan-lib already pins. Keeping both native
    // modules on the same NDK avoids pulling two NDK installs via sdkmanager
    // and keeps libc++ runtime linkage consistent across .so boundaries.
    ndkVersion = "27.3.13750724"

    externalNativeBuild {
        cmake {
            // Point straight at the submodule's CMakeLists. CMake expands
            // `../../../build/ovpnassets` inside the vendor's CMakeLists.txt
            // to vendor/ics-openvpn/main/build/ovpnassets - we mirror that
            // path below in sourceSets.main.assets.srcDirs so the PIE
            // `pie_openvpn.<abi>` binary gets packaged into the APK.
            path = file("../vendor/ics-openvpn/main/src/main/cpp/CMakeLists.txt")
            // Pin a CMake version that supports both the vendor's
            // cmake_minimum_required(3.4.1) and our CXX_STANDARD 23 request.
            // AGP 8.x's bundled 3.22.1 works fine.
            version = "3.22.1"
        }
    }

    buildFeatures {
        aidl = true         // AIDL interfaces: IOpenVPNServiceInternal,
                            // IOpenVPNStatusCallback, IOpenVPNAPIService
        buildConfig = true  // BuildConfig.openvpn3 is read by VpnProfile at runtime
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    // Vendor res/ ships `mipmap-anydpi-v26/ic_launcher.xml` pointing at
    // ics-openvpn's own logo. On API 26+ (= our minSdk) Android's resource
    // qualifier resolver prefers `anydpi-v26` over the density PNGs, so
    // vendor's adaptive icon wins in the manifest merger and the launcher
    // shows an OpenVPN logo instead of Privycs. Same class of bug we had
    // with strongswan-lib - solved the same way: Sync vendor/res/ into a
    // build-dir copy with the conflicting launcher XML excluded, and use
    // the filtered copy in sourceSets instead of vendor directly.
    val openvpnResFiltered = layout.buildDirectory.dir("generated/openvpnRes")
    val syncOpenvpnRes = tasks.register<Sync>("syncOpenvpnRes") {
        outputs.upToDateWhen { false }
        from("../vendor/ics-openvpn/main/src/main/res") {
            // Strip EVERY launcher icon variant vendor ships, not just the
            // adaptive-icon XML. First iteration (iter 2) only excluded the
            // mipmap-anydpi-v26 XML files and still shipped the OpenVPN
            // raster PNGs under mipmap-*dpi-v4/ic_launcher{,_round}.png.
            // Those PNGs have a -v4 qualifier that AAPT treats as more
            // specific than our app's plain mipmap-*dpi/ic_launcher.png,
            // so vendor won the resource-merge on all modern devices and
            // the launcher kept showing the OpenVPN logo. Dropping the
            // adaptive XML + round XML + every raster-PNG launcher from
            // the vendor tree lets our app's own mipmap-*dpi/ic_launcher
            // PNGs win unopposed.
            exclude("mipmap-anydpi-v26/ic_launcher.xml")
            exclude("mipmap-anydpi-v26/ic_launcher_round.xml")
            exclude("**/ic_launcher.png")
            exclude("**/ic_launcher_round.png")
            // mipmap-xxxhdpi-v26/ic_launcher_bg.png + ic_launcher_fg.png
            // are the adaptive-icon layer sources. Without the anydpi-v26
            // XML they are unreferenced, but shipping them still bloats
            // the APK with OpenVPN branding - drop.
            exclude("**/ic_launcher_bg.png")
            exclude("**/ic_launcher_fg.png")
        }
        into(openvpnResFiltered)
    }
    tasks.matching { it.name == "preBuild" }.configureEach {
        dependsOn(syncOpenvpnRes)
    }

    // v0.9.15.49: filter vendor Java sources so we can replace a single
    // file (OpenVPNService.java) with a patched copy under
    // openvpn-lib/src/main/java/de/blinkt/openvpn/core/OpenVPNService.java.
    // Mirror's the syncOpenvpnRes pattern above.
    //
    // The patch makes OpenVPNService exit cleanly when Android auto-restarts
    // it with a null intent and there's no profile to resume — without it
    // the post-disconnect zombie service holds Android's VPN slot in
    // "Assuming always on" limbo, and a subsequent WG/AWG bringup from
    // PrivycsVpnService races against it, causing Android to destroy
    // PrivycsVpnService as a "redundant" VpnService. Symptom: WiFi-only,
    // OpenVPN -> WG/AWG pill switch, "Connection Failed Job Cancelled".
    //
    // Submodule stays unmodified — vendor reference at the upstream commit
    // pin still works. Future ics-openvpn updates: refresh this override
    // file from upstream, re-apply the small patch hunk.
    val openvpnJavaFiltered = layout.buildDirectory.dir("generated/openvpnJava")
    val syncOpenvpnJava = tasks.register<Sync>("syncOpenvpnJava") {
        outputs.upToDateWhen { false }
        from("../vendor/ics-openvpn/main/src/main/java") {
            exclude("de/blinkt/openvpn/core/OpenVPNService.java")
        }
        into(openvpnJavaFiltered)
    }
    tasks.matching { it.name == "preBuild" }.configureEach {
        dependsOn(syncOpenvpnJava)
    }

    sourceSets {
        getByName("main") {
            // Skeleton flavor sources provide NotImplemented / ProfileEncryption
            // / VariantConfig stubs that main/ references - without them the
            // full Java tree does not compile.
            //
            // `src/main/java` (this module's own sources) holds small bridge
            // classes in the de.blinkt.openvpn.* package - same package as the
            // vendor code, so they can call package-private APIs our app
            // module cannot reach (notably StatusListener.init).
            // v0.9.15.49: vendor Java tree routes through openvpnJavaFiltered
            // (Sync task above) which excludes OpenVPNService.java. The
            // local src/main/java entry holds our patched OpenVPNService.java
            // under the same FQN (de.blinkt.openvpn.core.OpenVPNService), so
            // class resolution remains identical to upstream but the patched
            // version is what gets compiled.
            java.srcDirs(
                "src/main/java",
                openvpnJavaFiltered,
                "../vendor/ics-openvpn/main/src/skeleton/java"
            )
            res.srcDirs(
                openvpnResFiltered,
                "../vendor/ics-openvpn/main/src/skeleton/res"
            )
            aidl.srcDirs("../vendor/ics-openvpn/main/src/main/aidl")
            // CMake's post-build custom command copies pie_openvpn.<abi>
            // into vendor/ics-openvpn/main/build/ovpnassets. AGP's merge
            // assets task picks them up from here at packaging time.
            assets.srcDirs(
                "../vendor/ics-openvpn/main/src/main/assets",
                "../vendor/ics-openvpn/main/build/ovpnassets"
            )
            manifest.srcFile("src/main/AndroidManifest.xml")
        }
    }

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1,DEPENDENCIES,LICENSE,NOTICE}"
        }
    }

    // Vendor sources ship with layouts and resources targeting features we
    // never invoke (UI flavor dialogs, external-API configs). Lint flags
    // them as MissingClass / UnusedResources which are not actionable from
    // our wrapper. Treat lint as advisory here; :app's lint still runs
    // over our own first-party code.
    lint {
        abortOnError = false
        checkReleaseBuilds = false
    }
}

dependencies {
    implementation("androidx.annotation:annotation:1.7.0")
    implementation("androidx.core:core-ktx:1.12.0")
    // LocaleHelper + Preferences use these. Kept minimal - NOT adding the
    // full androidx.appcompat / viewpager2 / MPAndroidChart stack from
    // upstream's ui flavor, since we don't link any of those classes.
}
