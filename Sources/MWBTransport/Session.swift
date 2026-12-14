// Sessione MWB: listener sulla porta messaggi (base+1), connessione uscente verso il PC
// con riconnessione automatica, heartbeat, machine pool minimale.
// Fonte: PowerToys `SocketStuff.cs`, `Common.SkSend`, `Receiver.cs`.

import Foundation
import MWBProtocol
import Network

public final class Session: @unchecked Sendable {
    public struct Configuration {
        /// Nome con cui il Mac si presenta (max 32 caratteri ASCII); deve coincidere con
        /// quello inserito nella matrice di PowerToys.
        public var localName: String
        public var machineID: UInt32
        public var securityKey: String
        /// Nome o indirizzo del PC; `nil` = solo ascolto.
        public var remoteHost: String?
        /// Porta base di MWB: appunti sulla base, messaggi sulla base+1.
        public var basePort: UInt16
        /// Porta locale del listener messaggi; `nil` = non ascoltare.
        public var listenPort: UInt16?
        public var heartbeatInterval: TimeInterval
        public var reconnectInterval: TimeInterval
        /// Schema di cifratura; `.auto` lo riconosce dal flusso del PC.
        public var cipherScheme: CipherScheme = .auto
        /// Porta locale del canale appunti (di norma la porta base); `nil` = non ascoltare.
        /// Senza listener il PC ripiega su `ClipboardAsk` e i dati gli vengono spinti.
        public var clipboardListenPort: UInt16?

        public init(localName: String, machineID: UInt32, securityKey: String, remoteHost: String?,
                    basePort: UInt16 = 15100, listenPort: UInt16? = 15101,
                    heartbeatInterval: TimeInterval = 5, reconnectInterval: TimeInterval = 3) {
            self.localName = localName
            self.machineID = machineID
            self.securityKey = securityKey
            self.remoteHost = remoteHost
            self.basePort = basePort
            self.listenPort = listenPort
            self.heartbeatInterval = heartbeatInterval
            self.reconnectInterval = reconnectInterval
        }
    }

    public struct Machine: Equatable, Sendable {
        public let id: UInt32
        public let name: String
    }

    // Le callback arrivano sulla coda della sessione.
    public var onMachineConnected: ((Machine) -> Void)?
    public var onMachineDisconnected: ((Machine) -> Void)?
    public var onPacket: ((Packet) -> Void)?
    /// La security key non coincide con quella del PC; la sessione smette di riprovare.
    public var onInvalidKey: (() -> Void)?
    /// Appunti ricevuti da un'altra macchina (in linea o dal canale appunti).
    public var onClipboardReceived: ((ClipboardPayload, Machine) -> Void)?
    /// Cambiano le connessioni fidate (anche senza macchine nuove o perse), quindi
    /// potenzialmente `numericAddress(of:)`.
    public var onConnectionsChanged: (() -> Void)?

    public let log: Log
    private let configuration: Configuration
    private let context: PeerConnection.Context
    private let queue = DispatchQueue(label: "mwbmac.session")
    private var listener: NWListener?
    private var peers: [PeerConnection] = []
    private var pool: [UInt32: Machine] = [:]
    private var timer: DispatchSourceTimer?
    private var nextPacketID = Int32.random(in: 1...0x3FFF_FFFF)
    private var recentIDs = [Int32](repeating: 0, count: 50)
    private var recentIndex = 0
    private var running = false
    private var lastHeartbeat = Date.distantPast
    private var lastConnectAttempt = Date.distantPast
    /// Dopo un flusso illeggibile non si riprova: una raffica di tentativi con la
    /// chiave sbagliata fa scattare le protezioni di PowerToys (`InvalidKeyFound`).
    private var invalidKeyLatched = false
    /// Ultimo indirizzo da cui il PC configurato si è collegato con successo. Se il nome
    /// configurato smette di risolversi (DNS della rete che perde il record), i tentativi
    /// uscenti si alternano fra nome e questo indirizzo.
    private var lastKnownAddress: NWEndpoint.Host?
    private var nextAttemptUsesAddress = false
    /// L'ultimo tentativo uscente verso il nome configurato non è arrivato alla fiducia
    /// (nome non risolto, PC irraggiungibile per nome).
    private var nameAttemptsFailing = false
    /// Macchine della matrice di Windows verso cui aprire connessioni uscenti, oltre al PC
    /// configurato (opzione `followMatrix`).
    private var matrixHosts: [String] = []
    /// Per ogni macchina della matrice: ultimo tentativo e se il prossimo usa `.local`.
    private var matrixAttempts: [String: (last: Date, useLocal: Bool)] = [:]
    /// Macchine della matrice che hanno risposto con un'altra chiave: non si riprova.
    private var latchedMatrixHosts = Set<String>()

