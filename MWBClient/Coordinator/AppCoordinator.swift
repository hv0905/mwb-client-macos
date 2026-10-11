import AppKit
import Foundation
import Observation
import os.log

// MARK: - AppCoordinator

@MainActor
@Observable
final class AppCoordinator {

    // MARK: - Published State (observed by SwiftUI views)

    /// Current connection state to the Windows machine.
    private(set) var connectionState: ConnectionState = .disconnected

    /// Name of the connected Windows machine (received via heartbeatEx).
    private(set) var windowsMachineName: String = ""

    /// Local machine name shown to the remote machine.
    var localMachineName: String {
        settings.machineName
    }

    /// Whether input forwarding (cursor crossing) is enabled.
    private(set) var isSharingEnabled: Bool = false

    /// Whether the Accessibility permission has been granted.
    var accessibilityGranted: Bool {
        InputCapture.hasAccessibilityPermission()
    }

    /// Human-readable error message for the current failure state, if any.
    /// Observed by UI to display error banners. Set to nil on successful connection.
    private(set) var errorMessage: String?

    var canConnect: Bool {
        !settings.windowsIP.isEmpty && !settings.securityKey.isEmpty
    }

    // MARK: - Subsystem References

    private let settings: SettingsStore
    private let ports: (input: UInt16, listener: UInt16, clipboard: UInt16)
    private let pasteboardName: NSPasteboard.Name
    private let capturesInput: Bool

    private var networkManager: NetworkManager?
    private var serverListener: ServerListener?
    private var heartbeatService: HeartbeatService?
    private(set) var clipboardManager: ClipboardManager?
    private(set) var clipboardChannel: ClipboardChannel?

    private let inputCapture = InputCapture()
    private let inputInjection = InputInjection()
    private let edgeDetector = EdgeDetector()

    // MARK: - Crossing State

    /// Whether the cursor is currently on the remote machine.
    private var isCrossingActive = false

    /// The machine ID assigned by the Windows machine during handshake.
    private var localMachineID: MachineID = .none

    // MARK: - Reconnection Tracking

    private let lifecycle = SubsystemLifecycle()
    private var sessionGeneration: UInt64 = 0
    private var serviceGeneration: UInt64 = 0
    private var isDisconnecting = false
    private var resumeAfterSleep = false
    private var sleepCleanupTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?

    // MARK: - State Observation

    private var statePollTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?

    // MARK: - Init

    init(
        settings: SettingsStore,
        ports: (input: UInt16, listener: UInt16, clipboard: UInt16) =
            (MWBConstants.inputPort, MWBConstants.inputPort, MWBConstants.clipboardPort),
        pasteboardName: NSPasteboard.Name = .general,
        capturesInput: Bool = true
    ) {
        self.settings = settings
        self.ports = ports
        self.pasteboardName = pasteboardName
        self.capturesInput = capturesInput
        MachinePool.shared.syncWithSettings(
            matrixString: settings.machineMatrixString,
            oneRow: settings.matrixOneRow,
            circle: settings.matrixCircle
        )
        wireEdgeDetector()
        wireInputCapture()
        setupDragDrop()
    }

    private func setupDragDrop() {
        DragDropManager.shared.setDragDetectedCallback { [weak self] path in
            Task { @MainActor [weak self] in
                self?.handleLocalDragDetected(path: path)
            }
        }

        DragDropManager.shared.setDropRequestedCallback { [weak self] postAction in
            Task { @MainActor [weak self] in
                self?.pullRemoteClipboard(postAction: postAction)
            }
        }
    }

    /// A Mac-local drag was captured while crossing to the remote machine:
    /// stage the file on the clipboard channel and announce it
    /// (ClipboardDragDrop 70 broadcast + ClipboardDragDropOperation 75 to the
    /// drop machine).
    private func handleLocalDragDetected(path: String) {
        guard let channel = clipboardChannel else { return }

        Task {
            await channel.setPendingDragFile(path)
        }

        sendClipboardDragDrop()
    }

    /// Pulls the remote machine's large clipboard data over the channel.
    private func pullRemoteClipboard(postAction: ClipboardPostAction) {
        guard let channel = clipboardChannel else { return }
        Task {
            await channel.pull(postAction: postAction)
        }
    }

    // MARK: - Connect / Disconnect

