import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// ---- Release 签名材料 ----
//
// 读取顺序（先到先用）：
// 1. 环境变量：`KEYSTORE_PATH` / `STORE_PASSWORD` / `KEY_ALIAS` / `KEY_PASSWORD`
//    —— CI 从 4 个 Secrets 注入，密码不落文件；
// 2. `android/key.properties` —— 本地开发者自备，已被 .gitignore 排除；
// 3. 都没有 → 回落到 debug 签名（与旧行为一致，谁 clone 都能构建）。
//
// 注意：这里**不能**在缺材料时抛异常，否则用 Secrets 的仓库一旦轮换密钥
// 就会让整个 CI 红掉；缺失只影响「能不能装到别人的手机上」，不影响出包。
val keystorePropsFile = rootProject.file("key.properties")
val keystoreProps = Properties().apply {
    if (keystorePropsFile.exists()) {
        FileInputStream(keystorePropsFile).use { load(it) }
    }
}

fun signingValue(envKey: String, propKey: String): String? {
    val fromEnv = System.getenv(envKey)?.trim()
    if (!fromEnv.isNullOrEmpty()) return fromEnv
    val fromProp = keystoreProps.getProperty(propKey)?.trim()
    return if (fromProp.isNullOrEmpty()) null else fromProp
}

val releaseStorePath = signingValue("KEYSTORE_PATH", "storeFile")
val releaseStorePassword = signingValue("STORE_PASSWORD", "storePassword")
val releaseKeyAlias = signingValue("KEY_ALIAS", "keyAlias")
val releaseKeyPassword = signingValue("KEY_PASSWORD", "keyPassword")
val hasReleaseSigning = releaseStorePath != null &&
    releaseStorePassword != null &&
    releaseKeyAlias != null &&
    releaseKeyPassword != null

android {
    namespace = "com.example.live_translate"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    defaultConfig {
        applicationId = "com.example.live_translate"
        minSdk = 29
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlin {
        jvmToolchain(17)
    }

    // 只有 4 项材料齐全时才注册 release 签名配置；
    // 否则 `signingConfigs.getByName("release")` 会在下面的分支里炸掉。
    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                // 注意用 rootProject.file：相对路径要相对 `android/` 解析，
                // 用 app 模块的 file() 会解析成 `android/app/`，CI 解压位置就错位。
                storeFile = rootProject.file(releaseStorePath!!)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            // 材料齐全 → 真正的 Release 签名（可分发、可覆盖升级）；
            // 缺材料 → 退回 debug 签名，保持「clone 下来就能构建」，不阻断 CI。
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

flutter {
    source = "../.."
}
