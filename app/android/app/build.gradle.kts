plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.pendalt.pendant_lifelog"
    // 36 is required: flutter_blue_plus_android and shared_preferences_android
    // fail checkDebugAarMetadata against 35. compileSdk only exposes newer APIs
    // at build time; runtime behaviour is governed by targetSdk (kept at 35).
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.pendalt.pendant_lifelog"
        // BLE + foreground-service-type need a modern baseline.
        minSdk = 26
        targetSdk = 35
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // One STABLE signing key for every build, so each new APK installs over the
    // previous one. Android refuses an update signed with a different key, and
    // uninstalling first would delete the recordings in the app's private
    // storage. CI provides the key from repository secrets (see app/README.md);
    // without PENDALT_KEYSTORE, builds fall back to this machine's debug key.
    val stableKeystore: String? = System.getenv("PENDALT_KEYSTORE")
    signingConfigs {
        if (stableKeystore != null) {
            create("stable") {
                storeFile = file(stableKeystore)
                storePassword = System.getenv("PENDALT_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("PENDALT_KEY_ALIAS")
                keyPassword = System.getenv("PENDALT_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        getByName("debug") {
            signingConfigs.findByName("stable")?.let { signingConfig = it }
        }
        getByName("release") {
            signingConfig = signingConfigs.findByName("stable") ?: signingConfigs.getByName("debug")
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
