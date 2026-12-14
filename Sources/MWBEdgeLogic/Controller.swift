// Macchina di stato locale/remoto: decide quando passare al PC e quando tornare.
// Fonte per la sequenza: PowerToys `Event.PrepareToSwitchToMachine`, `Receiver.cs`
// (rami `Mouse` e `NextMachine`), docs/analisi.md §2.4.
//
// Stato locale: il tap osserva la posizione del cursore per il rilevamento del bordo.
// Stato remoto: il tap sopprime tutto l'input, il cursore del Mac è bloccato e gli
// eventi vengono inviati al PC (mouse relativo, click, rotella, tasti).
// Stato controllato (opzione `acceptRemoteControl`, docs/controllo-inverso.md): il PC
// controlla il Mac; il suo mouse viene iniettato e l'input locale resta attivo.
// Tutto lo stato è confinato al thread principale.

import CoreGraphics
import Foundation
import MWBInputCapture
import MWBProtocol
import MWBTransport

public final class Controller {
    public enum State: Equatable {
        case local
        case remote(Session.Machine)
        /// Il PC controlla il Mac.
        case controlled(Session.Machine)
    }

    public private(set) var state: State = .local
    /// Notifica i cambi di stato (thread principale), per log o interfaccia.
    public var onStateChange: ((State) -> Void)?
    /// Macchine connesse cambiate (thread principale).
    public var onMachinesChanged: (([Session.Machine]) -> Void)?
    /// La security key non coincide con quella del PC (thread principale).
    public var onInvalidKey: (() -> Void)?
    /// Windows ha inviato una matrice diversa da quella salvata (thread principale).
    public var onMatrixChanged: ((MachineMatrix) -> Void)?

    private let settings: Settings
    private let session: Session
    private let log: Log
    private let tap = InputTap()
    /// Rilevatori dei bordi attivi: quello delle preferenze, oppure quelli che la matrice
    /// assegna a un'altra macchina (opzione `followMatrix`).
    private var detectors: [ScreenEdge: EdgeDetector] = [:]
    /// Con la matrice: la macchina oltre ciascun bordo. Vuoto senza matrice: il bordo delle
    /// preferenze porta a `targetMachine()`.
    private var edgeTargets: [ScreenEdge: String] = [:]
    /// La matrice ricevuta da Windows decide bordi e macchine.
    private var usesMatrix = false
    private var matrix: MachineMatrix?
    private var matrixAssembler: MatrixAssembler
    /// Bordo da cui si è usciti verso la macchina controllata.
    private var exitEdge: ScreenEdge
    private var clipboard: ClipboardBridge?
    private var translator: InputTranslator
    private var lockSync: LockSync
    private var lastLock: TimeInterval = -1_000
    /// C'è stato input locale dall'ultimo `Awake` inviato.
    private var hadLocalInput = false
    private var awakeTimer: Timer?
    private let userActivity = UserActivity()
    private let injector = MouseInjector()
    private let keyInjector: KeyInjector
    /// Ritorno al PC in modo relativo: il Mac rileva il bordo e invia `NextMachine`. Un
    /// rilevatore per ciascun bordo attivo.
    private var controlledReturns: [ScreenEdge: ControlledReturn] = [:]
    /// Dopo la scorciatoia di emergenza in stato controllato il Mac rifiuta il mouse del PC
    /// fino al prossimo passaggio esplicito (`MachineSwitched`).
    private var remoteControlRefused = false
    private var lastDirectInputDeclared: TimeInterval = -1_000
    private var lastFullScreenNotice: TimeInterval = -1_000

    /// `frmScreen.HelperTimer_Tick`: un `Awake` al minuto, se nel frattempo c'è stato input.
    static let awakeInterval: TimeInterval = 60

    private var displays: [CGRect] = []
    private var displaysRefreshed: TimeInterval = 0
    /// Display e posizione da cui si è usciti verso il PC.
    private var exitDisplay: CGRect?
    private var exitPosition: CGPoint?
    private var enteredRemoteAt: TimeInterval = 0

    /// Subito dopo l'ingresso un `NextMachine` è quasi certamente un rimbalzo.
    private static let bounceGuard: TimeInterval = 0.25

    /// Attesa della riconnessione del PC controllato prima di tornare al Mac. Al cambio
    /// di desktop (blocco, schermata di accesso) il Mouse Without Borders del PC passa a
    /// un altro processo e chiude tutte le connessioni, per riaprirle in meno di un secondo.
    /// Anche PowerToys, quando controlla, non restituisce subito il controllo
    /// (`MachinePool.SetMachineDisconnected`) e riprende con la macchina che si ricollega
    /// con lo stesso nome (`SocketStuff`, "Des ID updated").
    static let reconnectGrace: TimeInterval = 3
    /// Timer di attesa della riconnessione, attivo solo in stato remoto.
    private var reconnectTimeout: DispatchWorkItem?

