import AppKit
import Foundation

/// Esegue VibraVid come sottoprocesso Python e alimenta la UI con i log,
/// segnalando i file scaricati man mano che compaiono nella cartella
/// di output.
@MainActor
final class VibraVidRunner: ObservableObject {

    enum Phase: Equatable {
        case idle
        case running
        case done(exit: Int32)
        case cancelled
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var log: String = ""
    @Published private(set) var currentCommand: [String] = []
    @Published private(set) var downloadedFiles: [URL] = []

    /// Destinazione scelta prima di avviare il download: se impostata, i file
    /// che arrivano finiscono lì invece che nella serie dedotta dal path.
    var pendingTarget: DownloadTarget?

    enum DownloadTarget: Equatable {
        case newSeries(title: String, season: Int)
        case newMovie(title: String)
        case appendTo(seriesID: UUID, season: Int)
    }

    /// Domanda che VibraVid sta ponendo in questo momento (nil = nessuna).
    /// Viene ricalcolata a ogni chunk di output; la UI ci si aggancia per
    /// mostrare un pannello di risposta invece del solo testo grezzo.
    @Published private(set) var pendingPrompt: PendingPrompt?

    /// Riga di stato leggibile ricavata dall'output: serve a raccontare cosa
    /// sta succedendo senza mostrare il terminale.
    @Published private(set) var statusLine: String = ""

    /// Percentuale 0…1 se l'output ne contiene una, altrimenti nil
    /// (avanzamento indeterminato).
    @Published private(set) var progress: Double?

    struct PendingPrompt: Equatable {
        var question: String
        /// Ultime righe prima del cursore: la domanda di VibraVid può essere su
        /// due righe e le istruzioni ("Press Enter…") stanno sopra.
        var context: String = ""
        var table: PromptTable?
        /// Insieme di suggerimenti rapidi cliccabili (es. "*", "q", "Invio").
        var quickReplies: [String]
        /// Elenco diviso in pagine ("[1-10 of 16]"): VibraVid mostra 10 righe
        /// alla volta e con Invio passa alla pagina dopo (dall'ultima torna
        /// alla prima). Gli indici delle altre pagine restano validi.
        var page: PageInfo? = nil
    }

    struct PageInfo: Equatable {
        var first: Int
        var last: Int
        var total: Int
        var hasMore: Bool { last < total }
    }

    struct PromptTable: Equatable {
        var headers: [String]
        var rows: [[String]]

        /// Alcune tabelle di VibraVid mettono l'indice in prima colonna
        /// (es. la selezione titoli): serve per il tap-to-send.
        var indexColumn: Int? {
            headers.firstIndex { h in
                let l = h.lowercased()
                return l == "index" || l == "id" || l == "#" || l == "n"
            }
        }
    }

    /// Notifica quando un nuovo file di download compare su disco.
    var onNewFile: ((URL) -> Void)?

    private let bridge: VibraVidBridge
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var watcher: DispatchSourceFileSystemObject?
    private var watchedFD: Int32 = -1
    private var snapshot: Set<String> = []

    /// Attesa dopo l'ultimo chunk prima di dichiarare l'output "fermo" e
    /// interpretarlo come prompt: rich stampa il prompt e non manda a capo.
    private static let promptQuietMillis: UInt64 = 350
    private var promptTask: Task<Void, Never>?

    /// Il log completo cresce dentro `logBuffer` e viene ribaltato in `log`
    /// (osservato dalla UI) al massimo `logFlushHz` volte al secondo: senza
    /// questo, l'output di VibraVid a raffica manda in stallo il main thread.
    private var logBuffer: String = ""
    private var flushScheduled = false
    private static let logMaxChars = 60_000
    private static let logFlushMillis: UInt64 = 120

    init(bridge: VibraVidBridge) {
        self.bridge = bridge
    }

    var isRunning: Bool { phase == .running }

    // MARK: - API

    /// Avvia una ricerca su un sito specifico. Tutto il resto (scelta titolo,
    /// stagione, episodi, tracce) viene gestito interattivamente dai prompt
    /// che l'utente vede nel pannello sopra la console.
    /// `audio` e `subtitle` sono filtri di VibraVid ("ita|it", "all", "false" per
    /// escludere); se nil si usano quelli di config.toml.
    func searchAndDownload(query: String, siteName: String, audio: String?, subtitle: String?) {
        var args = ["-i", siteName, "-s", query] + closeConsoleArgs()
        if let audio, !audio.isEmpty { args += ["-sa", audio] }
        if let subtitle, !subtitle.isEmpty { args += ["-ss", subtitle] }
        launch(args: args)
    }

