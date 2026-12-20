plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.serialization")
}

// Version comes from android/latest_version.txt (single source of
// truth) instead of being hardcoded here. Rationale: keeping the
// version inside build.gradle.kts meant every release — even a
// desktop-only fix — touched android/app/build.gradle.kts and
// triggered the android-release CI workflow's path-gate (paths:
// 'android/**'), wasting GitHub Actions minutes on a re-build
// nobody needed. The new file lets desktop-only tags leave the
// android/ tree completely untouched, so android-release / android-
// build skip cleanly. The file format is two key=value lines so a
// human reader and grep both find it; the parser tolerates trailing
// whitespace and blank lines.
val privycsVersion = run {
    val file = rootProject.file("latest_version.txt")
    require(file.exists()) {
        "Missing ${file.absolutePath} — bump the version with the release-dance script"
    }
    val props = file.readLines()
        .map { it.trim() }
        .filter { it.isNotEmpty() && !it.startsWith("#") && it.contains("=") }
        .associate { line ->
            line.substringBefore("=").trim() to line.substringAfter("=").trim()
        }
    val code = props["versionCode"]?.toIntOrNull()
        ?: error("Missing or non-integer versionCode in ${file.absolutePath}")
    val name = props["versionName"]
        ?: error("Missing versionName in ${file.absolutePath}")
    code to name
}

