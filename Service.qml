import QtQuick
import Quickshell
import Quickshell.Io
import "Model.js" as Model

// The one sampler behind every gauges bar item. A bar is built per monitor,
// so the readings live here, once, rather than in each widget.
//
// sample.sh streams raw counters every `interval` seconds; this turns them
// into the properties the widgets bind to and keeps a short history for the
// graphs. The heavier sources (the process list, filesystem sizes) only run
// while a panel that shows them is open.
Item {
  id: root

  // Injected by the shell for service plugins. Unused, but declared so the
  // assignment has somewhere to land.
  property var shell: null

  readonly property int interval: 2
  // Two minutes of history at the default interval.
  readonly property int historyLength: 60
  readonly property string pluginDir: String(Qt.resolvedUrl(".")).replace(/^file:\/\//, "").replace(/\/+$/, "")

  // False until the second frame, when rates first have something to compare.
  property bool ready: false
  property double uptime: 0

  // ---- cpu
  property string cpuModel: ""
  property real cpuUsage: 0
  property real cpuUser: 0
  property real cpuSystem: 0
  property var cpuCores: []
  property var cpuHistory: []
  property var cpuTemp: null
  property var load: ({ one: 0, five: 0, fifteen: 0, tasks: 0 })

  // ---- memory
  property var memory: Model.parseMeminfo([])
  property var memoryHistory: []

  // ---- gpu
  property var gpus: []
  // The card the bar item shows: the busiest one that reports its load.
  property var gpu: null
  property var gpuHistory: []
  // Whether any card reports its load; the bar hides the GPU item otherwise.
  // Held once true, so a card that goes quiet for a frame does not make the
  // item blink out; cleared when the set of cards changes.
  property bool gpuAvailable: false

  // ---- disks
  property var filesystems: []
  property var filesystem: null
  property real diskRead: 0
  property real diskWrite: 0
  property var diskReadHistory: []
  property var diskWriteHistory: []
  property var diskTemps: []

  // ---- network, bytes a second
  property bool netReady: false
  property real netDown: 0
  property real netUp: 0
  property var netDownHistory: []
  property var netUpHistory: []
  property var netInterfaces: []

  // The programs moving the most data, and whether a first reading is in.
  property var netPrograms: []
  property bool netProgramsReady: false
  // What the list is read with: "nethogs" where it is installed and allowed
  // to capture packets, which sees every program's traffic; otherwise "ss",
  // which sees only the TCP connections of the user's own programs. Empty
  // until the first panel opens and it is found out.
  property string netTool: ""
  // How many open network panels want that list.
  property int netWatchers: 0
  function watchNetPrograms(on) {
    netWatchers = Math.max(0, netWatchers + (on ? 1 : -1))
  }
  onNetWatchersChanged: {
    if (netWatchers > 0) {
      if (!addressProc.running) addressProc.running = true
      if (netTool !== "nethogs" && !nethogsProbe.running) nethogsProbe.running = true
      if (netTool === "ss" && !socketProc.running) socketProc.running = true
    } else {
      // Stale by the time anyone looks again.
      _previousSockets = null
      _nethogsLines = []
      netPrograms = []
      netProgramsReady = false
    }
  }
  property var _previousSockets: null

  // The addresses each interface holds, { name: { v4, v6 } }. Read while a
  // network panel is open.
  property var netAddresses: Object.create(null)
  property bool _addressesRead: false

  // ---- public address
  // The address the internet sees, and the country it is placed in. Finding
  // out means asking a server outside this machine, so nothing here runs
  // unless a bar item has "Show public address" turned on, and then only
  // while its network panel is open.
  property string publicAddress: ""
  property string publicCountry: ""
  // "" before any lookup, then "loading", "ok" or "failed".
  property string publicState: ""
  property int publicWatchers: 0
  function watchPublicAddress(on) {
    publicWatchers = Math.max(0, publicWatchers + (on ? 1 : -1))
  }
  onPublicWatchersChanged: refreshPublicAddress()
  // When the last lookup finished, and the local addresses at the time: an
  // answer is kept for ten minutes, a failure for half a minute, and neither
  // outlives a change of connection.
  property double _publicAt: 0
  property string _publicFor: ""
  function refreshPublicAddress() {
    if (publicWatchers === 0 || !_addressesRead || publicProc.running) return
    var sameConnection = _publicFor === JSON.stringify(netAddresses)
    var age = Date.now() - _publicAt
    if (sameConnection && publicState === "ok" && age < 600000) return
    if (sameConnection && publicState === "failed" && age < 30000) return
    if (!sameConnection || publicState !== "ok") {
      publicAddress = ""
      publicCountry = ""
      publicState = "loading"
    }
    publicProc.running = true
  }
  property double _previousSocketsAt: 0
  property var _nethogsLines: []

  function consumeNethogs(line) {
    if (line === "Refreshing:") { _nethogsLines = []; nethogsBatch.restart(); return }
    if (line.indexOf("\t") === -1) return
    _nethogsLines.push(line)
    nethogsBatch.restart()
  }

  // ---- processes, grouped by program
  property var topByCpu: []
  property var topByMemory: []

  // How many open panels want the process list. Counted rather than a flag
  // because the same panel can be open on more than one monitor's bar.
  // ---- who is using the disk and the graphics cards
  // Like the lists above, read only while a panel showing them is open.
  // Rows are { name, count, read, write } and { name, count, load }.
  property var diskProcesses: []
  property bool diskProcessesReady: false
  property int diskProcessWatchers: 0
  property var _previousDiskIo: null
  property double _previousDiskIoAt: 0
  function watchDiskProcesses(on) {
    diskProcessWatchers = Math.max(0, diskProcessWatchers + (on ? 1 : -1))
  }
  onDiskProcessWatchersChanged: {
    if (diskProcessWatchers > 0) {
      if (!diskIoProc.running) diskIoProc.running = true
    } else {
      _previousDiskIo = null
      diskProcesses = []
      diskProcessesReady = false
    }
  }

  property var gpuProcesses: []
  property bool gpuProcessesReady: false
  property int gpuProcessWatchers: 0
  property var _previousGpuClients: null
  property double _previousGpuClientsAt: 0
  property var _nvidiaProcesses: []
  property bool _hasNvidia: false
  function watchGpuProcesses(on) {
    gpuProcessWatchers = Math.max(0, gpuProcessWatchers + (on ? 1 : -1))
  }
  onGpuProcessWatchersChanged: {
    if (gpuProcessWatchers > 0) {
      if (root._hasNvidia && !nvidiaPmonProc.running) nvidiaPmonProc.running = true
      if (!gpuClientProc.running) gpuClientProc.running = true
    } else {
      _previousGpuClients = null
      _nvidiaProcesses = []
      gpuProcesses = []
      gpuProcessesReady = false
    }
  }

  property int processWatchers: 0
  function watchProcesses(on) {
    processWatchers = Math.max(0, processWatchers + (on ? 1 : -1))
  }
  onProcessWatchersChanged: {
    if (processWatchers > 0) {
      if (!topProc.running) topProc.running = true
    } else {
      topByCpu = []
      topByMemory = []
    }
  }

  function refreshFilesystems() {
    if (!dfProc.running) dfProc.running = true
  }

  // Drive temperatures are read on request only, never on the sampling
  // timer: each read sends the drive a command, and polling it made input
  // stutter on an Apple T2 laptop. The disk panel asks while it is open.
  function refreshDiskTemps() {
    if (!diskTempProc.running) diskTempProc.running = true
  }

  // ---------------------------------------------------------------- frames

  property var _lines: []
  property var _static: ({ cpuModel: "", blocks: [], gpuNames: Object.create(null) })
  property var _previousCpu: null
  property var _previousDisks: null
  property var _previousClients: null
  property var _previousNet: null
  property double _previousUptime: 0

  function consume(line) {
    if (line === "@@end") {
      var block = Model.parseBlock(_lines)
      _lines = []
      if (block.kind === "static") applyStatic(block)
      else if (block.kind === "frame") applyFrame(block)
      return
    }
    if (line === "@@static" || line.indexOf("@@frame") === 0) _lines = []
    // A frame is a few dozen lines; anything far past that is not ours.
    if (_lines.length < 4096) _lines.push(line)
  }

  function applyStatic(block) {
    _static = Model.parseStatic(block.sections)
    cpuModel = _static.cpuModel
    gpuAvailable = false
  }

  function applyFrame(block) {
    var sections = block.sections
    var seconds = block.uptime - _previousUptime

    var times = Model.parseCpuTimes(sections.stat || [])
    var usage = Model.cpuUsage(_previousCpu, times)
    _previousCpu = times
    if (usage.ready) {
      cpuUsage = usage.total
      cpuUser = usage.user
      cpuSystem = usage.system
      cpuCores = usage.cores
      cpuHistory = Model.pushHistory(cpuHistory, usage.total, historyLength)
    }
    load = Model.parseLoad(sections.loadavg || [])

    memory = Model.parseMeminfo(sections.meminfo || [])
    memoryHistory = Model.pushHistory(memoryHistory, memory.fraction, historyLength)

    var temps = Model.parseTemps(sections.temps || [])
    cpuTemp = temps.cpu

    var disks = Model.parseDiskstats(sections.diskstats || [], _static.blocks)
    if (_previousDisks && seconds > 0) {
      var rates = Model.diskRates(_previousDisks, disks, seconds)
      diskRead = rates.read
      diskWrite = rates.write
      diskReadHistory = Model.pushHistory(diskReadHistory, rates.read, historyLength)
      diskWriteHistory = Model.pushHistory(diskWriteHistory, rates.write, historyLength)
    }
    _previousDisks = disks

    _hasNvidia = sections.nvidia !== undefined
    var net = Model.parseNet(sections.net || [])
    var netRates = Model.netRates(_previousNet, net, seconds)
    netInterfaces = netRates.interfaces
    if (_previousNet && seconds > 0) {
      netDown = netRates.down
      netUp = netRates.up
      netDownHistory = Model.pushHistory(netDownHistory, netRates.down, historyLength)
      netUpHistory = Model.pushHistory(netUpHistory, netRates.up, historyLength)
      netReady = netRates.interfaces.length > 0
    }
    _previousNet = net

    var clients = Model.parseDrmClients(sections.drmclients || [])
    var clientLoad = Model.drmLoad(_previousClients, clients, seconds)
    _previousClients = clients
    gpus = Model.parseGpus(sections.gpus || [], _static.gpuNames, sections.nvidia || [], clientLoad)
    gpu = Model.primaryGpu(gpus)
    if (Model.gpuAvailable(gpus)) gpuAvailable = true
    gpuHistory = Model.pushHistory(gpuHistory, gpu ? gpu.busy : 0, historyLength)

    uptime = block.uptime
    _previousUptime = block.uptime
    if (usage.ready) ready = true
  }

  Process {
    id: sampler
    command: ["bash", root.pluginDir + "/sample.sh", String(root.interval)]
    running: true
    stdout: SplitParser {
      onRead: function(line) { root.consume(line) }
    }
    // The sampler has no reason to stop; if it does, start over from a clean
    // slate so the first rates are not measured across the gap.
    onExited: {
      root._lines = []
      root._previousCpu = null
      root._previousDisks = null
      root._previousClients = null
      root._previousNet = null
      restart.start()
    }
  }

  Timer {
    id: restart
    interval: 5000
    onTriggered: sampler.running = true
  }

  // Filesystem sizes move slowly: read them now and then, and whenever a
  // disk panel opens.
  Process {
    id: dfProc
    command: ["df", "-P", "-B1", "-T"]
    environment: ({ LC_ALL: "C" })
    running: true
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.filesystems = Model.parseDf(text)
        root.filesystem = Model.primaryFilesystem(root.filesystems)
      }
    }
  }

  Timer {
    interval: 30000
    running: true
    repeat: true
    onTriggered: root.refreshFilesystems()
  }

  Process {
    id: diskTempProc
    command: ["bash", root.pluginDir + "/sample.sh", "--disk-temps"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.diskTemps = Model.parseTemps(text.split("\n")).disks
    }
  }

  // Which addresses the interfaces hold. Only while a network panel is open.
  Process {
    id: addressProc
    command: ["ip", "-j", "addr"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.netAddresses = Model.parseAddresses(text)
        root._addressesRead = true
        root.refreshPublicAddress()
      }
    }
  }

  Timer {
    interval: 10000
    running: root.netWatchers > 0
    repeat: true
    onTriggered: if (!addressProc.running) addressProc.running = true
  }

  // The one request this plugin makes outside the machine, and only when
  // asked to: see publicAddress above. One reply carries both the address
  // and the country. A real reply is a few hundred bytes; curl gives up on
  // one over 4 KiB, and head makes sure no more than that is ever read in
  // here, whatever the server sends and however it sends it.
  Process {
    id: publicProc
    command: ["sh", "-c", "curl -fsS --max-time 5 --max-filesize 4096 --proto =https https://1.1.1.1/cdn-cgi/trace | head -c 4096"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var found = Model.parseTrace(text)
        root.publicAddress = found.address
        root.publicCountry = found.address !== "" ? found.country : ""
        root.publicState = found.address !== "" ? "ok" : "failed"
        root._publicAt = Date.now()
        root._publicFor = JSON.stringify(root.netAddresses)
      }
    }
  }

  // Whether nethogs can be used: one refresh of it, which fails at once if
  // it is missing or lacks the capabilities to capture.
  Process {
    id: nethogsProbe
    command: ["sh", "-c", "exec nethogs -t -c 1 -d 1 >/dev/null 2>&1"]
    onExited: function(exitCode) {
      if (exitCode === 0) {
        root.netTool = "nethogs"
        root._previousSockets = null
      } else {
        root.netTool = "ss"
        if (root.netWatchers > 0 && !socketProc.running) socketProc.running = true
      }
    }
  }

  // Which programs own the traffic. Only while a network panel is open.
  Process {
    id: nethogsProc
    command: ["nethogs", "-t", "-C", "-d", "2"]
    environment: ({ LC_ALL: "C" })
    running: root.netWatchers > 0 && root.netTool === "nethogs"
    stdout: SplitParser {
      onRead: function(line) { root.consumeNethogs(line) }
    }
    onExited: {
      if (root.netWatchers > 0 && root.netTool === "nethogs") {
        root.netTool = "ss"
        root._nethogsLines = []
        if (!socketProc.running) socketProc.running = true
      }
    }
  }

  // A refresh is a burst of lines with no end marker; it is complete when
  // the lines stop.
  Timer {
    id: nethogsBatch
    interval: 150
    onTriggered: {
      if (root.netWatchers === 0) return
      root.netPrograms = Model.parseNethogs(root._nethogsLines, 6)
      root.netProgramsReady = true
    }
  }

  Process {
    id: socketProc
    command: ["ss", "-tinpHO"]
    environment: ({ LC_ALL: "C" })
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.netWatchers === 0) return
        var now = Date.now()
        var sockets = Model.parseSockets(text)
        if (root._previousSockets) {
          root.netPrograms = Model.socketRates(root._previousSockets, sockets, (now - root._previousSocketsAt) / 1000, 6)
          root.netProgramsReady = true
        }
        root._previousSockets = sockets
        root._previousSocketsAt = now
      }
    }
  }

  Timer {
    interval: 2000
    running: root.netWatchers > 0 && root.netTool === "ss"
    repeat: true
    onTriggered: if (!socketProc.running) socketProc.running = true
  }

  Process {
    id: diskIoProc
    command: ["bash", root.pluginDir + "/processes.sh", "--disk"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.diskProcessWatchers === 0) return
        var now = Date.now()
        var io = Model.parseDiskIo(text)
        if (root._previousDiskIo) {
          root.diskProcesses = Model.diskIoRates(root._previousDiskIo, io, (now - root._previousDiskIoAt) / 1000, 5)
          root.diskProcessesReady = true
        }
        root._previousDiskIo = io
        root._previousDiskIoAt = now
      }
    }
  }

  Timer {
    interval: 2000
    running: root.diskProcessWatchers > 0
    repeat: true
    onTriggered: if (!diskIoProc.running) diskIoProc.running = true
  }

  Process {
    id: gpuClientProc
    command: ["bash", root.pluginDir + "/processes.sh", "--gpu"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.gpuProcessWatchers === 0) return
        var now = Date.now()
        var clients = Model.parseDrmClients(text.split("\n"))
        if (root._previousGpuClients) {
          root.gpuProcesses = Model.drmProcesses(root._previousGpuClients, clients,
            (now - root._previousGpuClientsAt) / 1000, 5, root._nvidiaProcesses)
          root.gpuProcessesReady = true
        }
        root._previousGpuClients = clients
        root._previousGpuClientsAt = now
      }
    }
  }

  // NVIDIA's driver keeps its own count of who is using the card.
  Process {
    id: nvidiaPmonProc
    command: ["nvidia-smi", "pmon", "-c", "1", "-s", "u"]
    environment: ({ LC_ALL: "C" })
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.gpuProcessWatchers === 0) return
        root._nvidiaProcesses = Model.parseNvidiaPmon(text)
      }
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) root._nvidiaProcesses = []
    }
  }

  Timer {
    interval: 2000
    running: root.gpuProcessWatchers > 0
    repeat: true
    onTriggered: {
      if (root._hasNvidia && !nvidiaPmonProc.running) nvidiaPmonProc.running = true
      if (!gpuClientProc.running) gpuClientProc.running = true
    }
  }

  // top's first frame measures since boot, so each run takes two a second
  // apart and the second is the one that is read.
  Process {
    id: topProc
    command: ["top", "-b", "-n", "2", "-d", "1", "-w", "200"]
    environment: ({ LC_ALL: "C" })
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.processWatchers === 0) return
        var rows = Model.parseTop(text)
        root.topByCpu = Model.topProcesses(rows, "cpu", 5)
        root.topByMemory = Model.topProcesses(rows, "memory", 5)
      }
    }
  }

  Timer {
    interval: 3000
    running: root.processWatchers > 0
    repeat: true
    onTriggered: if (!topProc.running) topProc.running = true
  }
}