    /// `--close-console` è un'opzione "persistente" per VibraVid: quando c'è,
    /// salva su disco tutta la configurazione, compresi i filtri `-sa/-ss` di
    /// questa sola esecuzione, che diventerebbero i nuovi predefiniti. Il
    /// default del file è già `true`, quindi lo passiamo solo se serve.
    private func closeConsoleArgs() -> [String] {
        bridge.configBool("DEFAULT", "close_console", default: true) ? [] : ["--close-console", "true"]
    }

    /// Ricerca globale su tutti i siti (categoria opzionale). Anche qui le
    /// scelte successive avvengono via prompt.
    func globalSearch(query: String, category: Int?) {
        var args = ["-s", query, "--global"] + closeConsoleArgs()
        if let category { args += ["--category", "\(category)"] }
        launch(args: args)
    }

    /// Download diretto da URL (MP4/HLS/DASH/ISM), con eventuali header e
    /// chiavi DRM.
    func directDownload(
        url: String,
        output: String?,
        headers: [String],
        licenseURL: String?,
        licenseHeaders: [String],
        keys: [String],
        drm: String
    ) {
        var args = ["--down", url, "--drm", drm] + closeConsoleArgs()
        if let output, !output.isEmpty { args += ["-o", output] }
        for h in headers where !h.isEmpty { args += ["--headers", h] }
        if let licenseURL, !licenseURL.isEmpty { args += ["--license-url", licenseURL] }
        for h in licenseHeaders where !h.isEmpty { args += ["--license-headers", h] }
        for k in keys where !k.isEmpty { args += ["--key", k] }
        launch(args: args)
    }

    func cancel() {
        process?.terminate()
        stopWatcher()
        stdinHandle = nil
        promptTask?.cancel()
        pendingPrompt = nil
        phase = .cancelled
    }

    func clearLog() { log = ""; logBuffer = "" }

    /// Invia una riga di testo allo stdin del processo Python. Serve a
    /// rispondere ai prompt interattivi di VibraVid (scelta episodio, scelta
    /// titolo nella ricerca globale, ecc.).
    func send(_ text: String) {
        guard isRunning, let handle = stdinHandle else { return }
        let payload = (text + "\n").data(using: .utf8) ?? Data()
        do {
            try handle.write(contentsOf: payload)
            append("› \(text)\n")
            pendingPrompt = nil     // il prompt corrente è stato risposto
        } catch {
            append("⚠ impossibile inviare input: \(error.localizedDescription)\n")
        }
    }

    // MARK: - Esecuzione

    private func launch(args: [String]) {
        guard !isRunning else {
            append("⚠ Un download è già in corso. Annulla prima di lanciarne un altro.\n")
            return
        }
        guard bridge.isInstalled else {
            phase = .failed("VibraVid non trovato in \(bridge.installDir.path).\n"
                + "Verifica il percorso in Impostazioni.")
            return
        }

        downloadedFiles = []
        pendingPrompt = nil
        statusLine = "Avvio…"
        progress = nil
        snapshot = enumerateCurrentFiles()
        startWatcher()

        let p = Process()
        p.executableURL = bridge.pythonPath
        p.currentDirectoryURL = bridge.installDir
        // --plain-progress: senza un terminale VibraVid non disegna le barre, con
        // questo stampa righe di avanzamento ("Vid … 54% … ETA 00:02") che leggiamo.
        p.arguments = [bridge.entryPoint.path] + args + ["--plain-progress"]

        // PYTHONUNBUFFERED forza i log a comparire riga per riga invece di
        // arrivare a blocchi solo alla fine.
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PATH"] = Self.searchPath(base: env["PATH"])
        env["FORCE_COLOR"] = "0"       // rich non stampa sequenze ANSI
        env["NO_COLOR"] = "1"
        // Senza terminale rich userebbe 80 colonne e spezzerebbe le righe lunghe
        // della tabella in più righe: con 200 stanno su una riga sola.
        env["COLUMNS"] = "200"
        p.environment = env

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        // stdin collegato a una pipe: senza questo qualunque Prompt.ask di
        // rich riceverebbe EOF e crasherebbe il processo.
        let inPipe = Pipe()
        p.standardInput = inPipe
        stdinHandle = inPipe.fileHandleForWriting

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            let clean = Self.stripANSI(text)
            Task { @MainActor [weak self] in self?.append(clean) }
        }

