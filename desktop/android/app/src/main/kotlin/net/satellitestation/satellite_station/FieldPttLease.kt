package net.satellitestation.satellite_station

internal class FieldPttLease(private val now: () -> Long) {
    private val startedAt = now()
    private var expiresAt = startedAt + 1_500
    private var released = false

    val active: Boolean
        @Synchronized get() = !released && now() < expiresAt && now() - startedAt < 55_000

    @Synchronized fun renew() {
        if (active) expiresAt = now() + 1_500
    }

    @Synchronized fun release(): Boolean {
        if (released) return false
        released = true
        return true
    }
}