    func connect() {
        guard connectionState == .disconnected, !isDisconnecting else { return }

        sessionGeneration &+= 1
        let epoch = sessionGeneration
        let logIP = settings.windowsIP
        mwbInfo(MWBLog.coordinator, "Connecting to Windows machine at \(logIP):\(MWBConstants.inputPort)")

        let host = settings.windowsIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let securityKey = settings.securityKey
        let machineID = MachineID(rawValue: settings.machineID)
        let port = ports.input
        let machineName = settings.machineName
        let screenSize = ScreenInfo.mainScreenSizeUInt16
        // One dedup window across both receive paths: Windows sends every
        // packet over all sockets to this machine (Common.SkSend), so the
        // same packet ID can arrive via NetworkManager and ServerListener.
        let dedupStore = SharedPackageDeduplicator()

        // --- Create subsystems ---

        let nm = NetworkManager(
            host: host,
            port: port,
            securityKey: securityKey,
            machineID: machineID,
            machineName: machineName,
            screenWidth: screenSize.width,
            screenHeight: screenSize.height,
            dedup: dedupStore
        )

        let cm = ClipboardManager(
            machineID: machineID,
            machineName: machineName,
            syncText: settings.syncText,
            syncImages: settings.syncImages,
            syncFiles: settings.syncFiles,
            pasteboardName: pasteboardName
        )

        let channel = ClipboardChannel(
            securityKey: securityKey,
            machineID: machineID,
            machineName: machineName,
            port: ports.clipboard
        )

        let sl = ServerListener(
            port: ports.listener,
            securityKey: securityKey,
            machineID: machineID,
            machineName: machineName,
            screenWidth: screenSize.width,
            screenHeight: screenSize.height,
            settings: settings,
            dedup: dedupStore
        )

        networkManager = nm
        clipboardManager = cm
        clipboardChannel = channel
        serverListener = sl

        // --- Edge detector configuration ---
        edgeDetector.crossingEdge = settings.crossingEdge

        // --- Start input capture ---
        let captureStarted = capturesInput && inputCapture.start()

        // --- Wire callbacks and start subsystems on actor contexts ---
        connectTask = Task { [weak self, nm, cm, channel, sl] in
            guard let self, self.isCurrentSession(nm, generation: epoch) else { return }
            await cm.setSendPacketCallback { [weak nm] packet in
                await nm?.sendPacket(packet)
            }
            await cm.setClipboardChannel(channel)
            await channel.setCallbacks(
                onReceivedText: { [weak cm] decoded in
                    await cm?.handleChannelText(decoded)
                },
                onReceivedImage: { [weak cm] imageData in
                    await cm?.handleChannelImage(imageData)
                },
                onReceivedFile: { [weak self, weak cm, weak nm] url, postAction in
                    guard let cm, let nm else { return }
                    await self?.handleChannelFile(url: url, postAction: postAction, manager: cm, network: nm, generation: epoch)
                },
                onConnectionAccepted: { [weak self, weak nm] in
                    await MainActor.run {
                        guard let self, let nm, self.isCurrentSession(nm, generation: epoch) else { return }
                        DragDropManager.shared.resetForChannelAccept()
                    }
                }
            )

            // Wire NetworkManager callbacks
            await nm.setCallbacks(
                onMouse: { [weak self] mouseData in
                    Task { @MainActor [weak self] in
                        self?.handleRemoteMouse(mouseData)
                    }
                },
                onKeyboard: { [weak self] keyData in
                    Task { @MainActor [weak self] in
                        self?.handleRemoteKeyboard(keyData)
                    }
                },
                onClipboard: { [weak cm] packet in
                    await cm?.handleIncomingPacket(packet)
                },
                onNextMachine: { [weak self] machineID, x, y in
                    Task { @MainActor [weak self] in
                        self?.handleNextMachine(machineID: machineID, x: x, y: y)
                    }
                },
                onMatrixUpdate: { [weak self] matrix, oneRow, circle in
                    Task { @MainActor [weak self] in
                        self?.handleMatrixUpdate(matrix: matrix, oneRow: oneRow, circle: circle)
                    }
                },
                onMachineEvent: { [weak self] packet in
                    Task { @MainActor [weak self] in
                        self?.handleMachineEvent(packet)
                    }
                }
            )

            // Wire ServerListener callbacks
            await sl.setCallbacks(
                onMouse: { [weak self] mouseData in
                    Task { @MainActor [weak self] in
                        self?.handleRemoteMouse(mouseData)
                    }
                },
                onKeyboard: { [weak self] keyData in
                    Task { @MainActor [weak self] in
                        self?.handleRemoteKeyboard(keyData)
                    }
                },
                onClipboard: { [weak cm] packet in
                    await cm?.handleIncomingPacket(packet)
                },
                onMachineEvent: { [weak self] packet in
                    Task { @MainActor [weak self] in
                        self?.handleMachineEvent(packet)
                    }
                }
            )

            guard self.isCurrentSession(nm, generation: epoch), !Task.isCancelled else { return }
            await nm.connect()
        }

        // Start observing state changes via AsyncStream
        startObservingState(nm: nm, generation: epoch)

        connectionState = .connecting
        isSharingEnabled = captureStarted

        if capturesInput && !captureStarted {
            mwbWarning(MWBLog.coordinator, "Input capture not started (accessibility permission may be missing)")
        }
    }