    public init(settings: Settings, session: Session, log: Log) {
        self.settings = settings
        self.session = session
        self.log = log
        self.exitEdge = settings.edge
        let matrix = MachineMatrix.load()
        self.matrix = matrix
        self.matrixAssembler = MatrixAssembler(current: matrix)
        // Mappa inversa con le stesse impostazioni della direzione Mac → PC.
        self.keyInjector = KeyInjector(keyMap: settings.makeKeyMap(isISOKeyboard: PhysicalKeyboard.isISO))
        self.translator = InputTranslator(keyMap: settings.makeKeyMap(isISOKeyboard: PhysicalKeyboard.isISO),
                                          invertScroll: settings.invertScroll)
        self.lockSync = LockSync(shortcut: settings.lockAllShortcut)
    }

    /// Da chiamare sul thread principale.
    public func start() throws {
        rebuildEdges()
        if settings.followMatrix {
            session.setMatrixHosts(matrix?.machineNames ?? [])
        }
        session.onPacket = { [weak self] packet in
            DispatchQueue.main.async { self?.received(packet) }
        }
        session.onMachineConnected = { [weak self] machine in
            DispatchQueue.main.async {
                guard let self else { return }
                self.machineReconnected(machine)
                self.rebuildEdges()
                self.onMachinesChanged?(self.session.connectedMachines)
            }
        }
        session.onMachineDisconnected = { [weak self] machine in
            DispatchQueue.main.async {
                guard let self else { return }
                self.machineDisconnected(machine)
                self.rebuildEdges()
                self.onMachinesChanged?(self.session.connectedMachines)
            }
        }
        session.onInvalidKey = { [weak self] in
            DispatchQueue.main.async { self?.onInvalidKey?() }
        }
        tap.handler = { [weak self] type, event in
            self?.handle(type: type, event: event) ?? .pass
        }
        try tap.start()
        if settings.keepOthersAwake {
            awakeTimer = Timer.scheduledTimer(withTimeInterval: Controller.awakeInterval, repeats: true) { [weak self] _ in
                guard let self, self.hadLocalInput else { return }
                self.hadLocalInput = false
                self.session.sendAwake()
            }
        }
        if settings.shareClipboard {
            let bridge = ClipboardBridge(session: session, log: log) { [weak self] in
                if case .remote(let machine) = self?.state { return machine.id }
                return nil
            }
            bridge.start()
            clipboard = bridge
        }
    }

    /// Riporta l'input al Mac e smonta il tap. Da chiamare prima di uscire.
    public func stop() {
        leaveControlled(reason: "stopping")
        returnToLocal(reason: "stopping", at: exitPosition)
        awakeTimer?.invalidate()
        awakeTimer = nil
        userActivity.release()
        tap.stop()
        clipboard?.stop()
        clipboard = nil
    }

    // MARK: Eventi di input

    private func handle(type: CGEventType, event: CGEvent) -> InputTap.Disposition {
        // Gli eventi generati dall'app stessa (blocco dello schermo) passano senza esame.
        if SystemLock.isOwnEvent(event) { return .pass }
        hadLocalInput = true
        // La scorciatoia di emergenza ha la precedenza su tutto e non dipende dalla rete.
        if type == .keyDown, isHotkey(event) {
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { toggle() }
            return .suppress
        }
        let isFreshKeyDown = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
        // ⌃⌘Q, la scorciatoia di blocco del Mac, blocca anche il PC.
        if settings.syncLock, isFreshKeyDown, SystemLock.isLockShortcut(event) {
            lockAll(fromRemote: isRemote)
            // In locale l'evento prosegue e blocca il Mac; in remoto lo blocca `lockAll`.
            return isRemote ? .suppress : .pass
        }
        switch state {
        case .local, .controlled:
            // In stato controllato l'input fisico del Mac resta attivo; gli eventi iniettati
            // non arrivano qui (marcatore), quindi il bordo lo controlla solo il mouse fisico.
            if type == .mouseMoved { observeEdge(event) }
            return .pass
        case .remote(let machine):
            // Win+L (o la scorciatoia "blocca tutte le macchine") inviato al PC lo blocca: si blocca anche il Mac,
            // come succede con un PC Windows al posto del Mac, dove Win+L non si intercetta.
            let locksPC = settings.syncLock && isFreshKeyDown && pcWillLock(event)
            forward(type: type, event: event, to: machine)
            if locksPC { lockMacAfterPC(machine) }
            return .suppress
        }
    }

