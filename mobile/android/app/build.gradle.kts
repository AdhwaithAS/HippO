plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.hippo.hippo_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.hippo.hippo_app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = maxOf(flutter.minSdkVersion, 23)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        multiDexEnabled = true
    }

    buildTypes {
        release {
            val keystorePath = System.getenv("HIPPO_ANDROID_KEYSTORE")
                ?: project.findProperty("HIPPO_ANDROID_KEYSTORE") as String?
            if (keystorePath != null && keystorePath.isNotEmpty()) {
                signingConfig = signingConfigs.create("release") {
                    storeFile = file(keystorePath)
                    storePassword = System.getenv("HIPPO_ANDROID_STORE_PASSWORD")
                        ?: (project.findProperty("HIPPO_ANDROID_STORE_PASSWORD") as String? ?: "")
                    keyAlias = System.getenv("HIPPO_ANDROID_KEY_ALIAS")
                        ?: (project.findProperty("HIPPO_ANDROID_KEY_ALIAS") as String? ?: "")
                    keyPassword = System.getenv("HIPPO_ANDROID_KEY_PASSWORD")
                        ?: (project.findProperty("HIPPO_ANDROID_KEY_PASSWORD") as String? ?: "")
                }
            } else {
                // Local/sideloaded release builds still require an APK signature on Android.
                signingConfig = signingConfigs.getByName("debug")
            }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
