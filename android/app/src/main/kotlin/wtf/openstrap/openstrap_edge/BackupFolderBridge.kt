package wtf.openstrap.openstrap_edge

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

/** SAF operations for a chosen backup folder. No broad storage permission.
 * Registered on the cached engine so writes do not depend on an Activity.
 * The picker alone borrows the visible Activity, like CompanionBridge.
 */
object BackupFolderBridge {
    private const val REQUEST_PICK_FOLDER = 0x5A41
    private const val REQUEST_SAVE_AS = 0x5A42
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var pendingPick: MethodChannel.Result? = null

    /** A manual export waiting on the system "Save as" picker. */
    private data class PendingSave(val result: MethodChannel.Result, val source: File)
    private var pendingSave: PendingSave? = null

    fun register(engine: FlutterEngine, context: Context) {
        val app = context.applicationContext
        MethodChannel(engine.dartExecutor.binaryMessenger, "openstrap/backup_folder")
            .setMethodCallHandler { call, result ->
                if (call.method == "pick") {
                    pick(result)
                } else if (call.method == "saveAs") {
                    saveAs(call, result)
                } else if (call.method in setOf("list", "write", "rename", "delete", "release")) {
                    run(result) { dispatch(app, call) }
                } else {
                    result.notImplemented()
                }
            }
    }

    private fun run(
        result: MethodChannel.Result,
        lostAccess: String = "Backup folder is unavailable. Choose it again or use the default folder.",
        fallback: String = "Could not access the backup folder.",
        operation: () -> Any?,
    ) {
        worker.execute {
            try {
                val value = operation()
                main.post { result.success(value) }
            } catch (e: Exception) {
                val code = if (e is SecurityException) "folder_access_lost" else "folder_io"
                val message = if (e is SecurityException) lostAccess else e.message ?: fallback
                main.post { result.error(code, message, null) }
            }
        }
    }