android {
    testOptions { unitTests { isIncludeAndroidResources = true } }
    namespace = "com.privycs.vpn"
    // 36 since v1.1.5.132. Play's target-API page: "Starting August 31
    // 2026 ... New apps and app updates must target Android 16 (API level
    // 36) or higher to be submitted to Google Play". The extension ran to
    // 2026-11-01 and is gone. Until then this read 35, with a comment
    // citing the 2025-08-31 deadline that 35 satisfied -- correct when
    // written, stale by the time it mattered. Play rejects a lower target
    // at edit-COMMIT time, after the bundle has uploaded, with the bare
    // message "Target SDK of artifact is too low: <versionCode>"; that is
    // what killed the v1.1.5.131 upload.
    //
    // What targeting 36 changes for THIS app, checked rather than assumed:
    //   - Edge-to-edge is enforced and R.attr#windowOptOutEdgeToEdgeEnforcement
    //     is disabled. Already a non-issue: MainActivity calls
    //     enableEdgeToEdge() and has since the Compose rewrite.
    //   - Predictive back is on by default, onBackPressed() is no longer
    //     called. Also a non-issue: the codebase contains no
    //     onBackPressed override at all.
    //   - Orientation/resizability restrictions stop applying at
    //     sw600dp. We never declared any.
    compileSdk = 36

    defaultConfig {
        applicationId = "com.privycs.vpn"
        minSdk = 26
        targetSdk = 36
        versionCode = privycsVersion.first
        versionName = privycsVersion.second

        // v1.0.1 Pro tier — ed25519 public key used by License.verify to
        // accept cross-platform bundle keys. The matching private key
        // lives in the gateway env (LemonSqueezy webhook signer).
        // Sourced from the LICENSE_PUBLIC_KEY_HEX env var at build time;
        // when unset (local debug builds), License.verify rejects every
        // key with NO_PUBLIC_KEY — fail-closed, identical to Desktop.
        val licensePubKeyHex = System.getenv("LICENSE_PUBLIC_KEY_HEX") ?: ""
        buildConfigField("String", "LICENSE_PUBLIC_KEY_HEX", "\"${licensePubKeyHex}\"")

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        vectorDrawables {
            useSupportLibrary = true
        }

        ndk {
            // Must match the ABI filter in strongswan-lib so both modules
            // contribute native libs for the same architectures.
            abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
            // Bundle full native debug symbols into the AAB so Play
            // Console can de-symbolicate crashes / ANRs in libcharon,
            // libopenvpn, libwireguard, etc. Without this, every
            // upload triggers the "no symbols" warning. FULL adds
            // ~10-20 MB to the AAB (Play Store users still get a
            // stripped APK — symbols are stored separately).
            debugSymbolLevel = "FULL"
        }
    }

    signingConfigs {
        create("release") {
            val keystoreFile = System.getenv("ANDROID_KEYSTORE_PATH")
                ?: rootProject.file("app/upload.keystore").absolutePath
            val storePass = System.getenv("ANDROID_KEYSTORE_PASSWORD")
            val alias = System.getenv("ANDROID_KEY_ALIAS")
            val keyPass = System.getenv("ANDROID_KEY_PASSWORD")
            if (storePass != null && alias != null && keyPass != null && file(keystoreFile).exists()) {
                storeFile = file(keystoreFile)
                storePassword = storePass
                keyAlias = alias
                keyPassword = keyPass
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            signingConfig = signingConfigs.getByName("release")
        }
        debug {
            isDebuggable = true
            applicationIdSuffix = ".debug"
        }
    }

    // APK output naming: produce "privycs-vpn-<version>.apk" for release
    // and "privycs-vpn-<version>-debug.apk" for debug. The Gradle default
    // ("app-release.apk" / "app-debug.apk") is fine for local module
    // output but useless for distribution - users download the file and
    // see a generic name with no app identity. Industry pattern (Signal,
    // Telegram, Bitwarden) is <app>-<version>[-variant].apk.
    //
    // Asymmetric suffix: release has none (it is the implicit default);
    // debug carries "-debug" because it is a meaningfully different
    // artifact (debuggable=true, no minification, .debug applicationId).
    applicationVariants.all {
        val variantName = this.buildType.name
        val versionStr = this.versionName
        outputs.all {
            val suffix = if (variantName == "debug") "-debug" else ""
            (this as com.android.build.gradle.internal.api.BaseVariantOutputImpl)
                .outputFileName = "privycs-vpn-${versionStr}${suffix}.apk"
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        // Expose versionName / versionCode from build.gradle.kts as
        // BuildConfig.VERSION_NAME / VERSION_CODE so the About screen
        // reads them live instead of hardcoding "0.1.0".
        buildConfig = true
    }

    composeOptions {
        kotlinCompilerExtensionVersion = "1.5.8"
    }

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
        // OpenVPN ships its CLI as a PIE executable renamed to
        // libovpnexec.so (add_executable in CMakeLists.txt). At runtime
        // OpenVPNThread.startOpenVPNThreadArgs calls ProcessBuilder.start
        // on {nativeLibraryDir}/libovpnexec.so. AGP 8's default
        // useLegacyPackaging=false keeps native libs uncompressed-in-APK
        // and NEVER extracts them to /data/app/<pkg>/lib/<abi>/ - great
        // for System.loadLibrary (linker can mmap from APK) but fatal for
        // ProcessBuilder because the kernel's execve() needs a real
        // filesystem path. Upstream ics-openvpn sets legacy packaging
        // specifically for this reason; we must do the same or OpenVPN
        // fails with "error=2, No such file or directory" on every
        // connect attempt.
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

dependencies {
    // v1.0.7 — anonymous crash reporting via self-hosted Bugsink at
    // crashes.privycs.com (Sentry-protocol compatible). Default OFF;
    // opt-in via Settings → "Anonymous diagnostics" toggle.
    // sentry-android pulls in NDK crash capture too which covers the
    // native libs (libcharon, libopenvpn3, wireguard-android). All
    // outgoing events go through the beforeSend hook in
    // util/CrashReporter.kt that strips SSIDs, API keys, public IPs
    // and user-path segments.
    //
    // 7.22.6 since v1.1.5.133, up from 7.14.0. Not a feature bump: Sentry
    // ships prebuilt native libraries we do not compile, and at 7.14.0 both
    // of them were 4 KB-aligned, which Play stops accepting on 2027-02-01
    // for apps targeting API 35+. Verified by downloading the artefacts and
    // reading the ELF headers rather than trusting the changelog --
    // sentry-android-ndk 7.14.0 gives 0x1000 for libsentry.so and
    // libsentry-android.so, 7.22.6 gives 0x4000 for both. Staying inside
    // 7.x keeps it a patch-level move; 8.x is a major with its own
    // migration and buys nothing here.
    implementation("io.sentry:sentry-android:7.22.6")

    // Compose BOM
    // 2024.02.00 (Compose UI 1.6.0) had a Samsung-specific crash in
    // AndroidComposeView.sendHoverExitEvent ("The ACTION_HOVER_EXIT
    // event was not cleared.") - Samsung devices synthesise hover
    // events that compose 1.6.0 did not clean up; the bug was fixed in
    // Compose UI 1.6.3 (BOM 2024.04.00). Bumping past that to
    // 2024.09.00 (Compose UI 1.7.3) for additional stability.
    val composeBom = platform("androidx.compose:compose-bom:2024.09.00")
    implementation(composeBom)

    // Compose
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")

    // Android TV / Google TV (leanback) UI: the ui/tv/ screens use regular
    // androidx.compose.material3 (already pulled above) + Modifier.focusable /
    // onFocusChanged for D-pad focus. We deliberately do NOT depend on
    // androidx.tv:tv-material — tv-material 1.1.0 requires AGP 8.6.0 (project
    // pins AGP 8.3.2) and the older tv versions have Compose-1.6-vs-1.7 ABI
    // mismatches against the BOM (2024.09.00 = Compose 1.7.x) pinned above.
    // material3's clickable Card / Button / OutlinedButton are focusable and
    // D-pad-activatable on TV; visible focus is supplied by an explicit border
    // highlight in the ui/tv/ composables.

    // Navigation
    implementation("androidx.navigation:navigation-compose:2.7.7")

    // Activity Compose
    implementation("androidx.activity:activity-compose:1.8.2")

    // Lifecycle
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.7.0")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.7.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.7.0")

    // Core KTX
    implementation("androidx.core:core-ktx:1.12.0")

    // v0.9.15.46: the wireguard-android Maven artifact
    // (`com.wireguard.android:tunnel`) was dropped. The amneziawg-
    // android submodule below serves BOTH AmneziaWG and vanilla
    // WireGuard configs — its Config parser is a strict superset
    // and the wireguard-go fork inside behaves identically to
    // vanilla wg-go when AWG-Optional fields are empty. Drop-motive:
    // the Maven AAR's `GoBackend$VpnService` manifest entry did not
    // always survive merger, causing "switching to WireGuard hangs
    // 90s" — see PrivycsVpnService.amneziaTunnel doc.
    //
    // AmneziaWG tunnel library (vendored git submodule, pinned
    // tagged release at android/vendor/amneziawg-android). Native
    // libs (libwg-go.so / libwg.so / libwg-quick.so) are built via
    // the submodule's CMake/Go pipeline at compile time; CI needs
    // Go on PATH.
    implementation(project(":amneziawg-tunnel"))

    // OpenVPN via ics-openvpn. The library module wraps schwabe/ics-openvpn
    // at android/vendor/ics-openvpn (pinned to v0.7.64). See
    // android/openvpn-lib/build.gradle.kts for the wrapper layout.
    // CMake builds OpenSSL, OpenVPN 2.x, lzo, lz4, fmt and the PIE minivpn
    // executable. Swig + cmake must be on PATH at build time (handled in
    // the android-build.yml / android-release.yml CI workflows and in
    // scripts/prepare-openvpn.sh for local builds).
    implementation(project(":openvpn-lib"))

    // IPSec/IKEv2 via strongSwan libcharon. The library module wraps
    // strongSwan's upstream Android frontend (Java + native) at
    // android/vendor/strongswan. scripts/prepare-strongswan.sh must run
    // before a clean build to produce Android.common.mk + libcrypto_static.
    implementation(project(":strongswan-lib"))

    // Smart Decision Engine — Android uses the PURE-KOTLIN port
    // (engine/LocalEngine.kt), NOT the gomobile AAR. Two Go runtimes (the
    // engine's libgojni.so + the WireGuard libwg-go-awg.so) in one process
    // fought over signal handlers and crashed on connect; the Kotlin port
    // removes the second Go runtime entirely. (iOS keeps the gomobile engine
    // because its tunnel runs in a separate NE process.) No engine.aar here.

    // Ktor client
    implementation("io.ktor:ktor-client-core:2.3.8")
    implementation("io.ktor:ktor-client-okhttp:2.3.8")
    implementation("io.ktor:ktor-client-content-negotiation:2.3.8")
    implementation("io.ktor:ktor-serialization-kotlinx-json:2.3.8")

    // BouncyCastle — Ed25519 signature verification for Pro-tier
    // cross-platform bundle license keys. Android's built-in
    // java.security.Signature("Ed25519") is API 33+ only, and we target
    // minSdk=26. BC's low-level Ed25519Signer doesn't require Provider
    // registration. R8 strips unused algorithms; net APK growth ~300 KB.
    // Pinned >= 1.84: 1.71–1.83 carry a FrodoEngine covert-timing-channel
    // CVE (we don't use Frodo, but Aikido flags by version range).
    implementation("org.bouncycastle:bcprov-jdk18on:1.84")

    // Kotlin serialization
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.6.2")

    // Coroutines
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.7.3")

    // DataStore Preferences
    implementation("androidx.datastore:datastore-preferences:1.0.0")

    // WorkManager: backstop for the network-event-driven auto-tunnel
    // engine. NetworkMonitor's NetworkCallback remains the primary
    // fast-reaction path; WorkManager is the slow safety net (15-min
    // periodic) that keeps the engine alive across Doze, battery-
    // saver, and process-death cycles where the in-process scope
    // would otherwise miss events. Min interval is hard-floored at
    // 15 min by the OS for periodic work.
    implementation("androidx.work:work-runtime-ktx:2.9.0")

    // QR code scanner via Google Play Services Code Scanner.
    // Uses Google Play Services' own camera UI in a separate process,
    // so we do NOT need to declare the CAMERA permission in the
    // manifest and users are not prompted for camera access by our
    // app - GMS handles the UX itself. Replaces the alternatives of
    // ML Kit Barcode Scanning (needs manual CameraX + camera perm) and
    // ZXing (older, more boilerplate).
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")

    // Google Play Billing — the one-time "Privycs Pro" in-app purchase
    // (managed product privycs_pro_lifetime).
    //
    // NOTE the artefact: plain `billing`, NOT `billing-ktx`. Both exist at
    // 9.2.1, but billing-ktx pulls kotlin-stdlib 2.3.0, and this project
    // compiles with Kotlin 1.9.22, which reads metadata only up to 2.0.0.
    // With billing-ktx the build dies on unrelated-looking errors far from
    // the billing code ("Class 'kotlin.Unit' was compiled with an
    // incompatible version of Kotlin", then cascading "Unresolved
    // reference: takeIf" in WidgetSparklineRenderer.kt). The plain
    // artefact leaves kotlin-stdlib at 1.9.22 and BillingManager uses no
    // coroutine extension, so the ktx module buys us nothing. Going back
    // to billing-ktx therefore means a Kotlin 2.x upgrade first.
    //
    // Was 7.1.1 until v1.1.5.131, with a comment claiming v7.x was the
    // minimum Play accepts. That expired: Google's deprecation FAQ puts
    // the v7 upload deadline at 2026-08-31 and the extension at
    // 2026-11-01. Play now refuses the bundle outright --
    //   "Artifact with version code 10318 uses Play Billing Library
    //    version 7.1.1 and must update to at least version 8.0.0"
    // -- which is what blocked the v1.1.5.130 upload. Note it rejects at
    // COMMIT time, after the AAB has already uploaded successfully, so
    // the log looks like a late, unrelated failure.
    //
    // 9.2.1 rather than the demanded 8.0.0 minimum: v8's own upload
    // deadline is 2027-08-31, so 8.x would buy eight months and then
    // need this same migration again.
    implementation("com.android.billingclient:billing:9.2.1")

    // MMDB reader for Pool feature's country-of-origin lookup. We
    // use the lightweight maxmind-db library (NOT geoip2) - it just
    // reads the binary MMDB format without the GeoIP2-specific
    // model classes. ~250 KB. Both MaxMind GeoLite2-Country and
    // db-ip's CC-BY-licensed dbip-country-lite are in MMDB format
    // so this reader works with either.
    implementation("com.maxmind.db:maxmind-db:3.1.0")

    // Markwon — markdown renderer for the in-app Help screen. Drives
    // a TextView wrapped inside an AndroidView so the full Compose
    // theme (including dark mode) flows through. Pulls in core +
    // tables + linkify + html (for inline <kbd> / <sup> in our docs).
    // ext-strikethrough is REQUIRED even though we don't use the
    // ~~strike~~ syntax explicitly: Markwon's html plugin contains
    // a StrikeHandler that references org.commonmark.ext.gfm.
    // strikethrough.Strikethrough at compile time. Without ext-
    // strikethrough on the classpath, R8 minify-release fails with
    // "Missing class" and the APK does not build (v0.9.14.78 first
    // hit this — fixed in v0.9.14.82).
    // Total APK impact ~270 KB. Used only by HelpScreen; no other
    // call sites.
    implementation("io.noties.markwon:core:4.6.2")
    implementation("io.noties.markwon:ext-tables:4.6.2")
    implementation("io.noties.markwon:ext-strikethrough:4.6.2")
    implementation("io.noties.markwon:linkify:4.6.2")
    implementation("io.noties.markwon:html:4.6.2")

    // Debug
    debugImplementation("androidx.compose.ui:ui-tooling")
    debugImplementation("androidx.compose.ui:ui-test-manifest")

    // Test
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.14.1")
    testImplementation("androidx.test:core:1.5.0")
    androidTestImplementation("androidx.test.ext:junit:1.1.5")
    androidTestImplementation("androidx.test.espresso:espresso-core:3.5.1")
    androidTestImplementation(composeBom)
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
}
