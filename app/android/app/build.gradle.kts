plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.kmessage.kmessage"
    compileSdk = 37 // flutter_local_notifications needs 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true // flutter_local_notifications
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.kmessage.kmessage"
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
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") } // the ABIs libkcore.so is built for
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

// The Go core (core/ffi) as libkcore.so, cross-compiled with the NDK's clang
// for each ABI and packaged as a JNI library; Dart loads it with dart:ffi
// exactly as on desktop. Output stays in build/ (never committed).
val kcoreAbis = mapOf("arm64-v8a" to Pair("arm64", "aarch64-linux-android"), "x86_64" to Pair("amd64", "x86_64-linux-android"))
val kcoreOut = layout.buildDirectory.dir("kcore-jni")
val coreDir = rootProject.projectDir.resolve("../../core")
val goBin = listOf(System.getenv("HOME") + "/.local/go/bin/go").firstOrNull { File(it).exists() } ?: "go"
val buildKcore = tasks.register("buildKcore") {
    inputs.dir(coreDir).withPropertyName("core")
    outputs.dir(kcoreOut)
    doLast {
        val clangDir = android.ndkDirectory.resolve("toolchains/llvm/prebuilt/linux-x86_64/bin")
        kcoreAbis.forEach { (abi, target) ->
            val out = kcoreOut.get().dir(abi).file("libkcore.so").asFile
            val proc = ProcessBuilder(goBin, "build", "-buildmode=c-shared", "-trimpath", "-ldflags=-s -w", "-o", out.path, "./ffi")
                .directory(coreDir).inheritIO()
            proc.environment().putAll(mapOf(
                "CGO_ENABLED" to "1", "GOOS" to "android", "GOARCH" to target.first,
                "CC" to clangDir.resolve("${target.second}24-clang").path,
                // 16 KB page alignment (required on newer Android devices)
                "CGO_LDFLAGS" to "-Wl,-z,max-page-size=16384",
            ))
            check(proc.start().waitFor() == 0) { "go build failed for $abi" }
            out.parentFile.resolve("libkcore.h").delete()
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
