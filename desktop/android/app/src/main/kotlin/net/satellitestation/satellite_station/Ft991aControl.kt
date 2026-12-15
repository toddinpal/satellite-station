package net.satellitestation.satellite_station

import java.util.Locale
import kotlin.math.abs

internal interface Ft991aCat {
    fun read(command: String): String
    fun write(command: String)
}

internal data class FieldRadioTarget(
    val rxHz: Int,
    val rxMode: String?,
    val txHz: Int?,
    val txMode: String?,
    val toneTenthsHz: Int?,
    val txIntervalMs: Long,
    val dialMoved: Boolean = false,
)

/** Serial executor owns all transactions and retains cleanup state on an I/O failure. */
internal class Ft991aControl(private var cat: Ft991aCat, private val clock: () -> Long) {
    private var originalTxVfo: String? = null
    private var restoreSwap = false
    private val restoreMenus = linkedMapOf<String, String>()
    private var verified: FieldRadioTarget? = null
    private var txProgrammedAt = 0L
    var keyAttempted = false
        private set
    var keyed = false
        private set

    val hasCleanup get() = keyAttempted || restoreMenus.isNotEmpty() || originalTxVfo != null || restoreSwap
    val voiceReady get() = restoreMenus.isEmpty() && verified?.txMode?.let(::modeCode) in voiceModes

    fun replaceLink(cat: Ft991aCat) { this.cat = cat }

    fun status(): Map<String, Any> {
        val tx = state()
        val mode = cat.read("MD0").singleOrNull()
        return mapOf(
            "vfoA" to frequency("FA"), "vfoB" to frequency("FB"),
            "mode" to (modes.entries.firstOrNull { it.value == mode }?.key ?: "Unknown"),
            "transmitting" to (tx != "0"), "splitVerified" to (verified != null),
            "voiceReady" to (tx == "0" && voiceReady),
        )
    }

    fun tune(target: FieldRadioTarget, allowed: () -> Boolean) {
        if (!allowed() || keyAttempted || state() != "0") return
        if (restoreMenus.isNotEmpty()) endVoice()
        require(target.rxHz in 30_000..470_000_000)
        val rxMode = target.rxMode?.let(::modeCode)
        check(cat.read("RI7") == "1") { "Select VFO A on the FT-991A for field CAT." }
        if (target.txHz == null) {
            endPass()
            setMode(rxMode, allowed)
            setFrequency("FA", target.rxHz, allowed)
            return
        }

        require(target.txHz in 30_000..470_000_000)
        val txMode = target.txMode?.let(::modeCode)
            ?: error("Set a supported uplink mode in the transponder profile.")
        val uplinkTone = target.toneTenthsHz?.let(::toneCode)
        require(uplinkTone == null || txMode in fmModes) { "An uplink tone requires FM." }
        val former = verified
        verified = null
        if (originalTxVfo == null) originalTxVfo = transmitVfo()
        if (former == null) {
            if (transmitVfo() == "1") setTransmitVfo("0", allowed)
            // Tune the intended bands first. Band changes may recall different radio modes.
            setFrequency("FA", target.rxHz, allowed)
            setFrequency("FB", target.txHz, allowed)
            prepareUplink(txMode, uplinkTone, allowed)
            setMode(rxMode, allowed)
        }
        val updateTx = former == null || target.dialMoved || clock() - txProgrammedAt >= target.txIntervalMs
        val txHz = if (updateTx) target.txHz else checkNotNull(former.txHz)
        if (updateTx) {
            setFrequency("FB", txHz, allowed)
            txProgrammedAt = clock()
        }
        setFrequency("FA", target.rxHz, allowed)
        if (former == null) setTransmitVfo("1", allowed)
        checkSplit(target.copy(txHz = txHz), txMode)
        verified = target.copy(txHz = txHz)
    }

    private fun prepareUplink(mode: Char, tone: String?, allowed: () -> Boolean) {
        // CAT mode and CTCSS settings address A; the swap happens once during setup.
        val current = readBand("OI")
        val fm = mode in fmModes
        if (current.mode == mode && !fm && !current.txClarifier) return
        writeReceiving("SV", allowed)
        restoreSwap = true
        try {
            setMode(mode, allowed)
            if (readBand("IF").txClarifier) set("XT", "0", allowed)
            if (fm) {
                if (tone != null) set("CN00", tone, allowed)
                set("CT0", if (tone == null) "0" else "2", allowed)
                set("OS0", "0", allowed)
            }
        } finally {
            restoreVfoOrder()
        }
    }

    private fun checkSplit(target: FieldRadioTarget, mode: Char) {
        check(cat.read("RI7") == "1" && transmitVfo() == "1") {
            "The radio did not confirm split with RX A and TX B."
        }
        val uplink = readBand("OI")
        check(uplink.mode == mode && !uplink.txClarifier && (mode !in fmModes ||
            (uplink.shift == '0' && uplink.tone == if (target.toneTenthsHz == null) '0' else '2'))) {
            "Check the FT-991A uplink mode, tone, clarifier and offset."
        }
        check(frequency("FB") == target.txHz && abs(frequency("FA") - target.rxHz) <= 10) {
            "The radio did not confirm both Doppler frequencies."
        }
    }