    private func isHotkey(_ event: CGEvent) -> Bool {
        let hotkey = settings.hotkey
        guard UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)) == hotkey.keyCode else {
            return false
        }
        let flags = event.flags
        return flags.contains(.maskControl) == hotkey.control
            && flags.contains(.maskAlternate) == hotkey.option
            && flags.contains(.maskCommand) == hotkey.command
            && flags.contains(.maskShift) == hotkey.shift
    }

    private var isRemote: Bool {
        if case .remote = state { return true }
        return false
    }

    /// Cambio manuale, per la voce di menu: passa al PC (anche quando è il PC a controllare
    /// il Mac) o torna al Mac.
    public func toggleManually() {
        leaveControlled(reason: "manual switch")
        toggle()
    }

    private func toggle() {
        switch state {
        case .controlled(let machine):
            // Emergenza mentre il PC controlla il Mac: si rilascia tutto e si rifiuta il
            // mouse del PC finché non ripassa esplicitamente al Mac.
            remoteControlRefused = true
            leaveControlled(reason: "shortcut \(settings.hotkey.description); input from \"\(machine.name)\" refused until it switches again")
        case .local:
            let position = LocalCursor.position
            refreshDisplays(force: true)
            exitDisplay = displays.first { $0.contains(position) }
            enterRemote(fraction: 0.5, from: position, edge: nil)
        case .remote:
            // Emergenza: il cursore torna dov'era prima di passare al PC.
            returnToLocal(reason: "shortcut \(settings.hotkey.description)", at: exitPosition)
        }
    }

    private func observeEdge(_ event: CGEvent) {
        refreshDisplays(force: false)
        let position = event.location
        let now = ProcessInfo.processInfo.systemUptime
        let deltaX = Double(event.getIntegerValueField(.mouseEventDeltaX))
        let deltaY = Double(event.getIntegerValueField(.mouseEventDeltaY))
        // Tutti i rilevatori vedono ogni movimento, così ciascuno si riarma da sé.
        var crossed: (edge: ScreenEdge, fraction: Double)?
        for edge in ScreenEdge.allCases {
            guard var detector = detectors[edge] else { continue }
            let fraction = detector.update(position: position, deltaX: deltaX, deltaY: deltaY,
                                           displays: displays, now: now)
            detectors[edge] = detector
            if crossed == nil, let fraction { crossed = (edge, fraction) }
        }
        guard let (edge, fraction) = crossed else { return }
        let display = displays.first { $0.insetBy(dx: -1, dy: -1).contains(position) }
        guard settings.edgeSwitchModifier.isSatisfied(by: event.flags) else { return }
        if settings.disableInFullScreen, let display, FullScreenApp.covers(display) {
            if now - lastFullScreenNotice > 10 {
                lastFullScreenNotice = now
                log.info("Full-screen app in front: the edge does not lead to the PC (the shortcut \(settings.hotkey.description) still does)")
            }
            return
        }
        exitDisplay = display
        enterRemote(fraction: fraction, from: position, edge: edge)
    }

    private func refreshDisplays(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || displays.isEmpty || now - displaysRefreshed > 2 else { return }
        displays = LocalCursor.displayBounds()
        displaysRefreshed = now
    }

    // MARK: Cambio macchina

    /// Il PC di destinazione: quello il cui nome corrisponde a `remoteHost`, altrimenti
    /// la prima macchina connessa.
    private func targetMachine() -> Session.Machine? {
        let machines = session.connectedMachines
        let wanted = settings.remoteHost.split(separator: ".").first.map { $0.lowercased() } ?? ""
        return machines.first { $0.name.lowercased() == wanted } ?? machines.first
    }

    /// Macchina connessa con quel nome (senza dominio, senza distinzione di maiuscole).
    private func connectedMachine(named name: String) -> Session.Machine? {
        session.connectedMachines.first { MachineMatrix.sameMachine($0.name, name) }
    }

    /// Macchina oltre il bordo: dalla matrice se la si segue, altrimenti il PC configurato.
    private func machine(beyond edge: ScreenEdge) -> Session.Machine? {
        guard usesMatrix else { return targetMachine() }
        return edgeTargets[edge].flatMap(connectedMachine(named:))
    }

    /// Ricalcola i bordi attivi: all'avvio, quando cambia la matrice e quando una macchina
    /// si connette o si disconnette (su una riga PowerToys salta le macchine non connesse).
    private func rebuildEdges() {
        var targets: [ScreenEdge: String] = [:]
        var fromMatrix = false
        if settings.followMatrix, let matrix,
           let edges = matrix.edges(of: settings.localName, isAvailable: { [session] name in
               session.connectedMachines.contains { MachineMatrix.sameMachine($0.name, name) }
           }) {
            targets = edges
            fromMatrix = true
        }
        let changed = fromMatrix != usesMatrix || targets != edgeTargets || detectors.isEmpty
        usesMatrix = fromMatrix
        edgeTargets = targets
        let active: [ScreenEdge] = fromMatrix ? Array(targets.keys) : [settings.edge]
        // I rilevatori già attivi tengono il loro stato (spinta in corso, disarmo).
        detectors = Dictionary(uniqueKeysWithValues: active.map { ($0, detectors[$0] ?? settings.makeEdgeDetector(edge: $0)) })
        controlledReturns = Dictionary(uniqueKeysWithValues: active.map {
            ($0, controlledReturns[$0] ?? ControlledReturn(detector: settings.makeEdgeDetector(edge: $0)))
        })
        guard changed else { return }
        if fromMatrix {
            let description = ScreenEdge.allCases.compactMap { edge in targets[edge].map { "\(edge.rawValue) → \"\($0)\"" } }
            log.info("Edges from the matrix: \(description.isEmpty ? "no connected neighbour yet" : description.joined(separator: ", "))")
        } else if settings.followMatrix {
            log.info(matrix == nil
                ? "Following the matrix, but Windows has not sent one yet: using the \(settings.edge.rawValue) edge"
                : "\"\(settings.localName)\" is not in the matrix \(matrix!.summary): using the \(settings.edge.rawValue) edge")
        }
    }

    /// Rilevatore per la geometria di un bordo (punti d'ingresso e di ritorno), anche se
    /// il bordo non è fra quelli attivi.
    private func geometry(for edge: ScreenEdge) -> EdgeDetector {
        detectors[edge] ?? settings.makeEdgeDetector(edge: edge)
    }

    /// - Parameter edge: bordo attraversato; `nil` per la scorciatoia o il menu.
    private func enterRemote(fraction: Double, from position: CGPoint, edge: ScreenEdge?) {
        // Il mouse fisico del Mac supera il bordo mentre il PC controlla il Mac: il Mac
        // riprende l'iniziativa e il PC, ricevendo il suo mouse, smette di controllare.
        leaveControlled(reason: "the Mac's own mouse crossed the edge")
        guard case .local = state else { return }
        let viaHotkey = edge == nil
        guard let machine = edge.map(machine(beyond:)) ?? targetMachine() else {
            if viaHotkey { log.info("No PC connected: staying on the Mac") }
            return
        }
        // Con la scorciatoia il bordo di ritorno è quello verso la macchina, se c'è.
        exitEdge = edge
            ?? ScreenEdge.allCases.first { edgeTargets[$0].map { MachineMatrix.sameMachine($0, machine.name) } ?? false }
            ?? settings.edge
        exitPosition = position
        enteredRemoteAt = ProcessInfo.processInfo.systemUptime
        state = .remote(machine)
        LocalCursor.capture { [log] captured in
            log.debug(captured ? "local cursor hidden and locked"
                               : "local cursor not locked: the app could not come to the front")
        }

        // `PrepareToSwitchToMachine`: MachineSwitched alla nuova destinazione, poi il
        // cursore del PC viene portato nel punto d'ingresso con un movimento assoluto.
        // Gli appunti grandi vengono ritirati dal PC proprio al cambio macchina.
        session.refreshClipboardOffer(for: machine.id)
        session.send(Packet(type: .machineSwitched, des: machine.id))
        if !viaHotkey {
            let entry = geometry(for: exitEdge).entryPoint(fraction: fraction)
            sendMouse(translator.mouseMoveAbsolute(x: entry.x, y: entry.y), to: machine)
        }
        log.info("→ control passed to \"\(machine.name)\" (emergency return: \(settings.hotkey.description))")
        onStateChange?(state)
    }

    /// - Parameter notifyRemote: `false` quando è il PC a prendere il controllo del Mac: il
    ///   PC è già il controllore e un `HideMouse` gli riporterebbe il cursore al centro.
    private func returnToLocal(reason: String, at point: CGPoint?, notifyRemote: Bool = true) {
        guard case .remote(let machine) = state else { return }
        state = .local
        reconnectTimeout?.cancel()
        reconnectTimeout = nil
        // Niente tasti o pulsanti incastrati sul PC; HideMouse fa anche rilasciare
        // tutti i tasti a PowerToys (`Receiver.cs`, ramo `HideMouse`).
        let released = translator.releaseAll()
        released.buttons.forEach { sendMouse($0, to: machine) }
        released.keys.forEach { sendKey($0, to: machine) }
        if notifyRemote { session.send(Packet(type: .hideMouse, des: machine.id)) }

        LocalCursor.release(at: point)
        disarmEdges()
        log.info("← control back on the Mac (\(reason))")
        onStateChange?(state)
    }

    private func disarmEdges() {
        for edge in detectors.keys { detectors[edge]?.disarm() }
    }

    /// `PrepareToSwitchToMachine` sul controllore: la macchina controllata ha indicato con
    /// `NextMachine` una terza macchina. Alla vecchia `HideMouse` (rilascia i tasti e
    /// nasconde il cursore), alla nuova `MachineSwitched` e il cursore nel punto indicato.
    private func switchRemote(from old: Session.Machine, to new: Session.Machine, x: Int32, y: Int32) {
        reconnectTimeout?.cancel()
        reconnectTimeout = nil
        let released = translator.releaseAll()
        released.buttons.forEach { sendMouse($0, to: old) }
        released.keys.forEach { sendKey($0, to: old) }
        session.send(Packet(type: .hideMouse, des: old.id))
        state = .remote(new)
        enteredRemoteAt = ProcessInfo.processInfo.systemUptime
        session.refreshClipboardOffer(for: new.id)
        session.send(Packet(type: .machineSwitched, des: new.id))
        sendMouse(translator.mouseMoveAbsolute(x: x, y: y), to: new)
        log.info("→ control passed from \"\(old.name)\" to \"\(new.name)\" (NextMachine)")
        onStateChange?(state)
    }

    // MARK: Inoltro al PC

    private func forward(type: CGEventType, event: CGEvent, to machine: Session.Machine) {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = Int(event.getIntegerValueField(.mouseEventDeltaX))
            let dy = Int(event.getIntegerValueField(.mouseEventDeltaY))
            if dx != 0 || dy != 0 { sendMouse(translator.mouseMove(dx: dx, dy: dy), to: machine) }
        case .leftMouseDown: button(0, .down, machine)
        case .leftMouseUp: button(0, .up, machine)
        case .rightMouseDown: button(1, .down, machine)
        case .rightMouseUp: button(1, .up, machine)
        case .otherMouseDown:
            button(Int(event.getIntegerValueField(.mouseEventButtonNumber)), .down, machine)
        case .otherMouseUp:
            button(Int(event.getIntegerValueField(.mouseEventButtonNumber)), .up, machine)
        case .scrollWheel:
            let packets = translator.scroll(
                verticalLines: Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)),
                horizontalLines: Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)),
                verticalPixels: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
                horizontalPixels: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
                isContinuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0)
            packets.forEach { sendMouse($0, to: machine) }
        case .keyDown, .keyUp:
            let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            if let data = translator.key(macKeyCode: code, isDown: type == .keyDown) { sendKey(data, to: machine) }
        case .flagsChanged:
            modifierChanged(event, machine)
        default:
            break
        }
    }

    private func button(_ number: Int, _ action: MouseButtonAction, _ machine: Session.Machine) {
        if let data = translator.mouseButton(number, action) { sendMouse(data, to: machine) }
    }

    /// I modificatori arrivano come `flagsChanged`: il keycode dice quale tasto, i bit
    /// dipendenti dal dispositivo (NX_DEVICE*KEYMASK) dicono se è premuto.
    private func modifierChanged(_ event: CGEvent, _ machine: Session.Machine) {
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if code == MacKey.capsLock {
            translator.capsLockTap().forEach { sendKey($0, to: machine) }
            return
        }
        let deviceMask: UInt64
        switch code {
        case MacKey.control: deviceMask = 0x0001
        case MacKey.shift: deviceMask = 0x0002
        case MacKey.rightShift: deviceMask = 0x0004
        case MacKey.command: deviceMask = 0x0008
        case MacKey.rightCommand: deviceMask = 0x0010
        case MacKey.option: deviceMask = 0x0020
        case MacKey.rightOption: deviceMask = 0x0040
        case MacKey.rightControl: deviceMask = 0x2000
        default: return
        }
        let isDown = event.flags.rawValue & deviceMask != 0
        if let data = translator.key(macKeyCode: code, isDown: isDown) { sendKey(data, to: machine) }
    }

    private func sendMouse(_ data: MouseData, to machine: Session.Machine) {
        var packet = Packet(type: .mouse, des: machine.id)
        packet.mouse = data
        session.send(packet)
    }

    private func sendKey(_ data: KeyboardData, to machine: Session.Machine) {
        var packet = Packet(type: .keyboard, des: machine.id)
        var keyboard = data
        // `Event.KeybdEvent`: DateTime = tick in millisecondi.
        keyboard.dateTime = Int64(Date().timeIntervalSince1970 * 1000)
        packet.keyboard = keyboard
        session.send(packet)
    }

    // MARK: Blocco schermo

    /// Blocca Mac e PC: al PC (e a ogni altra macchina) va la scorciatoia "blocca tutte le
    /// macchine", poi si torna in locale e, se si era in remoto, si blocca il Mac.
    private func lockAll(fromRemote: Bool) {
        guard beginLock() else { return }
        if !session.connectedMachines.isEmpty {
            for key in lockSync.lockAllSequence() {
                var packet = Packet(type: .keyboard, des: MachineID.all)
                var keyboard = key
                keyboard.dateTime = Int64(Date().timeIntervalSince1970 * 1000)
                packet.keyboard = keyboard
                session.send(packet)
            }
            log.info("Screen lock: shortcut \(lockSync.shortcut) sent to the other machines")
        }
        if fromRemote {
            returnToLocal(reason: "screen lock", at: exitPosition)
            lockMacSoon()
        }
    }

    private func lockMacAfterPC(_ machine: Session.Machine) {
        guard beginLock() else { return }
        log.info("Screen lock: \"\(machine.name)\" is locking, locking the Mac too")
        returnToLocal(reason: "screen lock", at: exitPosition)
        lockMacSoon()
    }

    /// Una sola sequenza di blocco ogni pochi secondi: evita doppioni e rimbalzi.
    private func beginLock() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLock > 3 else { return false }
        lastLock = now
        return true
    }

    /// Il blocco del Mac parte con un attimo di ritardo, perché i tasti per il PC siano
    /// già usciti e il primo piano sia tornato all'applicazione precedente.
    private func lockMacSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { SystemLock.lockScreen() }
    }

    /// Vero se il tasto dell'evento, con i modificatori già premuti sul PC, lo bloccherà.
    private func pcWillLock(_ event: CGEvent) -> Bool {
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        guard let key = translator.keyMap.windowsKey(forMacKeyCode: code) else { return false }
        return lockSync.locksPC(sending: key.vk, pressed: translator.pressedKeys)
    }

    /// Tasti ricevuti da un'altra macchina: il Mac non si lascia controllare, ma riconosce
    /// la scorciatoia "blocca tutte le macchine" premuta due volte sul PC.
    private func receivedKey(_ packet: Packet) {
        guard packet.des == settings.machineID || packet.des == MachineID.all else { return }
        let key = packet.keyboard
        guard settings.syncLock,
              lockSync.observeIncoming(vk: key.vk, flags: key.flags, now: ProcessInfo.processInfo.systemUptime),
              beginLock() else {
            // Controllo inverso: solo i tasti indirizzati al Mac, non quelli a ALL della
            // scorciatoia di blocco (§4.3).
            _ = handleRemoteControl(packet)
            return
        }
        let name = session.connectedMachines.first { $0.id == packet.src }?.name ?? "PC"
        log.info("Screen lock: \"\(name)\" locked all machines")
        leaveControlled(reason: "screen lock")
        returnToLocal(reason: "screen lock", at: exitPosition)
        lockMacSoon()
    }

    // MARK: Pacchetti dal PC

    private func received(_ packet: Packet) {
        if packet.type == .keyboard {
            receivedKey(packet)
            return
        }
        if packet.type == .awake {
            // Qualcuno lavora su un'altra macchina: il Mac non va in stop.
            userActivity.declare()
            return
        }
        if packet.type == .matrix {
            receivedMatrix(packet)
            return
        }
        if handleRemoteControl(packet) { return }
        guard case .remote(let machine) = state, packet.src == machine.id else { return }
        switch packet.type {
        case .nextMachine:
            // È la macchina controllata a decidere il passaggio: il cursore iniettato ha
            // superato un suo bordo (`MoveToMyNeighbourIfNeeded`). `WheelDelta` = macchina
            // successiva secondo la sua matrice, X/Y = punto d'arrivo 0…65535 sul suo desktop.
            let now = ProcessInfo.processInfo.systemUptime
            guard now - enteredRemoteAt > Controller.bounceGuard else { return }
            let next = UInt32(bitPattern: packet.mouse.wheelDelta)
            // 0 = implementazioni che non indicano la macchina: si torna al Mac come prima.
            if next != 0, next != settings.machineID, next != machine.id {
                if let target = session.connectedMachines.first(where: { $0.id == next }) {
                    switchRemote(from: machine, to: target, x: packet.mouse.x, y: packet.mouse.y)
                    return
                }
                if usesMatrix {
                    // Come PowerToys: senza connessione con la macchina indicata non si passa.
                    log.info("NextMachine from \"\(machine.name)\" towards machine id \(next), which is not connected to the Mac: staying on \"\(machine.name)\"")
                    return
                }
                // Senza matrice si torna al Mac come nelle versioni precedenti.
                log.debug("NextMachine from \"\(machine.name)\" towards unknown machine id \(next): back to the Mac")
            }
            refreshDisplays(force: true)
            // Con la matrice il bordo d'arrivo si ricava dal punto (la stessa macchina può
            // stare oltre due bordi); senza, è quello delle preferenze.
            let edge = usesMatrix ? ScreenEdge.entry(universalX: packet.mouse.x, y: packet.mouse.y) : settings.edge
            let detector = geometry(for: edge)
            let fraction = detector.returnFraction(x: packet.mouse.x, y: packet.mouse.y)
            let exit = edge == exitEdge ? exitDisplay.flatMap { displays.contains($0) ? $0 : nil } : nil
            let display = exit ?? detector.outermostDisplay(in: displays)
            let point = display.map { detector.returnPoint(fraction: fraction, on: $0) } ?? exitPosition
            returnToLocal(reason: "NextMachine from \"\(machine.name)\"", at: point)
        case .byeBye:
            returnToLocal(reason: "\"\(machine.name)\" closed the session", at: exitPosition)
        default:
            break
        }
    }

    // MARK: Matrice

    /// Pacchetti `Matrix` di Windows: la matrice completa arriva con la quarta casella.
    /// Si salva sempre (le impostazioni la mostrano); bordi e connessioni la seguono solo
    /// con l'opzione `followMatrix`.
    private func receivedMatrix(_ packet: Packet) {
        guard let received = matrixAssembler.receive(packet) else { return }
        guard received != matrix else {
            log.debug("Matrix from Windows unchanged: \(received.summary)")
            return
        }
        matrix = received
        log.info("Matrix from Windows: \(received.summary)")
        do {
            try received.save()
        } catch {
            log.error("Cannot save the matrix: \(error)")
        }
        onMatrixChanged?(received)
        guard settings.followMatrix else { return }
        session.setMatrixHosts(received.machineNames)
        rebuildEdges()
    }

    // MARK: Controllo inverso (PC → Mac)

    /// Vero se il pacchetto è stato gestito dal controllo inverso. Con l'opzione spenta
    /// restituisce sempre `false` e tutto prosegue come prima.
    private func handleRemoteControl(_ packet: Packet) -> Bool {
        let mode: RemoteControlRules.Mode
        switch state {
        case .local: mode = .local
        case .remote(let machine): mode = .remote(machine.id)
        case .controlled(let machine): mode = .controlled(machine.id)
        }
        let action = RemoteControlRules.action(for: packet.type, src: packet.src, des: packet.des,
                                               localID: settings.machineID, mode: mode,
                                               refused: remoteControlRefused, enabled: settings.acceptRemoteControl)
        switch action {
        case .notHandled:
            return false
        case .drop:
            return true
        case .release:
            leaveControlled(reason: packet.type == .hideMouse ? "the PC took its pointer back" : "the PC closed the session")
            return true
        case .takeControl:
            // Solo macchine con una connessione fidata.
            guard let machine = session.connectedMachines.first(where: { $0.id == packet.src }) else { return true }
            if packet.type == .machineSwitched { remoteControlRefused = false }
            enterControlled(by: machine)
            if packet.type == .mouse { inject(packet.mouse) }
            return true
        case .inject:
            if packet.type == .keyboard {
                keyInjector.apply(vk: packet.keyboard.vk, flags: packet.keyboard.flags)
                injector.modifierFlags = keyInjector.modifierFlags
            } else {
                inject(packet.mouse)
            }
            return true
        }
    }

    private func enterControlled(by machine: Session.Machine) {
        if case .controlled(let current) = state, current.id == machine.id { return }
        leaveControlled(reason: "another machine took control")
        // Il PC prende il controllo mentre il Mac lo controllava (qualcuno usa il mouse del
        // PC): "l'ultimo che usa l'input vince", come PowerToys fra due PC.
        returnToLocal(reason: "\"\(machine.name)\" took control", at: nil, notifyRemote: false)
        state = .controlled(machine)
        lastDirectInputDeclared = -1_000
        for edge in controlledReturns.keys { controlledReturns[edge]?.reset() }
        refreshDisplays(force: true)
        log.info("← \"\(machine.name)\" controls the Mac")
        onStateChange?(state)
    }

    /// Esce dallo stato controllato rilasciando ciò che il PC teneva premuto.
    private func leaveControlled(reason: String) {
        guard case .controlled(let machine) = state else { return }
        // Prima i tasti (modificatori compresi), poi i pulsanti senza modificatori.
        let keys = keyInjector.pressedKeyNames
        keyInjector.releaseAll()
        injector.modifierFlags = []
        injector.releaseAll()
        if !keys.isEmpty { log.info("Released key(s) held by \"\(machine.name)\": \(keys.joined(separator: ", "))") }
        state = .local
        disarmEdges()
        log.info("→ \"\(machine.name)\" no longer controls the Mac (\(reason))")
        onStateChange?(state)
    }

    private func inject(_ data: MouseData) {
        // Gli eventi sintetici potrebbero non riaccendere uno schermo spento: si dichiara
        // attività dell'utente all'ingresso e poi al massimo ogni 30 s.
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastDirectInputDeclared > 30 {
            lastDirectInputDeclared = now
            userActivity.declareDirectInput()
        }
        refreshDisplays(force: false)
        guard let movement = injector.apply(data, displays: displays) else { return }
        returnToPCIfNeeded(after: movement, now: now)
    }

    /// Modo relativo: il cursore del PC spinge oltre il bordo del Mac verso il PC. Il PC
    /// risponde a `NextMachine` riprendendo il proprio cursore e inviando `HideMouse`,
    /// che fa uscire il Mac dallo stato controllato rilasciando tutto.
    /// Con la matrice il `NextMachine` indica la macchina oltre il bordo attraversato, che
    /// può essere diversa da chi controlla: è il controllore a passarle il proprio input.
    private func returnToPCIfNeeded(after movement: InjectedMovement, now: TimeInterval) {
        guard case .controlled(let controller) = state else { return }
        var crossed: (edge: ScreenEdge, fraction: Double)?
        for edge in ScreenEdge.allCases {
            guard var detector = controlledReturns[edge] else { continue }
            let fraction = detector.update(position: movement.position, deltaX: movement.deltaX,
                                           deltaY: movement.deltaY, displays: displays, now: now)
            controlledReturns[edge] = detector
            if crossed == nil, let fraction { crossed = (edge, fraction) }
        }
        guard let (edge, fraction) = crossed, let returning = controlledReturns[edge] else { return }
        let next = usesMatrix ? machine(beyond: edge) : (targetMachine() ?? controller)
        guard let next else { return }
        session.send(returning.nextMachinePacket(controller: controller.id, next: next.id, fraction: fraction))
        let towards = next.id == controller.id ? "" : ", towards \"\(next.name)\""
        log.info("→ NextMachine to \"\(controller.name)\"\(towards): its pointer crossed the \(edge.rawValue) edge")
    }

    /// Se il PC cade mentre si è in stato remoto l'input del Mac è soppresso: si attende
    /// la riconnessione per `reconnectGrace` secondi, poi si torna in locale. Nel frattempo
    /// l'input viene scartato (la sessione non ha a chi inviarlo), come fa PowerToys, e la
    /// scorciatoia di emergenza resta attiva.
    private func machineDisconnected(_ machine: Session.Machine) {
        if case .controlled(let current) = state, current.id == machine.id {
            // Il PC che si ricollega (cambio di desktop) riprende il controllo al primo Mouse.
            leaveControlled(reason: "connection lost")
            return
        }
        guard case .remote(let current) = state, current.id == machine.id, reconnectTimeout == nil else { return }
        // Il processo del PC che subentra non conosce i tasti premuti finora: si azzera lo
        // stato, così i rilasci successivi non vengono inviati.
        _ = translator.releaseAll()
        log.info("Connection with \"\(machine.name)\" lost: waiting \(Int(Controller.reconnectGrace)) s for it to reconnect")
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectTimeout = nil
            self.returnToLocal(reason: "connection lost", at: self.exitPosition)
        }
        reconnectTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Controller.reconnectGrace, execute: timeout)
    }

    /// Il PC controllato si è ricollegato entro l'attesa: il controllo prosegue. Il nuovo
    /// processo accetta subito il mouse remoto (`Receiver`, ramo `Mouse`), quindi non serve
    /// altro che indirizzare i pacchetti al suo identificativo.
    private func machineReconnected(_ machine: Session.Machine) {
        guard let timeout = reconnectTimeout, case .remote(let current) = state,
              current.name.caseInsensitiveCompare(machine.name) == .orderedSame else { return }
        timeout.cancel()
        reconnectTimeout = nil
        state = .remote(machine)
        log.info("\"\(machine.name)\" reconnected: control continues")
        if machine != current { onStateChange?(state) }
    }
}