    private fun pick(result: MethodChannel.Result) {
        val activity = CompanionBridge.currentActivity
        if (activity == null || activity.isFinishing) {
            result.error("no_activity", "Open the app to choose a backup folder.", null)
            return
        }
        if (pendingPick != null) {
            result.error("picker_busy", "A folder picker is already open.", null)
            return
        }
        pendingPick = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)
            }
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, REQUEST_PICK_FOLDER)
        } catch (e: Exception) {
            pendingPick = null
            result.error("picker_failed", e.message, null)
        }
    }

    /** Ask where one finished export goes (ACTION_CREATE_DOCUMENT), then copy
     * it there on the worker. One-shot: no persisted grant, no storage
     * permission. The source is streamed, never held in memory. */
    private fun saveAs(call: MethodCall, result: MethodChannel.Result) {
        val activity = CompanionBridge.currentActivity
        if (activity == null || activity.isFinishing) {
            result.error("no_activity", "Open the app to choose where to save.", null)
            return
        }
        if (pendingSave != null) {
            result.error("picker_busy", "A save dialog is already open.", null)
            return
        }
        val sourcePath = call.argument<String>("source")
        if (sourcePath == null) {
            result.error("bad_args", "Missing source", null)
            return
        }
        val source = File(sourcePath)
        val name = call.argument<String>("name") ?: source.name
        val mime = call.argument<String>("mime") ?: "application/octet-stream"
        pendingSave = PendingSave(result, source)
        try {
            val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = mime
                putExtra(Intent.EXTRA_TITLE, name)
            }
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, REQUEST_SAVE_AS)
        } catch (e: Exception) {
            pendingSave = null
            result.error("picker_failed", e.message, null)
        }
    }

    fun cancelPicker() {
        pendingPick?.let { pendingPick = null; it.success(null) }
        pendingSave?.let { pendingSave = null; it.result.success(null) }
    }

    private fun handleSaveResult(context: Context, resultCode: Int, data: Intent?) {
        val pending = pendingSave ?: return
        pendingSave = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending.result.success(null)
            return
        }
        run(pending.result,
            lostAccess = "The chosen location stopped allowing access. Choose another one.",
            fallback = "Could not save to the chosen location.") {
            val resolver = context.contentResolver
            try {
                // "wt", not "w": the picker can return an existing file, and since
                // Android 10 "w" may leave the old file's tail after a shorter export.
                val output = resolver.openOutputStream(uri, "wt")
                    ?: throw IOException("Could not write to the chosen location.")
                output.use { sink -> pending.source.inputStream().use { it.copyTo(sink) } }
            } catch (e: Exception) {
                // The picker already created the document: don't leave a
                // truncated export behind under the name the user chose.
                val removed = try {
                    DocumentsContract.deleteDocument(resolver, uri)
                } catch (_: Exception) { false }
                if (removed) throw e
                // Some providers refuse deletes. Empty it instead, so what is
                // left cannot pass for a finished export, and say so.
                try { resolver.openOutputStream(uri, "wt")?.close() } catch (_: Exception) {}
                if (e is SecurityException) throw e
                throw IOException(
                    "Could not save the export, and the chosen location kept an " +
                        "empty file under the name you picked. Delete it there.", e)
            }
            var shown = pending.source.name
            try {
                resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) shown = it.getString(0) ?: shown
                }
            } catch (_: Exception) {}
            mapOf("uri" to uri.toString(), "name" to shown)
        }
    }

    fun handleActivityResult(context: Context, requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == REQUEST_SAVE_AS) {
            handleSaveResult(context, resultCode, data)
            return true
        }
        if (requestCode != REQUEST_PICK_FOLDER) return false
        val result = pendingPick ?: return true
        pendingPick = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        val flags = (data?.flags ?: 0) and (Intent.FLAG_GRANT_READ_URI_PERMISSION or
            Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        run(result) {
            if (flags != (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)) {
                throw SecurityException("Read and write access is required.")
            }
            val resolver = context.contentResolver
            val alreadyGranted = resolver.persistedUriPermissions.any { it.uri == uri }
            resolver.takePersistableUriPermission(uri, flags)
            try {
                val root = root(context, uri.toString())
                val info = document(context, root)
                if ((info.flags and DocumentsContract.Document.FLAG_DIR_SUPPORTS_CREATE) == 0) {
                    throw IOException("This folder does not allow backups to be created. Choose another folder.")
                }
                mapOf("uri" to uri.toString(), "name" to info.name)
            } catch (e: Exception) {
                if (!alreadyGranted) {
                    try { resolver.releasePersistableUriPermission(uri, flags) } catch (_: Exception) {}
                }
                throw e
            }
        }
        return true
    }

    private data class Document(val uri: Uri, val name: String, val flags: Int, val directory: Boolean) {
        fun json() = mapOf("uri" to uri.toString(), "name" to name)
    }

    private val projection = arrayOf(
        DocumentsContract.Document.COLUMN_DOCUMENT_ID,
        DocumentsContract.Document.COLUMN_DISPLAY_NAME,
        DocumentsContract.Document.COLUMN_FLAGS,
        DocumentsContract.Document.COLUMN_MIME_TYPE,
    )

    private fun root(context: Context, tree: String): Uri {
        val uri = Uri.parse(tree)
        if (uri.scheme != "content" || !DocumentsContract.isTreeUri(uri) ||
            context.contentResolver.persistedUriPermissions.none {
                it.uri == uri && it.isReadPermission && it.isWritePermission
            }) {
            throw SecurityException("The saved folder grant is unavailable.")
        }
        return DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
    }

    private fun document(context: Context, uri: Uri): Document {
        val cursor = context.contentResolver.query(uri, projection, null, null, null)
            ?: throw IOException("Could not read the backup folder.")
        cursor.use {
            if (!it.moveToFirst()) throw IOException("The backup folder or file no longer exists.")
            return Document(uri, it.getString(1), it.getInt(2),
                it.getString(3) == DocumentsContract.Document.MIME_TYPE_DIR)
        }
    }

    private fun children(context: Context, root: Uri): List<Document> {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(root,
            DocumentsContract.getDocumentId(root))
        val cursor = context.contentResolver.query(children, projection, null, null, null)
            ?: throw IOException("Could not list the backup folder.")
        return cursor.use {
            val entries = mutableListOf<Document>()
            while (it.moveToNext()) {
                entries.add(Document(DocumentsContract.buildDocumentUriUsingTree(root, it.getString(0)),
                    it.getString(1), it.getInt(2),
                    it.getString(3) == DocumentsContract.Document.MIME_TYPE_DIR))
            }
            entries
        }
    }

    private fun child(context: Context, root: Uri, uri: String): Document =
        children(context, root).firstOrNull { it.uri.toString() == uri && !it.directory }
            ?: throw IOException("The backup file no longer exists in this folder.")

    private fun dispatch(context: Context, call: MethodCall): Any? {
        val tree = call.argument<String>("tree") ?: throw IllegalArgumentException("Missing folder")
        if (call.method == "release") {
            val grant = context.contentResolver.persistedUriPermissions.firstOrNull { it.uri.toString() == tree }
            if (grant != null) {
                var flags = 0
                if (grant.isReadPermission) flags = flags or Intent.FLAG_GRANT_READ_URI_PERMISSION
                if (grant.isWritePermission) flags = flags or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                context.contentResolver.releasePersistableUriPermission(grant.uri, flags)
            }
            return null
        }
        val root = root(context, tree)
        return when (call.method) {
            "list" -> children(context, root).filter { !it.directory }.map { it.json() }
            "write" -> {
                val name = call.argument<String>("name") ?: throw IllegalArgumentException("Missing filename")
                requireBackupFileName(name)
                if (children(context, root).any { it.name == name }) {
                    throw IOException("Backup filename is already in use.")
                }
                val source = File(call.argument<String>("source") ?: throw IllegalArgumentException("Missing source"))
                val uri = DocumentsContract.createDocument(context.contentResolver, root,
                    "application/octet-stream", name) ?: throw IOException("Could not create a backup file.")
                try {
                    val info = document(context, uri)
                    if (info.name != name || !canPublishBackup(info.flags)) {
                        throw IOException("This folder cannot publish backups safely. Choose another folder.")
                    }
                    val output = context.contentResolver.openOutputStream(uri, "w")
                        ?: throw IOException("Could not write the backup file.")
                    output.use { sink -> source.inputStream().use { it.copyTo(sink) } }
                    info.json()
                } catch (e: Exception) {
                    try { DocumentsContract.deleteDocument(context.contentResolver, uri) } catch (_: Exception) {}
                    throw e
                }
            }
            "rename" -> {
                val name = call.argument<String>("name") ?: throw IllegalArgumentException("Missing filename")
                requireBackupFileName(name)
                val info = child(context, root, call.argument<String>("uri") ?: "")
                if (children(context, root).any { it.name == name }) {
                    throw IOException("Backup filename is already in use.")
                }
                val renamed = DocumentsContract.renameDocument(context.contentResolver, info.uri, name)
                    ?: throw IOException("Could not publish the backup file.")
                val published = document(context, renamed)
                if (published.name != name) {
                    try { DocumentsContract.deleteDocument(context.contentResolver, renamed) } catch (_: Exception) {}
                    throw IOException("The folder changed the backup filename. Choose another folder.")
                }
                published.json()
            }
            "delete" -> {
                val info = child(context, root, call.argument<String>("uri") ?: "")
                if (!DocumentsContract.deleteDocument(context.contentResolver, info.uri)) {
                    throw IOException("Could not delete an old backup.")
                }
                null
            }
            else -> throw IllegalArgumentException("Unknown backup operation")
        }
    }
}

/** A staging file must support all three operations before any bytes are sent. */
internal fun canPublishBackup(flags: Int): Boolean {
    val required = DocumentsContract.Document.FLAG_SUPPORTS_WRITE or
        DocumentsContract.Document.FLAG_SUPPORTS_RENAME or DocumentsContract.Document.FLAG_SUPPORTS_DELETE
    return (flags and required) == required
}

internal fun requireBackupFileName(name: String) {
    require(name.isNotEmpty() && name != "." && name != ".." &&
        !name.contains('/') && !name.contains('\\') && !name.contains('\u0000'))
}
