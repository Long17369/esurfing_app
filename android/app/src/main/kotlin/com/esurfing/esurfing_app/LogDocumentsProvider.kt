package com.esurfing.esurfing_app

import android.database.MatrixCursor
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import java.io.File
import java.io.FileNotFoundException

class LogDocumentsProvider : DocumentsProvider() {
    private val rootId = "logs"
    private val title = "校园网助手日志"
    private val documentColumns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
        Document.COLUMN_MIME_TYPE, Document.COLUMN_FLAGS, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED)

    override fun onCreate() = true

    override fun queryRoots(projection: Array<out String>?): MatrixCursor {
        val cursor = MatrixCursor(projection ?: arrayOf(Root.COLUMN_ROOT_ID, Root.COLUMN_DOCUMENT_ID,
            Root.COLUMN_TITLE, Root.COLUMN_FLAGS, Root.COLUMN_ICON, Root.COLUMN_MIME_TYPES))
        cursor.newRow().apply {
            add(Root.COLUMN_ROOT_ID, rootId)
            add(Root.COLUMN_DOCUMENT_ID, rootId)
            add(Root.COLUMN_TITLE, title)
            add(Root.COLUMN_FLAGS, Root.FLAG_LOCAL_ONLY or Root.FLAG_SUPPORTS_IS_CHILD)
            add(Root.COLUMN_ICON, R.mipmap.ic_launcher)
            add(Root.COLUMN_MIME_TYPES, "text/plain\napplication/gzip\napplication/octet-stream")
        }
        return cursor
    }

    private fun root(): File {
        val dir = File(requireNotNull(context).filesDir.canonicalFile, "logs")
        if (dir.canonicalFile != dir) throw FileNotFoundException()
        return dir
    }

    private fun resolve(id: String): File {
        val dir = root()
        if (id == rootId) return dir
        if (!id.startsWith("$rootId/")) throw FileNotFoundException()
        val relative = id.substringAfter('/')
        if (relative.split('/').any { it.isEmpty() || it == "." || it == ".." || '\\' in it || '\u0000' in it }) {
            throw FileNotFoundException()
        }
        val file = File(dir, relative)
        if (file.canonicalFile != file || !(file.isFile || file.isDirectory)) throw FileNotFoundException()
        return file
    }

    private fun MatrixCursor.document(id: String, file: File) {
        val directory = id == rootId || file.isDirectory
        newRow().apply {
            add(Document.COLUMN_DOCUMENT_ID, id)
            add(Document.COLUMN_DISPLAY_NAME, if (id == rootId) title else file.name)
            add(Document.COLUMN_MIME_TYPE, when {
                directory -> Document.MIME_TYPE_DIR
                file.name.endsWith(".gz") -> "application/gzip"
                ".log" in file.name || file.name == "log-version" -> "text/plain"
                else -> "application/octet-stream"
            })
            add(Document.COLUMN_FLAGS, 0)
            add(Document.COLUMN_SIZE, if (directory) null else file.length())
            add(Document.COLUMN_LAST_MODIFIED, file.lastModified())
        }
    }

    override fun queryDocument(documentId: String, projection: Array<out String>?) =
        MatrixCursor(projection ?: documentColumns).apply { document(documentId, resolve(documentId)) }

    override fun queryChildDocuments(parentDocumentId: String, projection: Array<out String>?, sortOrder: String?) =
        MatrixCursor(projection ?: documentColumns).apply {
            val parent = resolve(parentDocumentId)
            if (parentDocumentId != rootId && !parent.isDirectory) throw FileNotFoundException()
            for (file in parent.listFiles().orEmpty().sortedBy { it.name }) {
                val id = "$parentDocumentId/${file.name}"
                try {
                    document(id, resolve(id))
                } catch (_: FileNotFoundException) {
                    // Skip non-files, symbolic links, and files removed during rotation.
                }
            }
        }

    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean =
        documentId.startsWith("$parentDocumentId/") && try {
            resolve(parentDocumentId).isDirectory && resolve(documentId).exists()
        } catch (_: FileNotFoundException) {
            false
        }

    override fun openDocument(documentId: String, mode: String, signal: CancellationSignal?): ParcelFileDescriptor {
        if (mode != "r" || documentId == rootId) throw FileNotFoundException("Read-only log files")
        val file = resolve(documentId)
        if (!file.isFile) throw FileNotFoundException()
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }
}