    // Appunti
    private var clipboardListener: NWListener?
    private var transfers: [ClipboardTransfer] = []
    /// Ultimo contenuto copiato sul Mac, offerto a chi lo chiede sul canale appunti.
    private var localClipboard: ClipboardPayload?
    /// Macchine che hanno già ritirato `localClipboard` (se grande).
    private var deliveredTo = Set<UInt32>()
    private var pullsInProgress = Set<UInt32>()
    private var lastReceivedDigest: (digest: Int, time: Date)?
    private var lastScheme = CipherScheme.current
    /// PowerToys apre una o due connessioni per volta (IPv4 e IPv6) e riprova ogni pochi
    /// secondi: questi limiti non lo ostacolano.
    private var messageAdmission = Admission(maxPending: 4, maxPerWindow: 10, window: 10)
    private var clipboardAdmission = Admission(maxPending: 3, maxPerWindow: 10, window: 10)

    private let stateLock = NSLock()
    private var connectedSnapshot: [Machine] = []
    private var addressSnapshot: [UInt32: String] = [:]

    /// Macchine già viste in questo processo: solo la prima connessione con ciascuna va nel
    /// log normale, le riconnessioni (stop, cambio di desktop sul PC) solo in modo verboso.
    private static let greetedLock = NSLock()
    private static var greeted = Set<String>()

    static func firstConnection(to name: String) -> Bool {
        greetedLock.lock()
        defer { greetedLock.unlock() }
        return greeted.insert(name.lowercased()).inserted
    }

    public init(configuration: Configuration, log: Log = Log()) {
        let key = KeyDerivation.normalize(securityKey: configuration.securityKey)
        self.configuration = configuration
        self.log = log
        self.context = PeerConnection.Context(securityKey: key,
                                              magic: KeyDerivation.magicNumber(securityKey: key),
                                              localName: configuration.localName,
                                              localID: configuration.machineID,
                                              scheme: configuration.cipherScheme,
                                              legacyKey: (try? KeyDerivation.legacyKey(securityKey: key)) ?? [],
                                              log: log)
    }

