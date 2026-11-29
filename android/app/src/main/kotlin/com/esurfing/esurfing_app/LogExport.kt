package com.esurfing.esurfing_app

import android.app.Activity
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.lang.ref.WeakReference
import java.util.concurrent.Executor
import java.util.concurrent.Executors

internal class LogExport(
    private val context: Context,
    private val host: ActivityHost,
    private val worker: Executor = Executors.newSingleThreadExecutor(),
) {
    private val request = 1003
    private data class Pending(val file: File, val result: MethodChannel.Result)
    private var pending: Pending? = null
    private var pickerOwner: WeakReference<Activity>? = null

    fun start(path: String?, name: String?, result: MethodChannel.Result) {
        val activity = host.foregroundActivity()
        if (activity == null || pending != null) {
            result.error("log_export", "No foreground UI or another export is in progress", null)
            return
        }
        try {
            val file = path?.let(::File)?.canonicalFile
            if (file == null || !file.startsWith(context.cacheDir.canonicalFile) || !file.isFile ||
                name.isNullOrBlank() || !name.endsWith(".zip", ignoreCase = true) ||
                name.any { it == '/' || it == '\\' || it.isISOControl() }
            ) throw IOException("Expected a cached archive and a ZIP filename")
            pending = Pending(file, result)
            pickerOwner = WeakReference(activity)
            host.setDocumentPickerActive(true)
            @Suppress("DEPRECATION")
            activity.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE).setType("application/zip")
                .putExtra(Intent.EXTRA_TITLE, name), request)
        } catch (e: Exception) {
            pending = null
            closePicker()
            result.error("log_export", e.message, null)
        }
    }

    private fun closePicker() {
        pickerOwner = null
        host.setDocumentPickerActive(false)
    }

    fun cancelPicker(activity: Activity) {
        if (pickerOwner?.get() === activity) onResult(request, Activity.RESULT_CANCELED, null)
    }

    fun onResult(code: Int, status: Int, data: Intent?): Boolean {
        if (code != request) return false
        val export = pending ?: return true
        if (pickerOwner == null) return true
        closePicker()
        val uri = data?.data
        when {
            status == Activity.RESULT_CANCELED -> {
                pending = null
                export.result.success(false)
            }
            status != Activity.RESULT_OK || uri?.scheme != ContentResolver.SCHEME_CONTENT -> {
                pending = null
                export.result.error("log_export", "Expected a writable document URI", null)
            }
            else -> worker.execute {
                val error = try {
                    export.file.inputStream().use { input ->
                        val output = context.contentResolver.openOutputStream(uri, "wt")
                            ?: throw IOException("Cannot open output document")
                        output.use { input.copyTo(it) }
                    }
                    null
                } catch (e: Exception) {
                    e
                }
                Handler(Looper.getMainLooper()).post {
                    pending = null
                    if (error == null) export.result.success(true)
                    else export.result.error("log_export", error.message, null)
                }
            }
        }
        return true
    }
}
