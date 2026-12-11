package com.eduard.nutribalance

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.ArrayDeque

internal class LiveVoiceAudio(context: Context, messenger: BinaryMessenger) {
    companion object {
        private const val SAMPLE_RATE = 44100
        private const val FRAME_BYTES = 2
        private const val MAX_QUEUED_BYTES = SAMPLE_RATE * FRAME_BYTES * 8
    }

    private val channel = MethodChannel(messenger, "moya_eva/live_voice_audio")
    private val manager = requireNotNull(context.getSystemService(AudioManager::class.java))
    private val main = Handler(Looper.getMainLooper())
    private val worker = lazy { HandlerThread("EvaVoiceAudio").apply { start() } }
    private val thread by worker
    private val audio by lazy { Handler(thread.looper) }
    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
        .setAudioAttributes(attributes)
        .setOnAudioFocusChangeListener({ change ->
            if (change < 0) channel.invokeMethod("focusLost", null)
        }, main)
        .build()
    private val pending = ArrayDeque<ByteArray>()
    private var track: AudioTrack? = null
    private var focused = false
    private var savedMode: Int? = null
    private var offset = 0
    private var pendingBytes = 0
    private var writtenFrames = 0L
    private val pump = Runnable {
        try {
            writePending()
        } catch (_: RuntimeException) {
            outputLost()
        }
    }

    init {
        channel.setMethodCallHandler { call, result ->
            audio.post {
                try {
                    val value = when (call.method) {
                        "open" -> open()
                        "write" -> enqueue(call.arguments as ByteArray)
                        "clear" -> clear()
                        "playing" -> playing()
                        "close" -> close()
                        else -> {
                            main.post { result.notImplemented() }
                            return@post
                        }
                    }
                    main.post { result.success(if (value is Unit) null else value) }
                } catch (_: Exception) {
                    main.post { result.error("AUDIO_OUTPUT", "Voice playback unavailable", null) }
                }
            }
        }
    }

    private fun open() {
        close()
        check(manager.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
        focused = true
        try {
            savedMode = manager.mode
            manager.mode = AudioManager.MODE_IN_COMMUNICATION
            val minimum = AudioTrack.getMinBufferSize(
                SAMPLE_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT,
            )
            check(minimum > 0)
            val format = AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                .build()
            val current = AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(format)
                .setBufferSizeInBytes(minimum)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
            track = current
            check(current.state == AudioTrack.STATE_INITIALIZED)
        } catch (error: Exception) {
            close()
            throw error
        }
    }

    private fun enqueue(pcm: ByteArray) {
        val current = checkNotNull(track)
        check(pcm.size <= MAX_QUEUED_BYTES - pendingBytes)
        if (pcm.isEmpty()) return
        pending.add(pcm)
        pendingBytes += pcm.size
        if (current.playState != AudioTrack.PLAYSTATE_PLAYING) current.play()
        audio.removeCallbacks(pump)
        writePending()
    }

    private fun writePending() {
        val current = track ?: return
        while (pending.isNotEmpty()) {
            val bytes = checkNotNull(pending.peek())
            val count = current.write(bytes, offset, bytes.size - offset, AudioTrack.WRITE_NON_BLOCKING)
            if (count < 0) {
                outputLost()
                return
            }
            if (count == 0) {
                audio.postDelayed(pump, 8)
                return
            }
            writtenFrames += count.toLong() / FRAME_BYTES
            pendingBytes -= count
            offset += count
            if (offset == bytes.size) {
                pending.remove()
                offset = 0
            }
        }
    }

    private fun outputLost() {
        runCatching { close() }
        main.post { channel.invokeMethod("outputLost", null) }
    }

    private fun playing(): Boolean {
        val current = track ?: return false
        val played = current.playbackHeadPosition.toLong() and 0xffffffffL
        return pending.isNotEmpty() || writtenFrames > played
    }

    private fun clear() {
        audio.removeCallbacks(pump)
        pending.clear()
        pendingBytes = 0
        offset = 0
        writtenFrames = 0
        val current = track ?: return
        if (current.state == AudioTrack.STATE_INITIALIZED) {
            if (current.playState == AudioTrack.PLAYSTATE_PLAYING) current.pause()
            current.flush()
        }
    }

    private fun close() {
        val current = track
        try {
            clear()
        } finally {
            track = null
            current?.release()
            savedMode?.let { manager.mode = it }
            savedMode = null
            if (focused) manager.abandonAudioFocusRequest(focus)
            focused = false
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        if (worker.isInitialized()) {
            audio.post { runCatching { close() } }
            thread.quitSafely()
        }
    }
}
