package com.esurfing.esurfing_app

import android.app.Activity
import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class LogExportTest {
    private val context = RuntimeEnvironment.getApplication()
    private val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
    private val host = ActivityHost().apply { attach(activity); resume(activity) }
    private val exporter = LogExport(context, host) { it.run() }
    private val file = File(context.cacheDir, "export.zip").apply { writeBytes(byteArrayOf(0, 1, -1)) }
    private val shadow = shadowOf(activity)

    private class Result : MethodChannel.Result {
        val replies = mutableListOf<Any?>()
        override fun success(result: Any?) { replies.add(result) }
        override fun error(code: String, message: String?, details: Any?) { replies.add(code) }
        override fun notImplemented() = fail("Unexpected reply")
    }

    @Test
    fun saveCopiesBytesToPickedDocumentAndKeepsActivityWhilePickerIsOpen() {
        val result = Result()
        host.setBackgroundDestroyMinutes(1)
        exporter.start(file.path, "history.zip", result)
        val picker = shadow.nextStartedActivityForResult
        assertEquals(Intent.ACTION_CREATE_DOCUMENT, picker.intent.action)
        assertEquals("application/zip", picker.intent.type)
        assertTrue(picker.intent.hasCategory(Intent.CATEGORY_OPENABLE))
        assertEquals("history.zip", picker.intent.getStringExtra(Intent.EXTRA_TITLE))
        val busy = Result()
        exporter.start(file.path, "second.zip", busy)
        assertEquals(listOf("log_export"), busy.replies)
        host.pause(activity)
        host.stop(activity)
        shadowOf(Looper.getMainLooper()).idleFor(2, TimeUnit.MINUTES)
        assertFalse(activity.isFinishing)
        val uri = Uri.parse("content://picked/history")
        val output = ByteArrayOutputStream()
        shadowOf(context.contentResolver).registerOutputStreamSupplier(uri) { output }
        assertFalse(exporter.onResult(picker.requestCode + 1, Activity.RESULT_CANCELED, null))
        exporter.onResult(picker.requestCode, Activity.RESULT_OK, Intent().setData(uri))
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(activity.isFinishing)
        assertEquals(listOf(true), result.replies)
        assertArrayEquals(file.readBytes(), output.toByteArray())
    }

    @Test
    fun cancellationAllowsRetryAndInvalidSourceOrDestinationFails() {
        val result = Result()
        exporter.start(File(context.filesDir, "private.zip").apply { writeText("secret") }.path, "a.zip", result)
        assertNull(shadow.nextStartedActivityForResult)
        exporter.start(file.path, "a.zip", result)
        exporter.onResult(shadow.nextStartedActivityForResult.requestCode, Activity.RESULT_CANCELED, null)
        exporter.start(file.path, "a.zip", result)
        exporter.onResult(shadow.nextStartedActivityForResult.requestCode, Activity.RESULT_OK,
            Intent().setData(Uri.fromFile(file)))
        assertEquals(listOf("log_export", false, "log_export"), result.replies)
    }
}
