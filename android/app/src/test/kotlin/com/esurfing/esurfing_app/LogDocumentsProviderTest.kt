package com.esurfing.esurfing_app

import android.app.Application
import android.content.ComponentName
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import java.io.File
import java.io.FileNotFoundException
import java.nio.file.Files
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class LogDocumentsProviderTest {
    private val context = RuntimeEnvironment.getApplication()
    private val provider = LogDocumentsProvider()
    private val dir = File(context.filesDir, "logs")

    private fun attach() {
        val info = context.packageManager.getProviderInfo(ComponentName(context, provider.javaClass), 0)
        assertEquals("android.permission.MANAGE_DOCUMENTS", info.readPermission)
        assertEquals(info.readPermission, info.writePermission)
        assertTrue(info.grantUriPermissions && info.exported)
        provider.attachInfo(context, info)
    }

    @Test
    fun pickerListsLogsAndArchivesAndCanReadRotatedLogs() {
        attach()
        val root = provider.queryRoots(arrayOf(Root.COLUMN_DOCUMENT_ID)).use {
            assertTrue(it.moveToFirst())
            it.getString(0)
        }
        dir.mkdirs()
        File(dir, "app.log.2").writeText("old log")
        File(dir, "nested").mkdir()
        File(dir, "nested/archive.log").writeText("archive")
        val privateFile = File(context.filesDir, "private").apply { writeText("private") }
        Files.createSymbolicLink(File(dir, "link").toPath(), privateFile.toPath())
        val document = provider.queryChildDocuments(root, arrayOf(Document.COLUMN_DOCUMENT_ID,
            Document.COLUMN_DISPLAY_NAME, Document.COLUMN_FLAGS), sortOrder = null).use {
            assertEquals(2, it.count)
            assertTrue(it.moveToFirst())
            assertEquals("app.log.2", it.getString(1))
            assertEquals(0, it.getInt(2))
            it.getString(0)
        }
        assertTrue(provider.isChildDocument(root, document))
        assertTrue(provider.isChildDocument("$root/nested", "$root/nested/archive.log"))
        provider.queryChildDocuments("$root/nested", arrayOf(Document.COLUMN_DISPLAY_NAME), sortOrder = null).use {
            assertTrue(it.moveToFirst())
            assertEquals("archive.log", it.getString(0))
        }
        val text = ParcelFileDescriptor.AutoCloseInputStream(provider.openDocument(document, "r", null))
            .bufferedReader().use { it.readText() }
        assertEquals("old log", text)
        for (mode in listOf("w", "rw", "wa", "rwt")) {
            assertThrows(FileNotFoundException::class.java) { provider.openDocument(document, mode, null) }
        }
        for (id in listOf("$root/link", "$root/../private", "$root/nested/../app.log.2", privateFile.path)) {
            assertFalse(provider.isChildDocument(root, id))
            assertThrows(FileNotFoundException::class.java) { provider.queryDocument(id, null) }
            assertThrows(FileNotFoundException::class.java) { provider.openDocument(id, "r", null) }
        }
    }

    @Test
    fun symlinkedRootCannotExposeOtherDirectories() {
        attach()
        Files.createSymbolicLink(dir.toPath(), context.cacheDir.toPath())
        File(context.cacheDir, "private").writeText("private")
        assertThrows(FileNotFoundException::class.java) { provider.queryChildDocuments("logs", null, sortOrder = null) }
        assertThrows(FileNotFoundException::class.java) { provider.openDocument("logs/private", "r", null) }
    }
}
