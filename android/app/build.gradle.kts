plugins {
    id("com.android.application")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}
val releaseStore = providers.environmentVariable("BILIMOMR_RELEASE_KEYSTORE")
val releaseAlias = providers.environmentVariable("BILIMOMR_RELEASE_ALIAS")
val releasePassword = providers.environmentVariable("BILIMOMR_RELEASE_PASSWORD")

val verifyReleaseSigning = tasks.register("verifyReleaseSigning") {
    doLast {
        val keyPath = releaseStore.orNull
        if (keyPath.isNullOrBlank() || !file(keyPath).isFile ||
            releaseAlias.orNull.isNullOrBlank() || releasePassword.orNull.isNullOrBlank()) {
            throw GradleException("BilimOMR Mobile release signing is unavailable. Run tools/mobile.ps1 apk.")
        }
    }
}
tasks.matching { it.name == "preReleaseBuild" }.configureEach {
    dependsOn(verifyReleaseSigning)
}

android {
    signingConfigs {
        create("release") {
            storeFile = releaseStore.orNull?.let { file(it) }
            storeType = "PKCS12"
            storePassword = releasePassword.orNull
            keyAlias = releaseAlias.orNull
            keyPassword = releasePassword.orNull
            enableV1Signing = false
            enableV2Signing = true
            enableV3Signing = true
        }
    }
    buildTypes {
        getByName("release") {
            signingConfig = signingConfigs.getByName("release")
            ndk.abiFilters.clear()
            ndk.abiFilters.add("arm64-v8a")
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }
    namespace = "kz.bilimomr.mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = JavaVersion.VERSION_17.toString() }
    defaultConfig {
        applicationId = "kz.bilimomr.mobile"
        minSdk = 29
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        externalNativeBuild { cmake { arguments += "-DANDROID_STL=c++_shared" } }
    }
    buildFeatures { prefab = true }
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }
    packaging { jniLibs.pickFirsts += "**/libc++_shared.so" }
}
dependencies {
    implementation("org.opencv:opencv:4.12.0")
    implementation("com.google.zxing:core:3.5.3")
}
flutter { source = "../.." }