    /// Gracefully disconnects from the remote machine, sending a ByeBye signal.
    func disconnect() async {
        resumeAfterSleep = false
        wakeTask?.cancel()
        wakeTask = nil
        await tearDownConnection(sendByeBye: true)
    }

    private func tearDownConnection(sendByeBye: Bool) async {
        guard !isDisconnecting else { return }
        isDisconnecting = true
        sessionGeneration &+= 1
        serviceGeneration &+= 1
        statePollTask?.cancel()
        statePollTask = nil
        connectTask?.cancel()
        connectTask = nil
        let nm = networkManager
        let sl = serverListener
        let cm = clipboardManager
        let channel = clipboardChannel
        let hb = heartbeatService

        mwbInfo(MWBLog.coordinator, "Disconnecting and closing clipboard transfers")
        // Interrupt a startup that may be awaiting listener readiness. Final
        // cleanup is still queued after that invalidated startup completes.
        await cm?.stop()
        await channel?.stop()
        await lifecycle.enqueue {
            await cm?.stop()
            await channel?.stop()
            await hb?.stop()
            if sendByeBye {
                await nm?.sendByeBye()
                await sl?.sendByeBye()
            }
            await nm?.disconnect()
            await sl?.stop()
        }.value

        errorMessage = nil
        networkManager = nil
        serverListener = nil
        heartbeatService = nil
        clipboardManager = nil
        clipboardChannel = nil
        inputCapture.stop()
        inputCapture.crossingActive = false
        edgeDetector.reset()
        inputInjection.reset()
        isCrossingActive = false
        isSharingEnabled = false
        connectionState = .disconnected
        windowsMachineName = ""
        isDisconnecting = false
    }

    /// Performs a graceful shutdown, sending a ByeBye packet before disconnecting.
    func quit() async {
        mwbInfo(MWBLog.coordinator, "Graceful quit requested")
        
        // 1. Perform full graceful disconnect
        await disconnect()
        
        // 2. Give a tiny moment for packets to flush then exit
        try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
        NSApp.terminate(nil)
    }

    // MARK: - Settings Observation

    /// Call when clipboard sync settings change.
    func clipboardSettingsDidChange() {
        Task {
            await clipboardManager?.updateSyncSettings(
                syncText: settings.syncText,
                syncImages: settings.syncImages,
                syncFiles: settings.syncFiles
            )
        }
    }

