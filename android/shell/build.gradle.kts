import java.util.Properties

// The storage shells (docs/SHELLS_DESIGN.md §6): one tiny app per shell,
// each with its own package, bundled into the main app as assets
// (see app/build.gradle.kts). No Kotlin, no libraries: one Java class.
plugins {
    id("com.android.application")
}

// The same identity and signing as the main app (app/build.gradle.kts):
// Android lets only an app signed with the same key use a shell.
val appId = (project.findProperty("appId") as String?) ?: "com.videotrimmer.local"
val legacySigning = (project.findProperty("legacySigning") as String?) == "true"
val keyProps = Properties().apply {
    val f = rootProject.file("key.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}

/**
 * The shells, in shell-number order: package suffix and label. Placeholders
 * for the owner to choose; the same list is in
 * lib/vault/shells/shell_apps.dart (a test checks they match).
 */
val shells = listOf(
    "fx" to "Effects Pack",
    "codecs" to "Codec Pack",
    "filters" to "Filters Pack",
    "fonts" to "Fonts Pack",
    "stickers" to "Stickers Pack",
    "transitions" to "Transitions Pack",
    "music" to "Music Pack",
    "titles" to "Titles Pack",
    "overlays" to "Overlays Pack",
    "presets" to "Presets Pack",
)

android {
    namespace = "pack.store"
    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    signingConfigs {
        if (keyProps.containsKey("storeFile")) {
            create("release") {
                storeFile = rootProject.file("app").resolve(keyProps.getProperty("storeFile"))
                storePassword = keyProps.getProperty("storePassword")
                keyAlias = keyProps.getProperty("keyAlias")
                keyPassword = keyProps.getProperty("keyPassword")
            }
        }
    }

    defaultConfig {
        minSdk = 24
        targetSdk = 36
        versionCode = 1
        versionName = "1.0"
        manifestPlaceholders["mainAppId"] = appId
    }

    flavorDimensions += "shell"
    productFlavors {
        shells.forEachIndexed { i, (suffix, label) ->
            create("s$i") {
                dimension = "shell"
                applicationId = "$appId.$suffix"
                manifestPlaceholders["label"] = label
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            signingConfig = if (!legacySigning && keyProps.containsKey("storeFile")) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }

    lint {
        checkReleaseBuilds = false
        abortOnError = false
    }
}
