package com.example.raim_prototype

import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlin.system.exitProcess

class MainActivity : FlutterActivity() {
    private val appControlChannelName = "raim_app_control"
    private val hapticsChannelName = "raim_haptics"

    /**
     * 裏に回る前に Unity の描画を止める。
     *
     * flutter_embed_unity は UnityPlayer を Activity の寿命に結びつけていないので、
     * 何もしないと描画面が破棄される瞬間まで Unity が描き続け、GPU の処理が残ったまま
     * 描画面が消える。Pixel 7 Pro（Mali / Vulkan）で長く置いた後に
     * VK_ERROR_DEVICE_LOST になる原因の候補。
     * 戻るときは、プラグインが ON_RESUME で pause→resume して再開する。
     */
    override fun onStop() {
        pauseUnityIfCreated()
        super.onStop()
    }

    /**
     * プラグインの UnityPlayerSingleton.getInstance()?.pause() を呼ぶ。
     * app モジュールのクラスパスに Unity の jar が無く直接は参照できないので、リフレクションで呼ぶ。
     * 見つからない・失敗した場合は何もしない（今までと同じ動き）。
     */
    private fun pauseUnityIfCreated() {
        try {
            val cls = Class.forName(
                "com.learntoflutter.flutter_embed_unity_android.unity.UnityPlayerSingleton"
            )
            val companion = cls.getField("Companion").get(null) ?: return
            val player = companion.javaClass.getMethod("getInstance").invoke(companion) ?: return
            player.javaClass.getMethod("pause").invoke(player)
        } catch (e: Throwable) {
            android.util.Log.w("RaimMainActivity", "Unity の pause に失敗: $e")
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            appControlChannelName
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "exitToHomeAndRemoveTask" -> {
                    result.success(null)
                    exitToHomeAndRemoveTask()
                }
                else -> result.notImplemented()
            }
        }


        // 振動（lib/services/haptics.dart）。
        // Flutter の HapticFeedback は「タップ時の振動」の設定に従うので、
        // OFF の端末では「ねえライム」の合図も駅アラームも震えなかった。
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            hapticsChannelName
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "vibrate" -> {
                    val pattern = (call.argument<List<Number>>("pattern") ?: emptyList())
                        .map { it.toLong() }
                        .toLongArray()
                    val alarm = call.argument<Boolean>("alarm") ?: false
                    result.success(vibrate(pattern, alarm))
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * [pattern]（待つ, 震える, 待つ, ... のミリ秒）で一度だけ震わせる。
     * [alarm] が true なら目覚ましの扱いにする。画面が消えていても、
     * アプリが裏に回っていても震える（駅アラーム用）。
     * 震わせられたら true。
     */
    @Suppress("DEPRECATION")
    private fun vibrate(pattern: LongArray, alarm: Boolean): Boolean {
        if (pattern.size < 2) return false
        val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            (getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)
                ?.defaultVibrator
        } else {
            getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }
        if (vibrator == null || !vibrator.hasVibrator()) return false

        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val effect = VibrationEffect.createWaveform(pattern, -1)
                when {
                    !alarm -> vibrator.vibrate(effect)
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ->
                        vibrator.vibrate(
                            effect,
                            VibrationAttributes.createForUsage(VibrationAttributes.USAGE_ALARM)
                        )
                    else -> vibrator.vibrate(effect, alarmAudioAttributes())
                }
            } else {
                if (alarm) {
                    vibrator.vibrate(pattern, -1, alarmAudioAttributes())
                } else {
                    vibrator.vibrate(pattern, -1)
                }
            }
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun alarmAudioAttributes(): AudioAttributes =
        AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

    private fun exitToHomeAndRemoveTask() {
        // 認証に使ったブラウザへ戻らず、ホーム画面へ戻してからRAiMのタスクを履歴から外します。
        val homeIntent = Intent(Intent.ACTION_MAIN).apply {
            addCategory(Intent.CATEGORY_HOME)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK
        }
        startActivity(homeIntent)
        finishAndRemoveTask()

        // finishAndRemoveTask() はタスク履歴から外す処理であり、debug 実行中のプロセスが
        // すぐに終了するとは限りません。検証時に `flutter run` / PowerShell が待ち続けないよう、
        // MethodChannel の応答を返した後、少し遅らせてプロセスも明示的に終了します。
        Handler(Looper.getMainLooper()).postDelayed({
            Process.killProcess(Process.myPid())
            exitProcess(0)
        }, 300)
    }
}
