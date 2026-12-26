plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.onlyyingshi.only_yingshi"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.onlyyingshi.only_yingshi"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24 // digidem nodejs-mobile floor; also covers old TV boxes
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // No ndk.abiFilters here: `flutter build apk --split-per-abi`
        // makes the Flutter Gradle plugin set splits.abi filters
        // (arm64-v8a / armeabi-v7a / x86_64, Flutter's default target
        // platforms), and AGP rejects abiFilters alongside splits.
        // CMake still receives ANDROID_ABI per split variant, so
        // jniLibs/<abi>/libnode.so is picked up correctly per APK.
        externalNativeBuild {
            cmake {
                cppFlags += "-std=c++17"
                // Package libc++_shared.so: libnode.so DT_NEEDEDs it;
                // missing it = UnsatisfiedLinkError at loadLibrary("node").
                arguments += "-DANDROID_STL=c++_shared"
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    packaging {
        jniLibs {
            // Compressed .so in APK, extracted on install: much smaller
            // download (libnode is ~85MB unstripped per ABI) at the cost
            // of install-time extraction space. Stored/no-extract would
            // roughly triple the download; see docs/ANDROID_NODE.md.
            useLegacyPackaging = true
        }
    }

    // Release signing: keystore + passwords come from CI Secrets only
    // (ONLY_KEYSTORE_PATH / ONLY_KEYSTORE_PASSWORD / ONLY_KEY_ALIAS /
    // ONLY_KEY_PASSWORD). They must never be committed to this public repo.
    // Without them (local dev / first CI runs) release falls back to the
    // debug key and is NOT an official build - installing it over a
    // properly signed build will fail signature checks.
    signingConfigs {
        create("release") {
            val ksPath = System.getenv("ONLY_KEYSTORE_PATH")
            if (!ksPath.isNullOrEmpty()) {
                storeFile = file(ksPath)
                storePassword = System.getenv("ONLY_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("ONLY_KEY_ALIAS")
                keyPassword = System.getenv("ONLY_KEY_PASSWORD")
            }
        }
    }
    buildTypes {
        release {
            signingConfig = if (System.getenv("ONLY_KEYSTORE_PATH").isNullOrEmpty()) {
                signingConfigs.getByName("debug")
            } else {
                signingConfigs.getByName("release")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
