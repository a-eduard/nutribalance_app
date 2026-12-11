package com.eduard.nutribalance

import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

// FlutterFragmentActivity нужен плагину health (окно разрешений Health Connect).
class MainActivity : FlutterFragmentActivity() {
    private var liveVoiceAudio: LiveVoiceAudio? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        liveVoiceAudio = LiveVoiceAudio(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        liveVoiceAudio?.dispose()
        liveVoiceAudio = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