    /// Call when the matrix layout changes to update the crossing edge.
    func updateCrossingEdgeFromMatrix() {
        let parts = settings.machineMatrixString.split(separator: ",", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
        
        let localName = localMachineName
        let remoteName = windowsMachineName
        
        mwbInfo(MWBLog.coordinator, "Updating crossing edge. Local: '\(localName)', Remote: '\(remoteName)', Matrix: \(parts)")
        
        guard !localName.isEmpty && !remoteName.isEmpty else { 
            mwbWarning(MWBLog.coordinator, "Cannot update crossing edge: local or remote name is empty")
            return 
        }
        guard let localIdx = parts.firstIndex(of: localName),
              let remoteIdx = parts.firstIndex(of: remoteName) else {
            mwbWarning(MWBLog.coordinator, "Cannot update crossing edge: local or remote name not found in matrix")
            return
        }
        
        let oneRow = settings.matrixOneRow
        let isCircle = settings.matrixCircle
        
        if oneRow {
            // 1x4 layout
            if remoteIdx > localIdx {
                edgeDetector.crossingEdge = .right
            } else if remoteIdx < localIdx {
                edgeDetector.crossingEdge = .left
            }
            
            // Handle wrap-around
            if isCircle {
                if localIdx == 0 && remoteIdx == 3 {
                    edgeDetector.crossingEdge = .left
                } else if localIdx == 3 && remoteIdx == 0 {
                    edgeDetector.crossingEdge = .right
                }
            }
        } else {
            // 2x2 layout
            let localRow = localIdx / 2
            let localCol = localIdx % 2
            let remoteRow = remoteIdx / 2
            let remoteCol = remoteIdx % 2
            
            if localRow == remoteRow {
                edgeDetector.crossingEdge = remoteCol > localCol ? .right : .left
            } else if localCol == remoteCol {
                edgeDetector.crossingEdge = remoteRow > localRow ? .bottom : .top
            }
            
            // 2x2 doesn't technically wrap the same way in Mouse Without Borders, 
            // but we can just leave it as adjacent only.
        }
    }

    // MARK: - Subsystem Lifecycle

    private func isCurrentSession(_ nm: NetworkManager, generation epoch: UInt64) -> Bool {
        networkManager === nm && sessionGeneration == epoch && !isDisconnecting && !Task.isCancelled
    }

    private func connectionIsCurrent(_ nm: NetworkManager, generation epoch: UInt64, service: UInt64) async -> Bool {
        let state = await nm.state
        return state == .connected && serviceGeneration == service && isCurrentSession(nm, generation: epoch)
    }

    private func startSubsystems(nm: NetworkManager, generation epoch: UInt64, service: UInt64) async {
        guard await connectionIsCurrent(nm, generation: epoch, service: service),
              let cm = clipboardManager, let channel = clipboardChannel, let sl = serverListener else { return }
        let machineID = await nm.machineID
        let connectedName = await nm.connectedMachineName
        let magicHash = await nm.magicHash
        guard await connectionIsCurrent(nm, generation: epoch, service: service), machineID != .none else { return }
        localMachineID = machineID
        windowsMachineName = connectedName
        updateCrossingEdgeFromMatrix()
        await cm.updateIdentity(machineID: machineID, machineName: settings.machineName)
        await channel.updateIdentity(machineID: machineID, machineName: settings.machineName)
        await channel.updateRemote(host: settings.windowsIP, name: connectedName)
        guard await connectionIsCurrent(nm, generation: epoch, service: service) else { return }

        let hb = HeartbeatService(
            machineName: settings.machineName,
            screenWidth: ScreenInfo.mainScreenSizeUInt16.width,
            screenHeight: ScreenInfo.mainScreenSizeUInt16.height,
            magicHash: magicHash, machineID: machineID, generatedKey: false, settings: settings)
        await hb.bind(networkManager: nm)
        guard await connectionIsCurrent(nm, generation: epoch, service: service) else { return }
        heartbeatService = hb
        await hb.start()
        guard await connectionIsCurrent(nm, generation: epoch, service: service) else { return }
        // Inline clipboard and input reception do not wait for the
        // independent clipboard listener to bind or recover.
        async let clipboardStartup: Void = channel.start()
        await cm.start()
        guard await connectionIsCurrent(nm, generation: epoch, service: service) else { return }
        await sl.start()
        await clipboardStartup
        guard await connectionIsCurrent(nm, generation: epoch, service: service) else { return }
        errorMessage = nil
        mwbInfo(MWBLog.coordinator, "Services started after connection to \(connectedName)")
    }

    private func stopSubsystems() async {
        let hb = heartbeatService
        let cm = clipboardManager
        let channel = clipboardChannel
        let sl = serverListener
        mwbInfo(MWBLog.coordinator, "Stopping services before reconnection")
        await cm?.stop()
        await channel?.stop()
        await hb?.stop()
        await sl?.stop()
    }

    // MARK: - State Observation

    private func startObservingState(nm: NetworkManager, generation epoch: UInt64) {
        statePollTask?.cancel()
        statePollTask = Task { [weak self] in
            for await state in await nm.stateStream {
                guard let self, self.isCurrentSession(nm, generation: epoch) else { break }
                let name = await nm.connectedMachineName
                let reason = await nm.failureReason
                guard self.isCurrentSession(nm, generation: epoch) else { break }
                self.connectionState = state
                if !name.isEmpty { self.windowsMachineName = name }
                if self.isCrossingActive && (state == .reconnecting || state == .disconnected) {
                    self.isCrossingActive = false
                    self.inputCapture.crossingActive = false
                    self.edgeDetector.reset()
                    self.inputInjection.reset()
                }
                if state == .reconnecting || state == .disconnected {
                    self.serviceGeneration &+= 1
                    self.errorMessage = self.describeFailureReason(reason)
                    let cm = self.clipboardManager
                    let channel = self.clipboardChannel
                    await cm?.stop()
                    await channel?.stop()
                    guard self.isCurrentSession(nm, generation: epoch) else { break }
                    self.lifecycle.enqueue { [weak self] in
                        guard let self, self.isCurrentSession(nm, generation: epoch) else { return }
                        await self.stopSubsystems()
                    }
                } else if state == .connected {
                    self.serviceGeneration &+= 1
                    let service = self.serviceGeneration
                    self.lifecycle.enqueue { [weak self] in
                        await self?.startSubsystems(nm: nm, generation: epoch, service: service)
                    }
                }
            }
        }
    }

    // MARK: - Error Messages

    /// Returns a user-facing error message for the given connection failure reason.
    private func describeFailureReason(_ reason: ConnectionFailureReason) -> String? {
        switch reason {
        case .none:
            return nil
        case .connectionRefused:
            return "Connection refused. Check that the Windows machine is running Mouse Without Borders and the IP/port are correct."
        case .timeout:
            return "Connection timed out. Check your network connection and that the Windows machine is reachable."
        case .handshakeFailed:
            return "Handshake failed. Verify that the security key matches on both machines."
        case .hostUnreachable:
            return "Host unreachable. Check that the IP address is correct and the Windows machine is on the same network."
        case .cancelled:
            return nil
        case .unknown(let message):
            return "Connection error: \(message)"
        }
    }

    // MARK: - Event Wiring: Input Capture -> Edge Detection -> Forwarding

    private func wireInputCapture() {
        // Handle accessibility permission revocation
        inputCapture.onPermissionRevoked = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                mwbError(MWBLog.coordinator, "Accessibility permission revoked mid-session")
                self.errorMessage = "Accessibility permission was revoked. Input capture has been stopped. Please re-grant permission in System Settings."
                self.isSharingEnabled = false
            }
        }