    fun beginVoice(allowed: () -> Boolean) {
        val target = checkNotNull(verified) { "Wait for verified Split CAT before holding PTT." }
        val mode = target.txMode?.let(::modeCode)
        check(mode != null && mode in voiceModes && !keyAttempted && restoreMenus.isEmpty()) {
            "Phone PTT requires a confirmed FM or SSB voice uplink."
        }
        check(state() == "0" && allowed()) { "The radio must be receiving before phone PTT." }
        try {
            val routing = if (mode in fmModes) listOf("EX077" to "1", "EX074" to "1")
                else listOf("EX109" to "1", "EX106" to "1")
            for ((menu, value) in listOf("VX" to "0", "EX036" to "01") + routing) {
                val previous = cat.read(menu)
                if (previous == value) continue
                check(menu != "EX036" || previous.matches(Regex("[0-9]{2}"))) { "The radio transmit timer did not read back." }
                restoreMenus[menu] = previous
                set(menu, value, allowed)
            }
            checkSplit(target, mode)
            check(state() == "0" && allowed()) { "PTT was released before the radio was ready." }
            keyAttempted = true
            cat.write("TX1")
            check(state() == "1") { "The radio did not confirm CAT PTT." }
            keyed = true
        } catch (error: Exception) {
            try { endVoice() } catch (cleanup: Exception) { error.addSuppressed(cleanup) }
            throw error
        }
    }

    fun endVoice() {
        if (keyAttempted) {
            keyed = false
            var receive = false
            for (attempt in 0 until 2) {
                try {
                    cat.write("TX0")
                    val state = state()
                    if (state == "0" || state == "2") {
                        keyAttempted = false
                        receive = state == "0"
                        break
                    }
                } catch (_: Exception) {
                    // Retry release even if the first write or readback failed.
                }
            }
            check(!keyAttempted) { "PTT release was not confirmed. Check the radio immediately." }
            if (!receive) return // Local microphone PTT is still active.
        }
        while (restoreMenus.isNotEmpty()) {
            val (menu, previous) = restoreMenus.entries.last()
            set(menu, previous) { true }
            restoreMenus.remove(menu)
        }
    }

    fun endPass() {
        verified = null
        endVoice()
        restoreVfoOrder()
        originalTxVfo?.let { previous ->
            if (transmitVfo() != previous) setTransmitVfo(previous) { true }
            originalTxVfo = null
        }
    }

    private fun restoreVfoOrder() {
        if (!restoreSwap) return
        writeReceiving("SV") { true }
        restoreSwap = false
    }

    private fun state() = cat.read("TX").also { check(it in setOf("0", "1", "2")) { "Unknown FT-991A transmit state." } }
    private fun transmitVfo() = cat.read("FT").also { check(it == "0" || it == "1") { "Unknown FT-991A transmit VFO." } }
    private fun frequency(register: String) = cat.read(register).toInt()

    private fun setTransmitVfo(value: String, allowed: () -> Boolean) {
        writeReceiving(if (value == "1") "FT3" else "FT2", allowed)
        check(transmitVfo() == value) { "The radio rejected the transmit VFO." }
    }

    private fun setFrequency(register: String, hz: Int, allowed: () -> Boolean) {
        if (frequency(register) == hz) return
        writeReceiving(register + "%09d".format(Locale.ROOT, hz), allowed)
        check(frequency(register) == hz || (register == "FA" && abs(frequency(register) - hz) <= 10)) {
            "The radio rejected the $register frequency."
        }
    }

    private fun setMode(mode: Char?, allowed: () -> Boolean) {
        if (mode != null) set("MD0", mode.toString(), allowed)
    }

    private fun set(command: String, value: String, allowed: () -> Boolean) {
        if (cat.read(command) == value) return
        writeReceiving(command + value, allowed)
        if (command.startsWith("EX")) Thread.sleep(100) // CAT may be busy just after storing a menu value.
        check(cat.read(command) == value) { "The radio rejected $command." }
    }

    private fun writeReceiving(command: String, allowed: () -> Boolean) {
        check(allowed() && state() == "0" && allowed()) { "CAT change paused. Radio must be receiving." }
        cat.write(command)
    }

    private data class BandStatus(val mode: Char, val txClarifier: Boolean, val tone: Char, val shift: Char)
    private fun readBand(register: String): BandStatus {
        val value = cat.read(register)
        check(Regex("\\d{12}[+-]\\d{6}[1-9A-E]\\d{5}").matches(value)) { "Invalid $register radio readback." }
        return BandStatus(value[19], value[18] == '1', value[21], value.last())
    }

    private fun modeCode(mode: String): Char? = when (val name = mode.trim().uppercase(Locale.ROOT)) {
        "FMN" -> 'B'
        "APRS", "PKTFM" -> 'A'
        "FT8", "FT4", "PKTUSB" -> 'C'
        else -> modes[name]
    }

    private fun toneCode(tenthsHz: Int): String {
        val index = tones.indexOf(tenthsHz)
        require(index >= 0) { "Use a supported CTCSS tone frequency." }
        return index.toString().padStart(3, '0')
    }

    private companion object {
        val fmModes = setOf('4', 'B', 'A')
        val voiceModes = setOf('1', '2', '4', 'B')
        val modes = mapOf("LSB" to '1', "USB" to '2', "CW" to '3', "FM" to '4', "AM" to '5',
            "RTTY-LSB" to '6', "CW-R" to '7', "DATA-LSB" to '8', "RTTY-USB" to '9',
            "DATA-FM" to 'A', "FM-N" to 'B', "DATA-USB" to 'C')
        val tones = listOf(670, 693, 719, 744, 770, 797, 825, 854, 885, 915, 948, 974, 1000, 1035,
            1072, 1109, 1148, 1188, 1230, 1273, 1318, 1365, 1413, 1462, 1514, 1567, 1598, 1622,
            1655, 1679, 1713, 1738, 1773, 1799, 1835, 1862, 1899, 1928, 1966, 1995, 2035, 2065,
            2107, 2181, 2257, 2291, 2336, 2418, 2503, 2541)
    }
}
