package com.vecvel.dovo.library.downloads

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import java.util.Locale

class DownloadForegroundService : Service() {
    companion object {
        const val CHANNEL_ID = "dovo_downloads"
        const val NOTIF_ID = 41001
        const val COMPLETE_NOTIF_BASE_ID = 41100

        const val ACTION_START_OR_UPDATE = "com.vecvel.dovo.library.downloads.UPDATE"
        const val ACTION_CANCEL = "com.vecvel.dovo.library.downloads.CANCEL"
        const val ACTION_STOP = "com.vecvel.dovo.library.downloads.STOP"

        const val EXTRA_ID = "id"
        const val EXTRA_TITLE = "title"
        const val EXTRA_RECEIVED = "received"
        const val EXTRA_TOTAL = "total"

        @Volatile
        var onCancelFromNotification: ((String) -> Unit)? = null

        fun updateProgress(context: Context, id: String, title: String, received: Long, total: Long) {
            val intent = Intent(context, DownloadForegroundService::class.java).apply {
                action = ACTION_START_OR_UPDATE
                putExtra(EXTRA_ID, id)
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_RECEIVED, received)
                putExtra(EXTRA_TOTAL, total)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                try {
                    context.startForegroundService(intent)
                } catch (_: Exception) {
                    // Fallback silently when background start restrictions apply.
                }
            } else {
                context.startService(intent)
            }
        }

        fun finish(context: Context, id: String, title: String, completed: Boolean, stopForeground: Boolean) {
            ensureChannel(context)
            if (completed) {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
                    flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                }
                val contentPi = if (launch != null) {
                    PendingIntent.getActivity(
                        context,
                        id.hashCode(),
                        launch,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    )
                } else null
                val doneNotif = NotificationCompat.Builder(context, CHANNEL_ID)
                    .setSmallIcon(android.R.drawable.stat_sys_download_done)
                    .setContentTitle(title)
                    .setContentText("Download complete")
                    .setAutoCancel(true)
                    .setPriority(NotificationCompat.PRIORITY_DEFAULT)
                    .apply { if (contentPi != null) setContentIntent(contentPi) }
                    .build()
                try {
                    nm.notify(COMPLETE_NOTIF_BASE_ID + (id.hashCode() and 0xFF), doneNotif)
                } catch (_: SecurityException) {
                }
            }
            if (stopForeground) {
                val stopIntent = Intent(context, DownloadForegroundService::class.java).apply {
                    action = ACTION_STOP
                }
                try {
                    context.startService(stopIntent)
                } catch (_: Exception) {
                }
            }
        }

        private fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                    val ch = NotificationChannel(
                        CHANNEL_ID,
                        "Downloads",
                        NotificationManager.IMPORTANCE_LOW,
                    ).apply {
                        description = "Active file downloads"
                    }
                    nm.createNotificationChannel(ch)
                }
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannel(this)
        when (intent?.action) {
            ACTION_CANCEL -> {
                val id = intent.getStringExtra(EXTRA_ID)
                if (!id.isNullOrEmpty()) {
                    onCancelFromNotification?.invoke(id)
                }
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    stopForeground(STOP_FOREGROUND_REMOVE)
                } else {
                    @Suppress("DEPRECATION")
                    stopForeground(true)
                }
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_START_OR_UPDATE -> {
                val id = intent.getStringExtra(EXTRA_ID) ?: "download"
                val title = intent.getStringExtra(EXTRA_TITLE) ?: "Downloading"
                val received = intent.getLongExtra(EXTRA_RECEIVED, 0L)
                val total = intent.getLongExtra(EXTRA_TOTAL, -1L)
                val notif = buildProgressNotification(id, title, received, total)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    startForeground(
                        NOTIF_ID,
                        notif,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                    )
                } else {
                    startForeground(NOTIF_ID, notif)
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun buildProgressNotification(
        id: String,
        title: String,
        received: Long,
        total: Long,
    ): Notification {
        val cancelIntent = Intent(this, DownloadForegroundService::class.java).apply {
            action = ACTION_CANCEL
            putExtra(EXTRA_ID, id)
        }
        val cancelPi = PendingIntent.getService(
            this,
            id.hashCode(),
            cancelIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val launch = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPi = if (launch != null) {
            PendingIntent.getActivity(
                this,
                0,
                launch,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        } else null

        val determinate = total > 0
        val percent = if (determinate) ((received * 100) / total).toInt().coerceIn(0, 100) else 0
        val text = if (determinate) {
            "${formatMb(received)} / ${formatMb(total)} ($percent%)"
        } else {
            formatMb(received)
        }

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setProgress(100, percent, !determinate)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Cancel", cancelPi)
            .apply { if (openPi != null) setContentIntent(openPi) }
            .build()
    }

    private fun formatMb(bytes: Long): String {
        val mb = bytes / (1024.0 * 1024.0)
        return if (mb >= 1.0) String.format(Locale.US, "%.1f MB", mb)
        else "${(bytes / 1024L).coerceAtLeast(1L)} KB"
    }
}