    /// Macchine con almeno una connessione fidata (leggibile da qualsiasi thread).
    public var connectedMachines: [Machine] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connectedSnapshot
    }

    /// Indirizzo numerico con cui la macchina è raggiungibile quando non c'è una
    /// connessione uscente fidata verso il nome configurato: connessione verso l'ultimo
    /// indirizzo noto, solo connessioni entranti, oppure nome configurato già numerico.
    /// `nil` quando il nome si risolve: tutto in ordine.
    public func numericAddress(of machineID: UInt32) -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return addressSnapshot[machineID]
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            startListener()
            startClipboardListener()
            connectIfNeeded()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// Invia ByeBye e chiude tutto; ritorna quando la chiusura è stata avviata.
    public func stop() {
        queue.sync { [self] in
            guard running else { return }
            running = false
            timer?.cancel()
            timer = nil
            broadcast(Packet(type: .byeBye, des: MachineID.all, machineName: configuration.localName))
            listener?.cancel()
            listener = nil
            clipboardListener?.cancel()
            clipboardListener = nil
            transfers.forEach { $0.cancel() }
            localClipboard = nil
            // Le callback possono trattenere chi le ha impostate (e la sessione stessa):
            // dopo l'arresto non servono più.
            onMachineConnected = nil
            onMachineDisconnected = nil
            onPacket = nil
            onInvalidKey = nil
            onClipboardReceived = nil
            onConnectionsChanged = nil
            let closing = peers
            // Lascia a Network.framework il tempo di svuotare il buffer di invio.
            queue.asyncAfter(deadline: .now() + 0.2) {
                closing.forEach { $0.close(.local) }
            }
        }
    }

    /// Accoda un pacchetto; `Id` e `Src` vengono assegnati qui. Sicuro da qualsiasi thread.
    public func send(_ packet: Packet) {
        queue.async { [self] in
            guard running else { return }
            broadcast(packet)
        }
    }

    // MARK: Invio

    /// Equivalente di `Common.SkSend`: un solo socket per macchina di destinazione
    /// (PowerToys li usa tutti e si affida alla deduplica per Id; uno basta).
    private func broadcast(_ original: Packet) {
        var packet = original
        packet.id = nextID()
        packet.src = configuration.machineID
        var served = Set<UInt32>()
        let ordered = peers.filter { $0.isTrusted && !$0.isClosed }.sorted { $0.isOutgoing && !$1.isOutgoing }
        for peer in ordered where packet.des == MachineID.all || packet.des == peer.remoteID {
            guard served.insert(peer.remoteID).inserted else { continue }
            peer.send(packet)
        }
    }

    private func nextID() -> Int32 {
        nextPacketID = nextPacketID == Int32.max ? 1 : nextPacketID + 1
        return nextPacketID
    }

    // MARK: Connessioni

    private func startListener() {
        guard let port = configuration.listenPort, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let listener = try NWListener(using: Session.tcpParameters(), on: nwPort)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                let pending = self.peers.filter { !$0.isOutgoing && !$0.isTrusted && !$0.isClosed }.count
                guard self.messageAdmission.admit(pending: pending, now: ProcessInfo.processInfo.systemUptime) else {
                    self.log.debug("Incoming connection from \(connection.endpoint) refused: too many unauthenticated connections")
                    connection.cancel()
                    return
                }
                self.adopt(connection, isOutgoing: false)
            }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.log.info("Listening on port \(port)")
                case .failed(let error): self?.log.error("Listener on port \(port) failed: \(error)")
                default: break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            log.error("Cannot open the listener on port \(port): \(error)")
        }
    }

    private func connectIfNeeded() {
        connectToMatrixHosts()
        guard running, !invalidKeyLatched, let host = configuration.remoteHost, !host.isEmpty else { return }
        guard !peers.contains(where: { $0.isOutgoing && !$0.isClosed && $0.matrixHost == nil }) else { return }
        guard Date().timeIntervalSince(lastConnectAttempt) >= configuration.reconnectInterval else { return }
        guard let port = NWEndpoint.Port(rawValue: configuration.basePort + 1) else { return }
        lastConnectAttempt = Date()
        if nextAttemptUsesAddress, let address = lastKnownAddress {
            log.debug("Connecting to \(address):\(port) (last known address of \(host))…")
            let connection = NWConnection(host: address, port: port, using: Session.tcpParameters())
            adopt(connection, isOutgoing: true, usesFallbackAddress: true)
            return
        }
        log.debug("Connecting to \(host):\(port)…")
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: Session.tcpParameters())
        adopt(connection, isOutgoing: true)
    }

    /// Macchine della matrice ricevuta da Windows a cui collegarsi, oltre al PC configurato.
    /// Il Mac stesso e il PC configurato vengono esclusi. Sicuro da qualsiasi thread.
    public func setMatrixHosts(_ names: [String]) {
        queue.async { [self] in
            let local = Session.shortName(configuration.localName)
            let configured = configuration.remoteHost.map(Session.shortName)
            var hosts: [String] = []
            for name in names {
                let short = Session.shortName(name)
                guard !short.isEmpty, short != local, short != configured,
                      !hosts.contains(where: { Session.shortName($0) == short }) else { continue }
                hosts.append(name.trimmingCharacters(in: .whitespaces))
            }
            guard hosts != matrixHosts else { return }
            matrixHosts = hosts
            log.debug("Matrix machines to connect to: \(hosts.isEmpty ? "none" : hosts.joined(separator: ", "))")
            connectIfNeeded()
        }
    }

    static func shortName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return (trimmed.split(separator: ".").first.map(String.init) ?? trimmed).lowercased()
    }

    /// Come `UpdateClientSockets` di PowerToys: una connessione uscente verso ogni macchina
    /// della matrice non ancora connessa. Il nome si prova così com'è e, alternandolo, con
    /// `.local` (mDNS), utile per le macchine Linux che il DNS della rete non conosce.
    private func connectToMatrixHosts() {
        guard running, !invalidKeyLatched, let port = NWEndpoint.Port(rawValue: configuration.basePort + 1) else { return }
        let now = Date()
        for name in matrixHosts where !latchedMatrixHosts.contains(name) {
            let short = Session.shortName(name)
            if pool.values.contains(where: { Session.shortName($0.name) == short }) { continue }
            if peers.contains(where: { $0.matrixHost == name && !$0.isClosed }) { continue }
            let attempt = matrixAttempts[name] ?? (last: .distantPast, useLocal: false)
            guard now.timeIntervalSince(attempt.last) >= configuration.reconnectInterval else { continue }
            let canUseLocal = !name.contains(".") && !Session.isNumeric(name)
            let host = attempt.useLocal && canUseLocal ? name + ".local" : name
            matrixAttempts[name] = (last: now, useLocal: canUseLocal && !attempt.useLocal)
            log.debug("Connecting to \(host):\(port) (matrix machine)…")
            let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: Session.tcpParameters())
            adopt(connection, isOutgoing: true, matrixHost: name)
        }
    }

    /// Il nome configurato è già un indirizzo numerico.
    private var configuredHostIsNumeric: Bool {
        guard let host = configuration.remoteHost else { return false }
        return Session.isNumeric(host)
    }

    static func isNumeric(_ host: String) -> Bool {
        IPv4Address(host) != nil || IPv6Address(host) != nil
    }

    /// La macchina è il PC configurato: stesso nome, senza il dominio.
    private func isConfiguredPC(_ name: String) -> Bool {
        guard let host = configuration.remoteHost, !configuredHostIsNumeric,
              let short = host.split(separator: ".").first else { return false }
        return short.lowercased() == name.lowercased()
    }

    private static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    private func adopt(_ connection: NWConnection, isOutgoing: Bool, usesFallbackAddress: Bool = false,
                       matrixHost: String? = nil) {
        let peer = PeerConnection(connection: connection, isOutgoing: isOutgoing, context: context, queue: queue)
        peer.usesFallbackAddress = usesFallbackAddress
        peer.matrixHost = matrixHost
        peer.onTrusted = { [weak self] peer in self?.peerTrusted(peer) }
        peer.onPacket = { [weak self] packet, peer in self?.received(packet, from: peer) }
        peer.onClosed = { [weak self] peer, reason in self?.peerClosed(peer, reason) }
        peer.onClipboard = { [weak self] payload, peer in self?.receivedClipboard(payload, from: peer.remoteID) }
        peers.append(peer)
        if !isOutgoing { log.debug("Incoming connection from \(connection.endpoint)") }
        peer.start()
    }

    private func peerTrusted(_ peer: PeerConnection) {
        if peer.remoteID == configuration.machineID {
            log.error("\(peer.label): same MachineId as this Mac, or a connection to itself: closing")
            peer.close(.local)
            return
        }
        if let scheme = peer.activeScheme { lastScheme = scheme }
        let machine = Machine(id: peer.remoteID, name: peer.remoteName)
        let isNew = pool[machine.id] == nil
        pool[machine.id] = machine
        log.debug("\(peer.label): trusted, machine \"\(machine.name)\" id \(machine.id)")
        if isConfiguredPC(machine.name), let address = peer.remoteHost, lastKnownAddress != address {
            lastKnownAddress = address
            log.debug("Last known address of \"\(machine.name)\": \(address)")
        }
        if let name = peer.matrixHost, let attempt = matrixAttempts[name] {
            // Si riprova per primo il nome che ha funzionato.
            matrixAttempts[name] = (last: attempt.last, useLocal: !attempt.useLocal)
        }
        if peer.isOutgoing && !peer.usesFallbackAddress && peer.matrixHost == nil {
            nextAttemptUsesAddress = false
            nameAttemptsFailing = false
        }
        refreshSnapshot()
        // Come `Common.SendHeartBeat(initial: true)` dopo la fiducia.
        sendHeartbeat()
        if isNew {
            if Session.firstConnection(to: machine.name) {
                log.notice("Connected to \"\(machine.name)\" (id \(machine.id))")
            } else {
                log.info("Connected to \"\(machine.name)\" (id \(machine.id))")
            }
            onMachineConnected?(machine)
        }
    }

    private func peerClosed(_ peer: PeerConnection, _ reason: PeerConnection.CloseReason) {
        peers.removeAll { $0 === peer }
        if let name = peer.matrixHost {
            matrixPeerClosed(peer, name: name, reason)
        } else if peer.isOutgoing && !peer.isTrusted && lastKnownAddress != nil {
            // Tentativo fallito: il prossimo prova l'altra strada (nome o ultimo indirizzo).
            nextAttemptUsesAddress = !peer.usesFallbackAddress
        }
        if peer.matrixHost == nil, peer.isOutgoing && !peer.isTrusted && !peer.usesFallbackAddress && !nameAttemptsFailing {
            nameAttemptsFailing = true
            refreshSnapshot()
        }
        if peer.matrixHost != nil {
            // Già gestita da `matrixPeerClosed`.
        } else if case .invalidKey = reason, peer.usesFallbackAddress {
            // All'ultimo indirizzo noto risponde una macchina con un'altra chiave: non è
            // più il PC. Nessun blocco della sessione (non le è stato inviato nulla), solo
            // niente più tentativi verso quell'indirizzo.
            log.info("\(peer.label): \(reason); the last known address is no longer the PC")
            lastKnownAddress = nil
            nextAttemptUsesAddress = false
        } else if case .invalidKey = reason {
            if !invalidKeyLatched {
                log.error("\(peer.label): \(reason). Not retrying: fix the key with `mwbmac set-key` (or in Settings) and restart.")
            }
            invalidKeyLatched = true
            onInvalidKey?()
        } else {
            log.debug("\(peer.label): \(reason)")
        }
        guard peer.isTrusted else { return }
        let stillConnected = peers.contains { $0.isTrusted && $0.remoteID == peer.remoteID }
        if !stillConnected, let machine = pool.removeValue(forKey: peer.remoteID) {
            refreshSnapshot()
            log.info("Connection with \"\(machine.name)\" lost")
            onMachineDisconnected?(machine)
        } else {
            refreshSnapshot()
        }
    }

    /// Una macchina della matrice con un'altra chiave non blocca la sessione con le altre:
    /// solo niente più tentativi verso di lei (non le è stato inviato nulla).
    private func matrixPeerClosed(_ peer: PeerConnection, name: String, _ reason: PeerConnection.CloseReason) {
        if case .invalidKey = reason {
            latchedMatrixHosts.insert(name)
            log.error("\(peer.label) (\(name), from the matrix): \(reason). Not retrying this machine until restart.")
        } else {
            log.debug("\(peer.label) (\(name), from the matrix): \(reason)")
        }
    }

    private func refreshSnapshot() {
        let machines = pool.values.sorted { $0.id < $1.id }
        var addresses: [UInt32: String] = [:]
        for machine in machines {
            let trusted = peers.filter { $0.isTrusted && !$0.isClosed && $0.remoteID == machine.id }
            let byName = trusted.contains { $0.isOutgoing && !$0.usesFallbackAddress } && !configuredHostIsNumeric
            // Dopo un cambio di desktop del PC la connessione entrante torna prima di quella
            // uscente: l'indirizzo si mostra solo se i tentativi verso il nome falliscono.
            guard !byName, nameAttemptsFailing || configuredHostIsNumeric else { continue }
            // Preferibilmente IPv4, più leggibile.
            let hosts = trusted.compactMap(\.remoteHost)
            let host = hosts.first { if case .ipv4 = $0 { return true } else { return false } } ?? hosts.first
            if let host { addresses[machine.id] = Session.display(host) }
        }
        stateLock.lock()
        connectedSnapshot = machines
        addressSnapshot = addresses
        stateLock.unlock()
        onConnectionsChanged?()
    }

    /// Per i test: c'è una connessione uscente fidata, e se verso l'ultimo indirizzo noto.
    var trustedOutgoing: (exists: Bool, viaFallback: Bool) {
        queue.sync {
            let outgoing = peers.filter { $0.isOutgoing && $0.isTrusted && !$0.isClosed }
            return (!outgoing.isEmpty, outgoing.contains { $0.usesFallbackAddress })
        }
    }

    /// Indirizzo senza l'interfaccia (`%en0`) degli indirizzi IPv6 locali.
    static func display(_ host: NWEndpoint.Host) -> String {
        let text = "\(host)"
        return text.split(separator: "%").first.map(String.init) ?? text
    }

    // MARK: Appunti

    /// Pubblica il contenuto appena copiato sul Mac. Fino a 1 MB viaggia subito in linea;
    /// oltre viene annunciato e il PC lo ritira quando il controllo passa a lui.
    /// `activeMachine` è la macchina sotto controllo in questo momento, se c'è: in quel
    /// caso il passaggio è già avvenuto e l'annuncio va accompagnato da `MachineSwitched`.
    public func sendClipboard(_ payload: ClipboardPayload, activeMachine: UInt32? = nil) {
        queue.async { [self] in
            guard running else { return }
            guard payload.data.count <= ClipboardPayload.maxSize else {
                log.info("Clipboard not sent: \(payload.data.count / (1024 * 1024)) MB exceeds the 100 MB limit")
                return
            }
            // Solo i contenuti grandi vengono richiesti in seguito sul canale appunti; quelli
            // in linea partono subito e non serve trattenerli.
            localClipboard = payload.isInline ? nil : payload
            deliveredTo.removeAll()
            if payload.isInline {
                log.debug("Clipboard (\(payload.kind.rawValue), \(payload.data.count) bytes) sent inline")
                payload.inlinePackets().forEach { broadcast($0) }
            } else {
                log.debug("Clipboard (\(payload.kind.rawValue), \(payload.data.count) bytes) announced")
                announceClipboard()
                if let activeMachine { broadcast(Packet(type: .machineSwitched, des: activeMachine)) }
            }
        }
    }

    /// Da chiamare subito prima di `MachineSwitched`: se la macchina non ha ancora ritirato
    /// gli appunti grandi, l'annuncio viene ripetuto. PowerToys li ritira solo se l'annuncio
    /// è arrivato da meno di 30 secondi (`BIG_CLIPBOARD_DATA_TIMEOUT`).
    public func refreshClipboardOffer(for machineID: UInt32) {
        queue.async { [self] in
            guard running, let payload = localClipboard, !payload.isInline, !deliveredTo.contains(machineID) else { return }
            announceClipboard()
        }
    }

    private func announceClipboard() {
        broadcast(Packet(type: .clipboard, des: MachineID.all, machineName: configuration.localName))
    }

    private func startClipboardListener() {
        guard let port = configuration.clipboardListenPort, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let listener = try NWListener(using: Session.tcpParameters(), on: nwPort)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                guard self.clipboardAdmission.admit(pending: self.transfers.count, now: ProcessInfo.processInfo.systemUptime) else {
                    self.log.debug("Clipboard channel: connection from \(connection.endpoint) refused: too many connections")
                    connection.cancel()
                    return
                }
                self.log.debug("Clipboard channel: incoming connection from \(connection.endpoint)")
                self.startTransfer(connection, role: .serve(self.localClipboard))
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    self?.log.error("Clipboard listener on port \(port) failed: \(error)")
                }
            }
            listener.start(queue: queue)
            clipboardListener = listener
        } catch {
            log.error("Cannot open the clipboard listener on port \(port): \(error)")
        }
    }

    private func clipboardConnection(to machineID: UInt32) -> NWConnection? {
        let candidates = peers.filter { $0.isTrusted && !$0.isClosed && $0.remoteID == machineID }
        guard let host = candidates.compactMap(\.remoteHost).first
                ?? configuration.remoteHost.map({ NWEndpoint.Host($0) }),
              let port = NWEndpoint.Port(rawValue: configuration.basePort) else { return nil }
        return NWConnection(host: host, port: port, using: Session.tcpParameters())
    }

    private func pullClipboard(from machineID: UInt32) {
        guard pool[machineID] != nil, !pullsInProgress.contains(machineID),
              let connection = clipboardConnection(to: machineID) else { return }
        pullsInProgress.insert(machineID)
        log.debug("Clipboard channel: pulling data from \(pool[machineID]?.name ?? "?")")
        startTransfer(connection, role: .pull, pullingFrom: machineID)
    }

    private func pushClipboard(to machineID: UInt32) {
        guard let payload = localClipboard, pool[machineID] != nil,
              let connection = clipboardConnection(to: machineID) else { return }
        log.debug("Clipboard channel: sending data to \(pool[machineID]?.name ?? "?") on request")
        startTransfer(connection, role: .push(payload))
    }

    private func startTransfer(_ connection: NWConnection, role: ClipboardTransfer.Role, pullingFrom: UInt32? = nil) {
        let transfer = ClipboardTransfer(
            connection: connection, role: role, scheme: lastScheme, context: context, queue: queue,
            isKnownMachine: { [weak self] id, _ in self?.pool[id] != nil },
            completion: { [weak self] transfer, outcome in
                guard let self else { return }
                self.transfers.removeAll { $0 === transfer }
                if let pullingFrom { self.pullsInProgress.remove(pullingFrom) }
                switch outcome {
                case .received(let payload, let machineID, _):
                    self.receivedClipboard(payload, from: machineID)
                case .sent(let machineID, let bytes):
                    self.deliveredTo.insert(machineID)
                    self.log.debug("\(transfer.label): sent \(bytes) bytes")
                case .failed(let reason):
                    self.log.debug("\(transfer.label): \(reason)")
                }
            })
        transfers.append(transfer)
        transfer.start()
    }

    private func receivedClipboard(_ payload: ClipboardPayload, from machineID: UInt32) {
        guard let machine = pool[machineID] else { return }
        // PowerToys invia gli appunti in linea su tutti i socket verso la macchina: lo
        // stesso contenuto arriva due volte a distanza di millisecondi. I contenuti grandi
        // arrivano una volta sola e calcolarne l'impronta fermerebbe la coda.
        guard payload.data.count <= 16 * ClipboardPayload.inlineLimit else {
            onClipboardReceived?(payload, machine)
            return
        }
        var hasher = Hasher()
        hasher.combine(payload.kind)
        hasher.combine(payload.data)
        let digest = hasher.finalize()
        if let last = lastReceivedDigest, last.digest == digest, Date().timeIntervalSince(last.time) < 3 { return }
        lastReceivedDigest = (digest, Date())
        log.debug("Clipboard received from \(machine.name): \(payload.kind.rawValue), \(payload.data.count) bytes")
        onClipboardReceived?(payload, machine)
    }

    // MARK: Manutenzione

    private func tick() {
        guard running else { return }
        connectIfNeeded()
        // Connessioni mai arrivate alla fiducia (peer muto, chiave errata senza dati…).
        for peer in peers where !peer.isTrusted && Date().timeIntervalSince(peer.createdAt) > 15 {
            peer.close(.network("handshake not completed in time"))
        }
        if Date().timeIntervalSince(lastHeartbeat) >= configuration.heartbeatInterval {
            sendHeartbeat()
        }
    }

    private func sendHeartbeat() {
        lastHeartbeat = Date()
        broadcast(Packet(type: .heartbeat, des: MachineID.all, machineName: configuration.localName))
    }

    /// `Common.SendAwakeBeat`: al posto di un heartbeat, segnala alle altre macchine che
    /// qui c'è qualcuno al lavoro; chi lo riceve evita salvaschermo e stop
    /// (`Common.HumanBeingDetected`). Sicuro da qualsiasi thread.
    public func sendAwake() {
        queue.async { [self] in
            guard running else { return }
            lastHeartbeat = Date()
            broadcast(Packet(type: .awake, des: MachineID.all, machineName: configuration.localName))
        }
    }

    // MARK: Ricezione

    private func received(_ packet: Packet, from peer: PeerConnection) {
        guard !isDuplicate(packet) else { return }
        switch packet.type {
        case .hello:
            // `Receiver.ProcessPackage`: a Hello si risponde con un heartbeat.
            sendHeartbeat()
        case .clipboard:
            // `Receiver.cs`: il mittente ha negli appunti dati troppo grandi per l'invio in
            // linea. PowerToys li ritira al cambio macchina; qui si ritirano subito, così
            // sono già pronti quando si torna al Mac.
            pullClipboard(from: packet.src)
        case .clipboardAsk:
            // Il mittente non riesce a connettersi al nostro canale appunti e chiede che
            // i dati gli vengano spinti (`Clipboard.ConnectAndGetData`).
            if packet.des == configuration.machineID { pushClipboard(to: packet.src) }
        default:
            break
        }
        onPacket?(packet)
    }

    /// PowerToys invia lo stesso pacchetto su tutti i socket verso una macchina e il
    /// ricevente scarta i doppioni con una coda degli ultimi 50 Id (`Receiver.PreProcess`).
    private func isDuplicate(_ packet: Packet) -> Bool {
        if packet.type == .clipboardText || packet.type == .clipboardImage { return false }
        if recentIDs.contains(packet.id) { return true }
        recentIndex = (recentIndex + 1) % recentIDs.count
        recentIDs[recentIndex] = packet.id
        return false
    }
}
