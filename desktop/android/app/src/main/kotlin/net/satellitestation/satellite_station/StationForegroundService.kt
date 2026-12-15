package net.satellitestation.satellite_station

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
import android.os.PowerManager

internal enum class StationWork(private val declaredTypes: Int) {
    TRACKING(ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE),
    REMOTE_AUDIO(ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK),
    USB_AUDIO(ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE);

    val types: Int get() = if (Build.VERSION.SDK_INT >= 30) declaredTypes
        else declaredTypes and ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE.inv()
}

/** Keeps the Flutter station session running while its activity is hidden. */
class StationForegroundService : Service() {
    companion object {
        private const val CHANNEL = "station_activity"
        private const val NOTIFICATION = 417
        private const val STOP = "net.satellitestation.satellite_station.STOP"
        private const val INITIAL_TYPES = "initialTypes"
        private val work = mutableSetOf<StationWork>()
        private var service: StationForegroundService? = null
        private var starting = false
        private val pending = mutableListOf<(Exception?) -> Unit>()
        internal var onStopRequested: (() -> Unit)? = null

        @Volatile private var activeTypes = 0
        internal fun supports(work: StationWork): Boolean = activeTypes and work.types == work.types

        // The activity and service invoke this on the Android main thread.
        internal fun set(context: Context, role: StationWork, enabled: Boolean, done: (Exception?) -> Unit = {}) {
            val changed = if (enabled) work.add(role) else work.remove(role)
            if (!changed && (!enabled || supports(role))) {
                done(null)
                return
            }
            if (!enabled && service == null) {
                done(null)
                return
            }
            try {
                if (service != null) {
                    service!!.show(types())
                    done(null)
                } else {
                    if (!starting) {
                        val intent = Intent(context, StationForegroundService::class.java)
                            .putExtra(INITIAL_TYPES, types())
                        if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
                        else context.startService(intent)
                        starting = true
                    }
                    pending.add(done)
                }
            } catch (error: Exception) {
                if (changed && enabled) work.remove(role)
                done(error)
            }
        }

        internal fun clear() {
            work.clear()
            service?.show(0)
        }

        private fun types(): Int = work.fold(0) { result, role -> result or role.types }
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) {
            clear()
            onStopRequested?.invoke()
            return START_NOT_STICKY
        }
        service = this
        starting = false
        val callbacks = pending.toList()
        pending.clear()
        try {
            val requested = types()
            // Android requires a foreground notification even if work was canceled
            // before the original start intent reached the service.
            val initial = intent?.getIntExtra(INITIAL_TYPES, 0) ?: 0
            if (requested == 0 && initial != 0) show(initial)
            show(requested)
            callbacks.forEach { it(null) }
        } catch (error: Exception) {
            work.clear()
            show(0)
            callbacks.forEach { it(error) }
        }
        return START_NOT_STICKY
    }

    private fun show(types: Int) {
        if (types == 0) {
            if (service === this) service = null
            activeTypes = 0
            releaseWakeLock()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return
        }
        val notifications = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(NotificationChannel(
                CHANNEL, "Station activity", NotificationManager.IMPORTANCE_LOW,
            ))
        }
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val stop = PendingIntent.getService(
            this, 1, Intent(this, StationForegroundService::class.java).setAction(STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val tracking = types and StationWork.TRACKING.types != 0
        val listening = types and StationWork.REMOTE_AUDIO.types != 0
        val description = when {
            tracking && listening -> "Tracking and receive audio active"
            tracking -> "Tracking active"
            else -> "Receive audio active"
        }
        @Suppress("DEPRECATION")
        val notification = (if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL)
            else Notification.Builder(this))
            .setSmallIcon(android.R.drawable.ic_menu_compass)
            .setContentTitle("Satellite Station")
            .setContentText(description)
            .setContentIntent(open)
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Stop station", stop).build())
            .build()
        if (Build.VERSION.SDK_INT >= 29) startForeground(NOTIFICATION, notification, types)
        else startForeground(NOTIFICATION, notification)
        activeTypes = types
        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "SatelliteStation:active")
                .apply { acquire() }
        }
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    override fun onDestroy() {
        if (service === this) {
            service = null
            activeTypes = 0
        }
        releaseWakeLock()
        super.onDestroy()
    }
}
