import java.util.Properties
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

val releaseKeystoreProps = Properties().apply {
    val candidates = listOf(
        file("${System.getProperty("user.home")}/.galerybridge-signing/keystore.properties"),
        rootProject.file("keystore.properties"),
    )
    candidates.firstOrNull { it.isFile }?.inputStream()?.use { load(it) }
}

android {
    namespace = "com.pixelvault"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.galerybridge.app"
        minSdk = 26
        targetSdk = 35
        versionCode = 32
        versionName = "1.3.11"
    }

    buildFeatures {
        buildConfig = true
    }

    signingConfigs {
        if (releaseKeystoreProps.containsKey("storeFile")) {
            create("release") {
                storeFile = file(releaseKeystoreProps.getProperty("storeFile"))
                storePassword = releaseKeystoreProps.getProperty("storePassword")
                keyAlias = releaseKeystoreProps.getProperty("keyAlias")
                keyPassword = releaseKeystoreProps.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    flavorDimensions += "slot"
    productFlavors {
        create("primary") {
            dimension = "slot"
            applicationId = "com.galerybridge.app"
            resValue("string", "app_name", "GaleryBridge")
            buildConfigField("int", "DEFAULT_PORT", "8443")
            buildConfigField("String", "VAULT_BASE_FOLDER", "\"Pictures/GaleryBridge\"")
            buildConfigField("boolean", "IS_PLAY_STORE", "false")
        }
        create("playStore") {
            dimension = "slot"
            applicationId = "com.galerybridge.app"
            resValue("string", "app_name", "GaleryBridge")
            buildConfigField("int", "DEFAULT_PORT", "8443")
            buildConfigField("String", "VAULT_BASE_FOLDER", "\"Pictures/GaleryBridge\"")
            buildConfigField("boolean", "IS_PLAY_STORE", "true")
        }
        create("clone3") {
            dimension = "slot"
            applicationId = "com.galerybridge.app.u3"
            resValue("string", "app_name", "GaleryBridge 3")
            buildConfigField("int", "DEFAULT_PORT", "8445")
            buildConfigField("String", "VAULT_BASE_FOLDER", "\"Pictures/GaleryBridge_U3\"")
            buildConfigField("boolean", "IS_PLAY_STORE", "false")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    implementation("com.google.zxing:core:3.5.3")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.google.android.gms:play-services-ads:23.6.0")
}

tasks.configureEach {
    doFirst {
        val buildRoot = layout.buildDirectory.asFile.get()
        if (buildRoot.exists()) {
            buildRoot.walkTopDown()
                .filter { it.isFile && it.name.startsWith("._") }
                .forEach { it.delete() }
        }
    }
}