        currentCommand = ["python", "manual.py"] + args
        append("$ python manual.py \(args.joined(separator: " "))\n\n")

        do {
            try p.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            phase = .failed(error.localizedDescription)
            stopWatcher()
            return
        }
        process = p
        phase = .running

        p.terminationHandler = { [weak self] proc in
            Task { @MainActor [weak self] in
                guard let self else { return }
                pipe.fileHandleForReading.readabilityHandler = nil
                try? inPipe.fileHandleForWriting.close()
                self.stdinHandle = nil
                self.stopWatcher()
                // Ultima scansione: cattura anche i file scritti dopo l'ultima notifica.
                self.detectNewFiles()
                if self.phase != .cancelled {
                    self.phase = .done(exit: proc.terminationStatus)
                }
                self.process = nil
                NSSound(named: NSSound.Name("Glass"))?.play()
            }
        }
    }

    private func append(_ text: String) {
        logBuffer += text
        // Limita a un tail: la UI mostra solo le ultime righe utili, altrimenti
        // rendere 300k caratteri di Text blocca il main thread.
        if logBuffer.count > Self.logMaxChars {
            logBuffer = String(logBuffer.suffix(Self.logMaxChars))
        }
        scheduleFlush()
        scheduleprompt()
    }

    /// Ribalta il buffer sulla property osservata dalla vista al massimo ogni
    /// `logFlushMillis`. Un flush finale scatta a inizio pausa, così l'ultima
    /// riga non resta indietro.
    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.logFlushMillis * 1_000_000)
            await MainActor.run {
                guard let self else { return }
                self.flushScheduled = false
                if self.log != self.logBuffer { self.log = self.logBuffer }
                self.updateDerivedState()
            }
        }
    }

    /// Ricava dal coda dell'output le informazioni che l'interfaccia mostra
    /// al posto del terminale: cosa sta facendo e a che punto è.
    private func updateDerivedState() {
        let tail = String(logBuffer.suffix(4_000))
        if let pct = Self.parsePercent(tail) { progress = pct }
        if let status = Self.parseStatus(tail) { statusLine = status }
    }

    /// Ultima percentuale trovata nel testo (le barre di rich la stampano).
    nonisolated static func parsePercent(_ text: String) -> Double? {
        var last: Double?
        var search = text[...]
        while let r = search.range(of: #"(\d{1,3})\s?%"#, options: .regularExpression) {
            let digits = search[r].filter(\.isNumber)
            if let n = Double(digits), n <= 100 { last = n / 100 }
            search = search[r.upperBound...]
        }
        return last
    }

    /// Ultima riga "raccontabile": scarta banner ASCII, cornici di tabella,
    /// righe di sole percentuali e l'eco dei comandi.
    nonisolated static func parseStatus(_ text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        for raw in lines.reversed() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let friendly = friendlyStatus(for: line) { return friendly }
            guard line.count > 4, line.count < 160 else { continue }
            if line.hasPrefix("$") || line.hasPrefix("›") { continue }
            // Scarta righe fatte quasi solo di simboli (arte ASCII, cornici).
            let letters = line.filter { $0.isLetter }.count
            guard Double(letters) / Double(line.count) > 0.45 else { continue }
            return line
        }
        return nil
    }

    /// Traduce le righe di avanzamento di VibraVid in una frase per chi non
    /// legge i log: "Vid [H.264] 480p 1.1 Mbps  54%  80.1M / 146.4M  24M/s  ETA 00:02".
    nonisolated static func friendlyStatus(for line: String) -> String? {
        let l = line.trimmingCharacters(in: .whitespaces)
        let speed = l.range(of: #"[0-9.]+[KMG]/s"#, options: .regularExpression).map { String(l[$0]) }
        let eta = l.range(of: #"ETA\s+[0-9:]+"#, options: .regularExpression)
            .map { String(l[$0]).replacingOccurrences(of: "ETA", with: "").trimmingCharacters(in: .whitespaces) }
        func tail() -> String {
            [speed, eta.map { "ne mancano \($0)" }].compactMap { $0 }.joined(separator: " · ")
        }
        if l.hasPrefix("Vid ") { return "Scarico il video" + (tail().isEmpty ? "…" : " — \(tail())") }
        if l.hasPrefix("Aud ") { return "Scarico l'audio" + (tail().isEmpty ? "…" : " — \(tail())") }
        if l.hasPrefix("Sub ") { return "Scarico i sottotitoli…" }
        if l.contains("Join media") || l.hasPrefix("Merging") { return "Unisco video, audio e sottotitoli…" }
        return nil
    }

    /// Riporta il runner allo stato iniziale per una nuova ricerca.
    func reset() {
        guard !isRunning else { return }
        phase = .idle
        log = ""
        logBuffer = ""
        statusLine = ""
        progress = nil
        pendingPrompt = nil
        downloadedFiles = []
        currentCommand = []
    }

    /// Debounce: ogni volta che arriva output nuovo si azzera l'attesa. Se
    /// per `promptQuietMillis` non succede nulla e l'ultima riga sembra un
    /// prompt (finisce con :, ?, > senza andare a capo), lo pubblichiamo.
    private func scheduleprompt() {
        promptTask?.cancel()
        promptTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.promptQuietMillis * 1_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.detectPrompt() }
        }
    }

    private func detectPrompt() {
        guard isRunning else { pendingPrompt = nil; return }
        // Analizziamo solo le ultime 8k caratteri: le tabelle e i prompt sono
        // sempre alla fine, e su questo taglio il parser scala anche con log
        // molto lunghi.
        let tail = logBuffer.count > 8_000
            ? String(logBuffer.suffix(8_000))
            : logBuffer
        guard let question = Self.trailingPrompt(in: tail) else {
            pendingPrompt = nil
            return
        }
        let table = Self.parseTable(in: tail)
        let context = Self.promptContext(in: tail)
        let quick = Self.quickReplies(for: context)
        let new = PendingPrompt(question: question, context: context,
                                table: table, quickReplies: quick,
                                page: Self.pageInfo(in: tail))
        if new != pendingPrompt { pendingPrompt = new }
    }

    // MARK: Detection

    /// L'ultima "riga" del log senza \n finale è un candidato prompt: rich
    /// lo scrive con `input(prompt)` che non chiude la riga.
    nonisolated static func trailingPrompt(in log: String) -> String? {
        guard !log.isEmpty, log.last != "\n" else { return nil }
        let lastLine = log.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let trimmed = lastLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // Un prompt tipico finisce con : ? > oppure con "]" (choices di rich).
        let endings: Set<Character> = [":", "?", ">", "]"]
        let last = trimmed.last!
        guard endings.contains(last) || trimmed.lowercased().contains("press enter") else {
            return nil
        }
        return trimmed
    }

    /// Le ultime righe di testo prima del cursore, unite: in VibraVid 1.5 la
    /// domanda occupa due righe ("Insert media index '1', '*'…" / "'3-*' to
    /// download from… :") e sopra c'è "Press Enter for next page, 'q' to quit.".
    nonisolated static func promptContext(in log: String, lines count: Int = 3) -> String {
        log.split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(count)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
    }

    /// L'indicatore di pagina che VibraVid stampa sotto la tabella,
    /// es. "[11-16 of 16]". Si cerca solo nelle ultime righe, per non
    /// prendere quello di una tabella precedente.
    nonisolated static func pageInfo(in log: String) -> PageInfo? {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: true).suffix(8)
        let pattern = try! Regex(#"\[(\d+)-(\d+) of (\d+)\]"#)
        for line in lines.reversed() {
            if let m = line.firstMatch(of: pattern),
               let a = m.output[1].substring.flatMap({ Int($0) }),
               let b = m.output[2].substring.flatMap({ Int($0) }),
               let n = m.output[3].substring.flatMap({ Int($0) }), n > 0 {
                return PageInfo(first: a, last: b, total: n)
            }
        }
        return nil
    }

    nonisolated static func quickReplies(for question: String) -> [String] {
        let q = question.lowercased()
        var replies: [String] = []
        if q.contains("to download all") || q.contains("'*'")      { replies += ["*"] }
        if q.contains("press enter")                                { replies += ["Invio"] }
        if q.contains("'q'") || q.contains("q to quit")             { replies += ["q"] }
        return replies
    }

    // nonisolated: le usano le funzioni di parsing, che girano fuori dal
    // main actor sul thread di lettura della pipe.
    private nonisolated static let boxTop: Set<Character> = ["┌", "╭", "┏", "╔"]
    private nonisolated static let boxBottom: Set<Character> = ["└", "╰", "┗", "╚"]
    private nonisolated static let boxSeparators: Set<Character> = ["│", "┃", "|"]
    private nonisolated static let boxFillers = "─━═┃│|├┤┣┫╞╡╪┼┿╫╪+-"

    /// Cerca l'ultima tabella nel log e la trasforma in righe/colonne.
    /// Tollera i riquadri di rich (`│`/`┃`) e le tabelle ASCII con `|`.
    nonisolated static func parseTable(in log: String) -> PromptTable? {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(120).map(String.init)

        // Delimita la tabella: preferisce i bordi disegnati, ma se mancano
        // (tabelle ASCII senza cornice) prende il blocco contiguo di righe
        // che contengono separatori.
        let bounds = tableBounds(in: lines)
        guard let (start, end) = bounds, end > start else { return nil }

        var rawRows: [[String]] = []
        for i in start...end {
            let line = lines[i]
            guard line.contains(where: { boxSeparators.contains($0) }) else { continue }
            // Righe di sole decorazioni orizzontali: non sono dati.
            let isRule = line.allSatisfy { c in
                c.isWhitespace || boxFillers.contains(c)
                    || boxTop.contains(c) || boxBottom.contains(c)
            }
            if isRule { continue }
            if let cells = splitCells(line) { rawRows.append(cells) }
        }

        guard rawRows.count >= 2 else { return nil }
        let headers = rawRows[0]
        let width = headers.count
        guard width > 0 else { return nil }

        // Quando una cella è troppo lunga rich la manda a capo dentro la tabella:
        // la riga successiva ha l'indice vuoto e porta solo il resto del testo.
        // Va riattaccata alla riga precedente, non trattata come riga nuova.
        rawRows = mergeWrappedRows(rawRows, width: width)

        // Le righe con celle vuote NON vanno scartate: si normalizzano alla
        // larghezza dell'intestazione. Prima venivano perse in silenzio, e
        // un titolo senza anno o senza lingua semplicemente spariva.
        let body: [[String]] = rawRows.dropFirst().map { row in
            if row.count == width { return row }
            if row.count > width { return Array(row.prefix(width)) }
            return row + Array(repeating: "", count: width - row.count)
        }
        guard !body.isEmpty else { return nil }
        return PromptTable(headers: headers, rows: body)
    }

    /// Riattacca le righe di continuazione (prima cella vuota) alla precedente.
    private nonisolated static func mergeWrappedRows(_ rows: [[String]], width: Int) -> [[String]] {
        var merged: [[String]] = []
        for (i, row) in rows.enumerated() {
            let padded = row.count < width ? row + Array(repeating: "", count: width - row.count) : row
            let isContinuation = i > 0 && (padded.first ?? "").isEmpty && !merged.isEmpty
            if isContinuation {
                var prev = merged.removeLast()
                for c in 0..<min(width, padded.count) where !padded[c].isEmpty {
                    prev[c] = prev[c].isEmpty ? padded[c] : prev[c] + " " + padded[c]
                }
                merged.append(prev)
            } else {
                merged.append(padded)
            }
        }
        return merged
    }

    /// Indici della prima e ultima riga della tabella più recente.
    private nonisolated static func tableBounds(in lines: [String]) -> (Int, Int)? {
        if let bottom = lines.lastIndex(where: { l in l.contains(where: { boxBottom.contains($0) }) }),
           let top = lines[..<bottom].lastIndex(where: { l in l.contains(where: { boxTop.contains($0) }) }) {
            return (top + 1, bottom - 1)
        }
        // Nessuna cornice: si prende l'ultimo blocco contiguo con separatori.
        guard let last = lines.lastIndex(where: { l in
            l.contains(where: { boxSeparators.contains($0) })
        }) else { return nil }
        var first = last
        while first > 0,
              lines[first - 1].contains(where: { boxSeparators.contains($0) }) {
            first -= 1
        }
        return first < last ? (first, last) : nil
    }

    /// Divide una riga in celle preservando quelle vuote all'interno, e
    /// togliendo solo i vuoti generati dai bordi esterni.
    private nonisolated static func splitCells(_ line: String) -> [String]? {
        var cells = line
            .split(omittingEmptySubsequences: false,
                   whereSeparator: { boxSeparators.contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // Il primo e l'ultimo pezzo sono vuoti quando la riga inizia e finisce
        // con un separatore: sono i bordi, non colonne.
        if cells.first?.isEmpty == true { cells.removeFirst() }
        if cells.last?.isEmpty == true { cells.removeLast() }
        let meaningful = cells.contains { !$0.isEmpty }
        return meaningful ? cells : nil
    }

    /// Un'app avviata dal Dock non eredita il PATH della shell: senza
    /// `/opt/homebrew/bin` VibraVid non trova ffmpeg e si ferma subito con
    /// "Missing required dependency: FFmpeg" (nessuna ricerca, nessun log).
    /// Si antepongono quindi le cartelle dove ffmpeg di solito sta, compresa
    /// quella scelta dall'utente in Conversione → "Indica dov'è ffmpeg".
    static func searchPath(base: String?) -> String {
        var dirs: [String] = []
        if let ff = Converter.ffmpeg {
            dirs.append((ff as NSString).deletingLastPathComponent)
        }
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        let current = (base ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":").map(String.init)
        var seen = Set<String>(), out: [String] = []
        for d in dirs + current where !d.isEmpty && seen.insert(d).inserted { out.append(d) }
        return out.joined(separator: ":")
    }

    /// Rimuove i codici ANSI residui che rich stampa in alcuni contesti anche
    /// con NO_COLOR (es. sequenze di posizionamento cursore).
    nonisolated static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: #"\x1B\[[0-9;?]*[a-zA-Z]"#, with: "",
                               options: .regularExpression)
    }

    // MARK: - Rilevamento file scaricati

    /// Include solo i file "finali" di VibraVid, non i segmenti temporanei che
    /// scrive durante lo streaming HLS/DASH: quelli stanno in cartelle
    /// `*_hls_temp` / `*_dash_temp` o hanno nomi tipo `seg_00001.ts`.
    private func enumerateCurrentFiles() -> Set<String> {
        var out: Set<String> = []
        let root = bridge.downloadRoot
        guard let en = FileManager.default.enumerator(at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]) else { return out }
        for case let url as URL in en
            where VideoTypes.isVideo(url) && !Self.isTemporaryDownloadArtifact(url) {
            out.insert(url.path)
        }
        return out
    }

    /// Riconosce i file intermedi che non devono mai entrare in libreria.
    nonisolated static func isTemporaryDownloadArtifact(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        // Cartelle temporanee di VibraVid: contengono la parola chiave nel path
        // (es. "Coulda Shoulda S03E01_hls_temp/v_1920x1080/seg_00001.ts").
        if path.contains("_hls_temp") || path.contains("_dash_temp")
            || path.contains(".tmp/") || path.contains("/tmp/") {
            return true
        }
        // Nomi di segmento: chunk-…, seg_00000, init.mp4 di un manifest.
        let name = url.lastPathComponent.lowercased()
        if name.hasPrefix("seg_") || name.hasPrefix("segment") || name.hasPrefix("chunk-")
            || name == "init.mp4" || name == "init.m4s" || name.hasSuffix(".m4s") {
            return true
        }
        return false
    }

    private func startWatcher() {
        stopWatcher()
        let root = bridge.downloadRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        watchedFD = open(root.path, O_EVTONLY)
        guard watchedFD >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: watchedFD,
            eventMask: [.write, .extend, .rename],
            queue: .main)
        src.setEventHandler { [weak self] in self?.detectNewFiles() }
        src.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.watchedFD >= 0 { close(self.watchedFD); self.watchedFD = -1 }
        }
        src.resume()
        watcher = src
    }

    private func stopWatcher() {
        watcher?.cancel()
        watcher = nil
    }

    /// Confronta lo stato attuale della cartella con lo snapshot iniziale:
    /// tutto ciò che non c'era prima e supera i 200 KB è un nuovo download.
    private func detectNewFiles() {
        let current = enumerateCurrentFiles()
        let fresh = current.subtracting(snapshot)
        guard !fresh.isEmpty else { return }
        for path in fresh {
            let url = URL(fileURLWithPath: path)
            // Doppia difesa: enumerateCurrentFiles già li filtra, ma se il
            // watcher restituisce percorsi al volo li controlliamo qui.
            guard !Self.isTemporaryDownloadArtifact(url) else {
                snapshot.insert(path)
                continue
            }
            let attrs = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
            let size = (attrs[.size] as? Int) ?? 0
            guard size > 200_000 else { continue }
            snapshot.insert(path)
            if !downloadedFiles.contains(url) {
                downloadedFiles.append(url)
                onNewFile?(url)
                append("\n📥 nuovo file: \(url.lastPathComponent)\n")
            }
        }
    }
}
