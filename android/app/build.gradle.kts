import java.io.File
import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val releaseSigningProps = Properties().apply {
    val envPath = System.getenv("ONLY_KEYSTORE_PATH")?.trim().orEmpty()
    val envStorePass = System.getenv("ONLY_KEYSTORE_PASSWORD")?.trim().orEmpty()
    val envAlias = System.getenv("ONLY_KEY_ALIAS")?.trim().orEmpty()
    val envKeyPass = System.getenv("ONLY_KEY_PASSWORD")?.trim().orEmpty()
    if (envPath.isNotEmpty() && envStorePass.isNotEmpty() && envAlias.isNotEmpty() && envKeyPass.isNotEmpty()) {
        setProperty("storeFile", envPath)
        setProperty("storePassword", envStorePass)
        setProperty("keyAlias", envAlias)
        setProperty("keyPassword", envKeyPass)
    } else {
        val candidateFiles = listOf(
            rootProject.file("key.properties"),
            File(System.getProperty("user.home"), ".local/share/only-yingshi-signing/key.properties"),
        )
        val propsFile = candidateFiles.firstOrNull { it.isFile }
        if (propsFile != null) {
            FileInputStream(propsFile).use { load(it) }
        }
    }
}

val releaseKeystoreFile: File? = releaseSigningProps.getProperty("storeFile")
    ?.trim()
    ?.takeIf { it.isNotEmpty() }
    ?.let { path ->
        val f = File(path)
        if (f.isAbsolute) f else rootProject.file(path)
    }
    ?.takeIf { it.isFile }

val hasReleaseSigning = releaseKeystoreFile != null &&
    !releaseSigningProps.getProperty("storePassword").isNullOrBlank() &&
    !releaseSigningProps.getProperty("keyAlias").isNullOrBlank() &&
    !releaseSigningProps.getProperty("keyPassword").isNullOrBlank()

android {
    namespace = "com.onlyyingshi.only_yingshi"
    compileSdk = 37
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
        // Flutter 3.50.1 & shared_preferences_android require minSdk >= 24.
        minSdk = 24
        targetSdk = 35
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        externalNativeBuild {
            cmake {
                cppFlags += "-std=c++17"
                // Package libc++_shared.so: libnode.so DT_NEEDEDs it.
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
            useLegacyPackaging = true
        }
    }

    signingConfigs {
        getByName("debug") {
            enableV1Signing = true
            enableV2Signing = true
        }
        if (hasReleaseSigning) {
            create("release") {
                storeFile = releaseKeystoreFile
                storePassword = releaseSigningProps.getProperty("storePassword")
                keyAlias = releaseSigningProps.getProperty("keyAlias")
                keyPassword = releaseSigningProps.getProperty("keyPassword")
                // Required by legacy Xiaomi MIUI TV / Android 6–8 package installers.
                enableV1Signing = true
                enableV2Signing = true
            }
        }
    }

    buildTypes {
        release {
            // Uses permanent release keystore when configured via CI secrets or
            // local ~/.local/share/cupo-x-signing/key.properties; falls back
            // gracefully to debug signing for open-source community builds.
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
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