        // Forward mouse events when crossing is active
        inputCapture.onMouseEvent = { [weak self] mouseData in
            Task { @MainActor [weak self] in
                guard let self else { return }
                
                // Track mouse button for drag & drop
                if mouseData.dwFlags == WMMouseMessage.lButtonDown.rawValue {
                    DragDropManager.shared.handleLocalMouseButton(down: true)
                } else if mouseData.dwFlags == WMMouseMessage.lButtonUp.rawValue {
                    DragDropManager.shared.handleLocalMouseButton(down: false)
                }
                
                await self.heartbeatService?.updateActivity()
                guard self.isCrossingActive else { return }
                await self.forwardMouseToRemote(mouseData)
            }
        }

        // Forward keyboard events when crossing is active
        inputCapture.onKeyboardEvent = { [weak self] keyData in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.heartbeatService?.updateActivity()
                guard self.isCrossingActive else { return }
                await self.forwardKeyboardToRemote(keyData)
            }
        }

        // Feed mouse position to edge detector
        inputCapture.onMousePosition = { [weak self] vx, vy, screenPoint in
            Task { @MainActor [weak self] in
                self?.edgeDetector.updateCursorPosition(vx: vx, vy: vy, screenPoint: screenPoint)
            }
        }

        // Handle virtual bounds exceeded (cross back to Mac)
        inputCapture.onVirtualBoundsExceeded = { [weak self] vx, vy in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isCrossingActive {
                    mwbInfo(MWBLog.coordinator, "Virtual bounds exceeded: (\(vx), \(vy)). Ending crossing.")
                    self.endCrossing()
                }
            }
        }
    }

    private func wireEdgeDetector() {
        edgeDetector.crossingStart = { [weak self] info in
            Task { @MainActor [weak self] in
                self?.handleCrossingStart(info)
            }
        }
    }

    // MARK: - Crossing Handlers

    private func handleCrossingStart(_ info: CrossingStartInfo) {
        guard !isCrossingActive else { return }

        mwbInfo(MWBLog.coordinator, "Crossing started at \(info.edge.rawValue) edge")
        isCrossingActive = true
        inputCapture.crossingActive = true
        inputInjection.reset()

        let landing = remoteLandingPosition(for: info.edge, virtualX: info.virtualPosition.x, virtualY: info.virtualPosition.y)
        inputCapture.setVirtualPosition(x: landing.x, y: landing.y, crossingEdge: info.edge)

        // Send NextMachine packet so Windows knows to hand off control.
        // The coordinates represent where the cursor should appear on the remote.
        sendNextMachine(
            targetMachineID: MWBConstants.broadcastDestination,
            x: landing.x,
            y: landing.y
        )

        // Tell the remote machine it gained control so it pulls our large
        // clipboard data if we announced any (reference PrepareToSwitchToMachine).
        sendMachineSwitched()

        // With the mouse held down, a Mac-local drag may be in progress:
        // capture it before the cursor leaves this screen.
        DragDropManager.shared.beginLocalDragCheck()
    }

    /// Computes the cursor position (in MWB virtual coords 0-65535) on the remote
    /// machine where the cursor should appear after crossing the given edge.
    ///
    /// Matches the PowerToys logic in MachineStuff.MoveRight/MoveLeft/MoveUp/MoveDown:
    /// - Crossing RIGHT edge → cursor lands at LEFT edge of remote (x = JUMP_PIXELS ≈ 2 physical pixels)
    /// - Crossing LEFT edge  → cursor lands at RIGHT edge of remote (x = max - JUMP_PIXELS)
    /// - Crossing BOTTOM edge → cursor lands at TOP edge of remote (y = JUMP_PIXELS)
    /// - Crossing TOP edge    → cursor lands at BOTTOM edge of remote (y = max - JUMP_PIXELS)
    private func remoteLandingPosition(for edge: CrossingEdge, virtualX: Int32, virtualY: Int32) -> (x: Int32, y: Int32) {
        let max = Int32(MWBConstants.virtualDesktopMax)
        
        // Convert 2 physical pixels (JUMP_PIXELS in Windows) to virtual units (0-65535).
        // Use local main screen bounds as an approximation for the remote screen size.
        let bounds = NSScreen.fullDesktopBounds
        let jumpX: Int32 = Int32((2.0 / bounds.width) * CGFloat(max))
        let jumpY: Int32 = Int32((2.0 / bounds.height) * CGFloat(max))
        
        // Ensure jump isn't too small
        let safeJumpX = Swift.max(2, jumpX)
        let safeJumpY = Swift.max(2, jumpY)

        let cx = Swift.max(0, Swift.min(max, virtualX))
        let cy = Swift.max(0, Swift.min(max, virtualY))

        switch edge {
        case .right:
            return (safeJumpX, cy)
        case .left:
            return (max - safeJumpX, cy)
        case .bottom:
            return (cx, safeJumpY)
        case .top:
            return (cx, max - safeJumpY)
        }
    }

    /// Windows detected cursor reaching its edge toward the Mac — accept control.
    private func handleNextMachine(machineID: MachineID, x: Int32, y: Int32) {
        guard connectionState == .connected else { return }

        if isCrossingActive {
            // If we were already crossing (Mac controlling Windows), and we get a NextMachine,
            // it means Windows is giving control back to us.
            mwbInfo(MWBLog.coordinator, "Received NextMachine while crossing, ending crossing to accept control back")
            endCrossing()
            return
        }

        mwbInfo(MWBLog.coordinator, "Received NextMachine from machine \(machineID) at (\(x), \(y))")
        isCrossingActive = true
        inputCapture.crossingActive = true
        inputInjection.reset()

        // Warp cursor to the requested position (virtual coords -> screen coords)
        let screenPoint = virtualToScreen(x: x, y: y)
        CGWarpMouseCursorPosition(screenPoint)
        
        // Ask source machine if they are dragging anything
        sendExplorerDragDrop(targetMachineID: machineID)
    }

    // MARK: - Remote Input Handling

    private func handleRemoteMouse(_ data: MouseData) {
        guard connectionState == .connected else { return }

        // Track the injected mouse button for drag & drop.
        if data.dwFlags == WMMouseMessage.lButtonDown.rawValue {
            DragDropManager.shared.handleRemoteMouseButton(down: true)
        } else if data.dwFlags == WMMouseMessage.lButtonUp.rawValue {
            DragDropManager.shared.handleRemoteMouseButton(down: false)
        }

        // First mouse event from Windows means cursor is returning
        if isCrossingActive {
            endCrossing()
        }

        inputInjection.injectMouse(data)
    }

    private func handleRemoteKeyboard(_ data: KeyboardData) {
        guard connectionState == .connected else { return }
        inputInjection.injectKeyboard(data, swapOptionCommand: settings.swapOptionCommand)
    }

    // MARK: - Machine Events (switching, drag & drop choreography)

    /// Routes machine-level packets (50/70/71/72/75/77) from either socket.
    /// Handlers are idempotent, so duplicate delivery over both sockets is
    /// harmless.
    private func handleMachineEvent(_ packet: MWBPacket) {
        guard let type = packet.packageType else { return }

        switch type {
        case .hideMouse:
            // We lost control: release everything the remote held down.
            inputInjection.releaseAllKeys()
            inputInjection.releaseAllMouseButtons()

        case .machineSwitched:
            // We gained control: pull the remote's large clipboard data if it
            // announced any recently.
            guard packet.des == localMachineID else { return }
            pullIfFreshBeat()

        case .explorerDragDrop:
            // The machine being entered asks whether we are dragging a file.
            DragDropManager.shared.handleExplorerDragDropRequest(from: packet.src)

        case .clipboardDragDrop:
            // The drag source announces it has a file ready.
            DragDropManager.shared.handleDragAnnounced(from: packet.src)

        case .clipboardDragDropOperation:
            // We are the drop target of an in-progress remote drag.
            guard packet.des == localMachineID else { return }
            DragDropManager.shared.handleDropBegin()

        case .clipboardDragDropEnd:
            DragDropManager.shared.handleDragDropEnd()

        default:
            break
        }
    }

    /// A file received over the clipboard channel: put it on the pasteboard
    /// and, for desktop drops, reveal it in Finder.
    private func handleChannelFile(
        url: URL, postAction: ClipboardPostAction, manager: ClipboardManager,
        network: NetworkManager, generation epoch: UInt64
    ) async {
        guard isCurrentSession(network, generation: epoch) else { return }
        await manager.writeFileToPasteboard(url)
        guard isCurrentSession(network, generation: epoch) else { return }
        if postAction == .desktop {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Pulls the remote's large clipboard data when a fresh beat was recorded.
    private func pullIfFreshBeat() {
        guard let cm = clipboardManager, let channel = clipboardChannel else { return }
        Task {
            if await cm.consumeFreshBeat() {
                await channel.pull(postAction: .other)
            }
        }
    }

    // MARK: - Sleep / Wake

    func handleSleep() {
        // Record intent synchronously in the OS notification callback; the
        // machine can suspend before an unstructured cleanup task starts.
        guard sleepCleanupTask == nil else { return }
        resumeAfterSleep = networkManager != nil && connectionState != .disconnected && !isDisconnecting
        wakeTask?.cancel()
        wakeTask = nil
        mwbInfo(MWBLog.coordinator, "OS Sleep detected, tearing down sockets")
        sleepCleanupTask = Task { [weak self] in
            // Sleeping sockets must be closed without waiting to deliver ByeBye.
            await self?.tearDownConnection(sendByeBye: false)
            self?.sleepCleanupTask = nil
        }
    }

    func handleWake() {
        guard wakeTask == nil else { return }
        let cleanup = sleepCleanupTask
        mwbInfo(MWBLog.coordinator, "OS Wake detected, waiting for socket cleanup")
        wakeTask = Task { [weak self] in
            await cleanup?.value
            guard let self, !Task.isCancelled else { return }
            self.sleepCleanupTask = nil
            self.wakeTask = nil
            guard self.resumeAfterSleep else { return }
            self.resumeAfterSleep = false
            self.connect()
        }
    }

    // MARK: - Forwarding to Remote

    private func forwardMouseToRemote(_ data: MouseData) async {
        guard let nm = networkManager else { return }

        var packet = MWBPacket()
        packet.type = PackageType.mouse.rawValue
        packet.src = localMachineID
        packet.des = MWBConstants.broadcastDestination
        data.write(to: &packet)

        await nm.sendPacket(packet)
    }

    private func forwardKeyboardToRemote(_ data: KeyboardData) async {
        guard let nm = networkManager else { return }

        var forwarded = data
        if settings.swapOptionCommand {
            forwarded.vkCode = KeyCodeMapper.swappedModifierVK(forwarded.vkCode)
        }

        var packet = MWBPacket()
        packet.type = PackageType.keyboard.rawValue
        packet.src = localMachineID
        packet.des = MWBConstants.broadcastDestination
        forwarded.write(to: &packet)

        await nm.sendPacket(packet)
    }

    // MARK: - Crossing End

    private func endCrossing() {
        mwbInfo(MWBLog.coordinator, "Crossing ended")
        isCrossingActive = false
        inputCapture.crossingActive = false
        edgeDetector.crossingDidEnd()

        // We regained control: tell the remote to hide its cursor and release
        // the keys it held (reference HideMouse handling).
        sendHideMouse()

        // A Mac -> remote drag that came back without a drop is cancelled.
        if DragDropManager.shared.isDragging {
            sendClipboardDragDropEnd()
            DragDropManager.shared.cancelLocalDrag()
            if let channel = clipboardChannel {
                Task { await channel.setPendingDragFile(nil) }
            }
        }

        // Flush any modifiers the Windows side still had held down.
        inputInjection.releaseAllKeys()
        inputInjection.releaseAllMouseButtons()

        // Pull the remote's large clipboard data if it announced one recently.
        pullIfFreshBeat()
    }

    // MARK: - NextMachine

    private func sendNextMachine(targetMachineID: MachineID, x: Int32, y: Int32) {
        guard let nm = networkManager else { return }

        var packet = MWBPacket()
        packet.type = PackageType.nextMachine.rawValue
        packet.src = localMachineID
        packet.des = targetMachineID

        var mouseData = MouseData()
        mouseData.x = x
        mouseData.y = y
        mouseData.wheelDelta = Int32(bitPattern: localMachineID.rawValue)
        mouseData.write(to: &packet)

        Task {
            await nm.sendPacket(packet)
        }
    }

    private func sendExplorerDragDrop(targetMachineID: MachineID) {
        guard let nm = networkManager else { return }
        
        var packet = MWBPacket()
        packet.type = PackageType.explorerDragDrop.rawValue
        packet.src = localMachineID
        packet.des = targetMachineID
        
        Task {
            await nm.sendPacket(packet)
        }
    }
    
    private func sendClipboardDragDrop() {
        guard let nm = networkManager else { return }

        var packet = MWBPacket()
        packet.type = PackageType.clipboardDragDrop.rawValue
        packet.src = localMachineID
        packet.des = MWBConstants.broadcastDestination

        Task {
            await nm.sendPacket(packet)
        }

        // Also tell the drop machine the operation begins (reference
        // DragDropStep06 broadcasts 70 then sends 75 to the drop machine).
        sendClipboardDragDropOperation()
    }

    /// The machine ID of the remote peer, learned from inbound packets.
    private var remoteMachineID: MachineID {
        get async {
            if let nm = networkManager {
                let id = await nm.peerMachineID
                if id != .none {
                    return id
                }
            }
            if let sl = serverListener {
                let id = await sl.remoteMachineID
                if id != .none {
                    return id
                }
            }
            return .none
        }
    }

    private func sendMachineSwitched() {
        Task { [weak self] in
            guard let self, let nm = self.networkManager else { return }

            let target = await self.remoteMachineID
            guard target != .none else {
                mwbWarning(MWBLog.coordinator, "Skipping MachineSwitched: remote machine ID unknown")
                return
            }

            var packet = MWBPacket()
            packet.type = PackageType.machineSwitched.rawValue
            packet.src = self.localMachineID
            packet.des = target
            packet.machineName = self.settings.machineName

            await nm.sendPacket(packet)
        }
    }

    private func sendHideMouse() {
        guard let nm = networkManager else { return }

        var packet = MWBPacket()
        packet.type = PackageType.hideMouse.rawValue
        packet.src = localMachineID
        packet.des = MWBConstants.broadcastDestination

        Task {
            await nm.sendPacket(packet)
        }
    }

    private func sendClipboardDragDropEnd() {
        guard let nm = networkManager else { return }

        var packet = MWBPacket()
        packet.type = PackageType.clipboardDragDropEnd.rawValue
        packet.src = localMachineID
        packet.des = MWBConstants.broadcastDestination

        Task {
            await nm.sendPacket(packet)
        }
    }

    private func sendClipboardDragDropOperation() {
        Task { [weak self] in
            guard let self, let nm = self.networkManager else { return }

            let target = await self.remoteMachineID
            guard target != .none else {
                mwbWarning(MWBLog.coordinator, "Skipping ClipboardDragDropOperation: remote machine ID unknown")
                return
            }

            var packet = MWBPacket()
            packet.type = PackageType.clipboardDragDropOperation.rawValue
            packet.src = self.localMachineID
            packet.des = target

            await nm.sendPacket(packet)
        }
    }

    // MARK: - Matrix Broadcasting

    func broadcastMatrix(slots: [String], oneRow: Bool, circle: Bool) async {
        guard let nm = networkManager else { return }

        // Compile flags: SwapFlag (2) = circle, TwoRowFlag (4) = !oneRow
        var flags: UInt8 = PackageType.matrix.rawValue
        if circle { flags |= 2 }
        if !oneRow { flags |= 4 }

        for (index, name) in slots.enumerated() {
            var packet = MWBPacket()
            packet.type = flags
            packet.src = MachineID(rawValue: UInt32(index + 1)) // Src is 1 to 4
            packet.des = MWBConstants.broadcastDestination

            packet.machineName = name
            await nm.sendPacket(packet)
        }
        
        // Ensure local state is updated immediately
        MachinePool.shared.syncWithSettings(
            matrixString: slots.joined(separator: ","),
            oneRow: oneRow,
            circle: circle
        )
        updateCrossingEdgeFromMatrix()
    }

    private func handleMatrixUpdate(matrix: [String], oneRow: Bool, circle: Bool) {
        mwbInfo(MWBLog.coordinator, "Handling matrix update: \(matrix), oneRow: \(oneRow), circle: \(circle)")
        settings.machineMatrixString = matrix.joined(separator: ",")
        settings.matrixOneRow = oneRow
        settings.matrixCircle = circle
        
        MachinePool.shared.syncWithSettings(
            matrixString: settings.machineMatrixString,
            oneRow: oneRow,
            circle: circle
        )
        
        // Refresh the crossing edge based on the new topology
        updateCrossingEdgeFromMatrix()
    }

    /// Convert MWB virtual desktop coordinates (0-65535) to macOS screen coordinates.
    private func virtualToScreen(x: Int32, y: Int32) -> CGPoint {
        // Use the centralized coordinate mapping from ScreenInfo which correctly
        // handles Quartz coordinates (top-left origin).
        return ScreenInfo.virtualToScreen(x: x, y: y)
    }
}
