package net.satellitestation.satellite_station

private class SimulatedRadio : Ft991aCat {
    private data class Vfo(var hz: Int, var mode: Char, var tone: String = "0", var shift: String = "0")
    private var a = Vfo(438_000_000, '2')
    private var b = Vfo(144_200_000, '2', "0", "1")
    private var transmitVfo = "0"
    var ptt = "0"
    var ignoreRelease = false
    var rejectSplit = false
    val writes = mutableListOf<String>()
    val menus = mutableMapOf("VX" to "1", "EX036" to "00", "EX077" to "0", "EX074" to "0", "CN00" to "012")

    private fun info(vfo: Vfo) = "000${vfo.hz.toString().padStart(9, '0')}+000000${vfo.mode}0${vfo.tone}00${vfo.shift}"
    override fun read(command: String) = when (command) {
        "TX" -> ptt
        "RI7" -> "1"
        "FT" -> transmitVfo
        "FA" -> a.hz.toString().padStart(9, '0')
        "FB" -> b.hz.toString().padStart(9, '0')
        "MD0" -> a.mode.toString()
        "IF" -> info(a)
        "OI" -> info(b)
        "OS0" -> a.shift
        "CT0" -> a.tone
        else -> menus.getValue(command)
    }

    override fun write(command: String) {
        writes.add(command)
        if (ptt != "0" && command != "TX0") error("Attempted to tune during PTT.")
        when {
            command == "SV" -> { val temporary = a; a = b; b = temporary }
            command == "FT2" -> transmitVfo = "0"
            command == "FT3" -> if (!rejectSplit) transmitVfo = "1"
            command == "TX1" -> ptt = "1"
            command == "TX0" -> if (!ignoreRelease) ptt = "0"
            command.startsWith("FA") -> a.hz = command.drop(2).toInt()
            command.startsWith("FB") -> b.hz = command.drop(2).toInt()
            command.startsWith("MD0") -> a.mode = command.last()
            command.startsWith("CT0") -> a.tone = command.takeLast(1)
            command.startsWith("OS0") -> a.shift = command.takeLast(1)
            else -> {
                val menu = menus.keys.single { command.startsWith(it) }
                menus[menu] = command.removePrefix(menu)
            }
        }
    }
}

fun main() {
    val target = FieldRadioTarget(437_803_120, "FM", 145_989_000, "FM", 670, 20_000)
    val cat = SimulatedRadio()
    var clock = 0L
    val radio = Ft991aControl(cat) { clock }
    radio.tune(target) { true }
    check(cat.read("FA") == "437803120" && cat.read("FB") == "145989000")
    check(cat.read("FT") == "1" && "CN00000" in cat.writes && "CT02" in cat.writes)
    check(cat.writes.none { it.startsWith("TX") })
    val swaps = cat.writes.count { it == "SV" }

    val changed = target.copy(rxHz = 437_803_200, txHz = 145_989_100)
    radio.tune(changed) { true }
    check(cat.read("FA") == "437803200" && cat.read("FB") == "145989000")
    radio.tune(changed.copy(txHz = 145_988_900, dialMoved = true)) { true }
    check(cat.read("FB") == "145988900" && cat.writes.count { it == "SV" } == swaps)
    clock = 20_001
    radio.tune(changed) { true }
    check(cat.read("FB") == "145989100" && cat.writes.count { it == "SV" } == swaps)

    cat.ptt = "2"
    val beforeExternalPtt = cat.writes.toList()
    radio.tune(target.copy(dialMoved = true)) { true }
    check(cat.writes == beforeExternalPtt)
    cat.ptt = "0"

    val beforeVoice = cat.menus.toMap()
    radio.beginVoice { true }
    check(radio.keyed && cat.ptt == "1" && cat.menus["EX036"] == "01" && cat.menus["EX077"] == "1")
    val duringVoice = cat.writes.toList()
    radio.tune(target) { true }
    check(cat.writes == duringVoice)
    cat.ignoreRelease = true
    check(runCatching { radio.endVoice() }.isFailure)
    check(radio.keyAttempted && cat.menus["EX036"] == "01")
    cat.ignoreRelease = false
    radio.endPass()
    check(cat.ptt == "0" && cat.read("FT") == "0" && cat.menus == beforeVoice)

    val refused = SimulatedRadio().also { it.rejectSplit = true }
    val refusedRadio = Ft991aControl(refused) { clock }
    check(runCatching { refusedRadio.tune(target) { true } }.isFailure)
    check(runCatching { refusedRadio.beginVoice { true } }.isFailure)
    check(refused.writes.none { it.startsWith("TX") })

    radio.tune(target) { true }
    check(runCatching { radio.beginVoice { cat.menus["EX077"] != "1" } }.isFailure)
    check(cat.ptt == "0" && cat.menus == beforeVoice)
    radio.endPass()

    clock = 0
    val expired = FieldPttLease { clock }
    clock = 1_501
    expired.renew()
    check(!expired.active)
    val held = FieldPttLease { clock }
    for (index in 1..54) {
        clock += 1_000
        held.renew()
        check(held.active)
    }
    clock += 1_000
    check(!held.active && held.release() && !held.release())
    println("FT-991A simulated split, tone, PTT, release and watchdog checks passed.")
}
