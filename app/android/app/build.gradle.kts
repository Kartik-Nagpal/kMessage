import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.knagpal.kmessage"
    compileSdk = 37 // flutter_local_notifications needs 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true // flutter_local_notifications
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.knagpal.kmessage" // permanent: changing it makes a separate app
        // rebuild-only (.next): installs beside the daily app while the rebuild
        // is developed. Remove this line and the label override at cutover.
        applicationIdSuffix = ".next"
        manifestPlaceholders["appLabel"] = "kMessage Next"
        // The test app (KCORE_TAGS=kcoretest: a fake phone inside, nothing
        // can reach a person) is its own app, so it can never be mistaken
        // for, or installed over, one that talks to Google Messages.
        if ((System.getenv("KCORE_TAGS") ?: "").contains("kcoretest")) {
            applicationIdSuffix = ".fake"
            manifestPlaceholders["appLabel"] = "kMessage Test"
        }
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        ndk { abiFilters += listOf("arm64-v8a") } // 64-bit ARM phones only, the ABI libkcore.so is built for
    }

    // Release key: android/key.properties (gitignored) names the keystore
    // (see README "Releases"). Without it, release builds fall back to the
    // debug key so a fresh clone still builds; release.sh refuses those.
    val keyProps = Properties().apply {
        rootProject.file("key.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) }
    }
    signingConfigs {
        if (!keyProps.isEmpty) create("release") {
            storeFile = file(keyProps.getProperty("storeFile"))
            storePassword = keyProps.getProperty("storePassword")
            keyAlias = keyProps.getProperty("keyAlias")
            keyPassword = keyProps.getProperty("keyPassword")
        }
    }

    // abiFilters alone lets plugins' prebuilt libraries (media_kit's libmpv)
    // through for every ABI, so drop the other ABIs when packaging.
    packaging {
        jniLibs.excludes += listOf("lib/armeabi-v7a/**", "lib/x86/**", "lib/x86_64/**")
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
            // Added to Flutter's own rules.
            proguardFiles("proguard-rules.pro")
        }
    }
}

// The Go core (core/ffi) as libkcore.so, cross-compiled with the NDK's clang
// for each ABI and packaged as a JNI library; Dart loads it with dart:ffi
// exactly as on desktop. Output stays in build/ (never committed).
val kcoreAbis = mapOf("arm64-v8a" to Pair("arm64", "aarch64-linux-android"))
val kcoreOut = layout.buildDirectory.dir("kcore-jni")
val coreDir = rootProject.projectDir.resolve("../../core")
// Extra build tags for the core, from the environment: KCORE_TAGS=kcoretest
// builds the test app, with a fake phone in place of Google Messages.
val kcoreTags = providers.environmentVariable("KCORE_TAGS").orElse("")
val buildKcore = tasks.register("buildKcore") {
    inputs.dir(coreDir).withPropertyName("core")
    inputs.property("tags", kcoreTags)
    outputs.dir(kcoreOut)
    doLast {
        kcoreOut.get().asFile.deleteRecursively() // no stale ABIs from older builds
        val host = if (System.getProperty("os.name").lowercase().contains("mac")) "darwin-x86_64" else "linux-x86_64"
        val clangDir = android.ndkDirectory.resolve("toolchains/llvm/prebuilt/$host/bin")
        kcoreAbis.forEach { (abi, target) ->
            val out = kcoreOut.get().dir(abi).file("libkcore.so").asFile
            // core/build.sh holds the flags and build tags, and finds Go itself.
            val proc = ProcessBuilder(coreDir.resolve("build.sh").path, "lib", out.path)
                .directory(coreDir).inheritIO()
            proc.environment().putAll(mapOf(
                "GOOS" to "android", "GOARCH" to target.first, "KCORE_STRIP" to "1",
                "CC" to clangDir.resolve("${target.second}24-clang").path,
                // 16 KB page alignment (required on newer Android devices)
                "CGO_LDFLAGS" to "-Wl,-z,max-page-size=16384",
                "KCORE_TAGS" to kcoreTags.get(),
            ))
            check(proc.start().waitFor() == 0) { "core/build.sh failed for $abi" }
        }
    }
}
android.sourceSets["main"].jniLibs.srcDir(kcoreOut.get().asFile)
tasks.named("preBuild") { dependsOn(buildKcore) }

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
