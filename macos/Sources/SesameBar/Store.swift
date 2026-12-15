import AppKit
import Foundation
import Observation

/// Un site enregistré dans ~/.sesame/sites.json (jamais de secret ici : ils sont dans le Trousseau).
struct Site: Identifiable, Equatable {
    var id: String
    var domain: String
    var loginUrl: String
    var policy: String       // ask | always | revoked
    var note: String?
    var lastUsed: Date?
    /// google | apple | microsoft | github : le site se connecte par ce fournisseur, sans mot de passe ni Trousseau.
    var authProvider: String? = nil
    /// E-mail du compte à choisir chez le fournisseur.
    var account: String? = nil
}

/// Une lecture du Trousseau qui attend l'utilisateur (voir Store.pollKeychainWaiting).
struct KeychainWaiting: Equatable {
    var site: String
    var since: Date
    var waitSec: Double
}

/// Une ligne du journal ~/.sesame/journal.jsonl.
struct Event: Identifiable, Equatable {
    var id: String
    var ts: Date
    var site: String?
    var action: String
    var caller: String?
    var result: String?
    var detail: String?
}

/// Une carte du coffre de l'atelier : jamais de numéro, seulement le libellé, les plafonds et ce qui reste.
struct CardInfo: Identifiable, Equatable {
    var id: String
    var label: String
    var perPayment: Double
    var perMonth: Double
    var left: Double
    var rule: String
    var domains: [String]
}

/// Lit et modifie les fichiers de Sésame, exactement comme la CLI : mêmes chemins, même Trousseau, même journal.
@Observable
final class Store {
    var sites: [Site] = []
    var events: [Event] = []
    var locked = false
    var chromeUp = false
    var extensionStatus = ExtensionStatus()
    /// État de la connexion à Claude Desktop / Claude Code (voir ClaudeConnect). `claudeStatusChecked` évite
    /// d'afficher un diagnostic « pas connecté » avant la toute première sonde.
    var claudeStatus = ClaudeConnect.Status()
    var claudeStatusChecked = false
    var lastError: String?
    /// Cartes du coffre de l'atelier (lues par ssh, lecture seule) ; `cardsState` : nil = lues, sinon message.
    var cards: [CardInfo] = []
    var cardsState: String? = t("cards_loading")
    private var cardsReading = false
    /// Après « Ajouter une carte » / « Modifier » : ce que le Mac a lancé sur l'atelier (aucun chiffre de carte ne passe par ici).
    var cardsRequest: String?
    /// Sites dont l'élément Trousseau n'appartient pas à l'assistant (créés avant 0.5.1, ou par une autre
    /// application) : `migrateKeychain` les corrige. Voir checkMigration.
    var sitesToMigrate: [String] = []
    var migrating = false
    var migrationReport: String?
    /// Une lecture du Trousseau attend une réponse de l'utilisateur (marqueur ~/.sesame/keychain-waiting.json
    /// écrit par src/keychain.js) : rangée dans le panneau, point sur l'icône, notification déjà envoyée.
    var keychainWaiting: KeychainWaiting?
    /// Questions en attente d'une réponse de l'utilisateur (fenêtre flottante + rangée dans le panneau).
    var asks: [AccessRequest] = []

    let home: URL
    private var raw: [String: Any] = [:]
    private var timer: Timer?
    private var heartbeatTimer: DispatchSourceTimer?
    private let service = ProcessInfo.processInfo.environment["SESAME_KEYCHAIN_SERVICE"] ?? "sesame"
    private var shownRequests: Set<String> = []
    private var asksWatcher: DispatchSourceFileSystemObject?

    init() {
        let env = ProcessInfo.processInfo.environment["SESAME_HOME"]
        home = URL(fileURLWithPath: env ?? (NSHomeDirectory() + "/.sesame"))
    }

    var sitesFile: URL { home.appendingPathComponent("sites.json") }
    var journalFile: URL { home.appendingPathComponent("journal.jsonl") }
    var lockFile: URL { home.appendingPathComponent("LOCKED") }
    var chromeProfile: URL { home.appendingPathComponent("chrome-profile") }
    var requestsDir: URL { home.appendingPathComponent("requests") }
    var asksDir: URL { home.appendingPathComponent("asks") }
    var aliveFile: URL { home.appendingPathComponent("bar.alive") }
    var onboardedFile: URL { home.appendingPathComponent("onboarded") }
    var keychainWaitingFile: URL { home.appendingPathComponent("keychain-waiting.json") }

    func start() {
        reload()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.reload() }
        RunLoop.main.add(timer!, forMode: .common)
        // Le battement de cœur vit sur sa propre file : un appel `security` un peu long sur le thread principal
        // ne doit pas faire croire au serveur que l'app a disparu.
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now(), repeating: 2)
        let alive = aliveFile, homeDir = home
        t.setEventHandler {
            try? FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? "\(ProcessInfo.processInfo.processIdentifier)\n".write(to: alive, atomically: true, encoding: .utf8)
        }
        t.resume()
        heartbeatTimer = t
        watchAsks()
        checkFirstRun()
    }

    /// Une question déposée par le serveur doit apparaître tout de suite, pas au prochain tour de la
    /// minuterie : on surveille le dossier ~/.sesame/asks lui-même.
    private func watchAsks() {
        try? FileManager.default.createDirectory(at: asksDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(asksDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write], queue: DispatchQueue.main)
        src.setEventHandler { [weak self] in self?.pollAsks() }
        src.setCancelHandler { close(fd) }
        src.resume()
        asksWatcher = src
    }

    // MARK: lecture

    func reload() {
        locked = FileManager.default.fileExists(atPath: lockFile.path)
        _ = loadSites()
        loadJournal()
        checkChrome()
        pollRequests()
        pollAsks()
        pollKeychainWaiting()
        tick += 1
        if tick % 3 == 1 { refreshExtension() }   // toutes les 6 s : la sonde peut attendre jusqu'à une seconde
        if tick % 5 == 2 { refreshClaudeStatus() } // toutes les 10 s : lit deux fichiers et lance `claude mcp list`
        if tick % 10 == 2 { checkMigration() }    // toutes les 20 s : la sonde de l'assistant coûte quelques ms par site
    }

    private var tick = 0
    private var probing = false
    private var claudeProbing = false
    private var checkingMigration = false
    private var onboardingChecked = false

    /// Première ouverture (marqueur ~/.sesame/onboarded absent) : propose l'accueil en trois écrans, une
    /// fois l'icône de la barre des menus en place. Voir Windows.showOnboarding.
    func checkFirstRun() {
        guard !onboardingChecked else { return }
        onboardingChecked = true
        guard !FileManager.default.fileExists(atPath: onboardedFile.path) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            Windows.shared.showOnboarding(store: self)
        }
    }

    func markOnboarded() {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? "\(ISO8601DateFormatter().string(from: Date()))\n".write(to: onboardedFile, atomically: true, encoding: .utf8)
    }

    /// Sonde la connexion à Claude Desktop / Claude Code hors du thread principal (fichiers + `claude mcp list`).
    func refreshClaudeStatus() {
        if claudeProbing { return }
        claudeProbing = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let st = ClaudeConnect.probe()
            DispatchQueue.main.async {
                guard let self else { return }
                self.claudeProbing = false
                self.claudeStatusChecked = true
                if st != self.claudeStatus { self.claudeStatus = st }
            }
        }
    }

    /// Lit la liste des cartes du coffre de l'atelier : libellés et plafonds seulement, jamais un chiffre de carte.
    func refreshCards() {
        if cardsReading { return }
        cardsReading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", "ssh -o BatchMode=yes atelier 'python3 ~/workspace/fil-rouge/serveur/sesame/client.py cartes'"]
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            var parsed: [CardInfo]?
            if (try? p.run()) != nil {
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if p.terminationStatus == 0,
                   let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   (o["ok"] as? Bool) == true, let arr = o["cartes"] as? [[String: Any]] {
                    parsed = arr.map { c in
                        CardInfo(id: c["carte"] as? String ?? "?", label: c["libelle"] as? String ?? "",
                                 perPayment: (c["plafond_paiement"] as? Double) ?? 0, perMonth: (c["plafond_mois"] as? Double) ?? 0,
                                 left: (c["reste_mois"] as? Double) ?? 0, rule: c["regle"] as? String ?? "automatique",
                                 domains: c["domaines"] as? [String] ?? [])
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.cardsReading = false
                if let parsed { self.cards = parsed; self.cardsState = parsed.isEmpty ? t("cards_none") : nil }
                else { self.cardsState = t("cards_unreachable") }
            }
        }
    }

    /// Fait arriver la fiche « nouvelle carte » (name == nil) ou « réglages de la carte <name> » sur l'iPhone de Sam.
    /// Le Mac ne saisit jamais un numéro : il lance seulement `client.py demander-carte` sur l'atelier, détaché (la fiche
    /// reste ouverte quinze minutes ; le pont de l'atelier porte la réponse signée Face ID au coffre).
    func askCardOnPhone(_ name: String?) {
        let safe = (name ?? "").filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let args = safe.isEmpty ? "" : " \(safe) --modifier"
        cardsRequest = t("cards_request_sending")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", "ssh -o BatchMode=yes atelier 'cd ~/workspace/fil-rouge/serveur/sesame && nohup python3 client.py demander-carte\(args) >/dev/null 2>&1 & sleep 2; echo lance'"]
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            var ok = false
            if (try? p.run()) != nil {
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                ok = p.terminationStatus == 0 && String(data: data, encoding: .utf8)?.contains("lance") == true
            }
            DispatchQueue.main.async {
                self?.cardsRequest = ok ? t("cards_request_sent") : t("cards_unreachable")
                if ok { DispatchQueue.main.asyncAfter(deadline: .now() + 60) { self?.refreshCards() } }
            }
        }
    }

    /// Sonde l'extension Chrome hors du thread principal (manifeste, pont, extension).
    func refreshExtension() {
        if probing { return }
        probing = true
        let sock = home.appendingPathComponent("bridge.sock").path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let st = ChromeExtension.probe(socketPath: sock)
            DispatchQueue.main.async {
                guard let self else { return }
                self.probing = false
                if st != self.extensionStatus { self.extensionStatus = st }
            }
        }
    }

    /// Marqueur d'attente du Trousseau : présent tant qu'une lecture attend une réponse (src/keychain.js le
    /// retire dès la réponse ou le délai). Un marqueur plus vieux que son délai + 15 s est un orphelin : effacé.
    private func pollKeychainWaiting() {
        guard let d = try? Data(contentsOf: keychainWaitingFile),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let site = o["site"] as? String else {
            if keychainWaiting != nil { keychainWaiting = nil }
            return
        }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ts = (o["ts"] as? String).flatMap { iso.date(from: $0) } ?? Date()
        let wait = (o["waitSec"] as? Double) ?? 45
        if Date().timeIntervalSince(ts) > wait + 15 {
            try? FileManager.default.removeItem(at: keychainWaitingFile)
            if keychainWaiting != nil { keychainWaiting = nil }
            return
        }
        let w = KeychainWaiting(site: site, since: ts, waitSec: wait)
        if keychainWaiting != w { keychainWaiting = w }
    }

    /// Ramène la fenêtre du Trousseau (SecurityAgent) devant, si elle existe : c'est elle que l'utilisateur
    /// ne trouvait pas (derrière les autres fenêtres, ou sur un autre bureau).
    func revealKeychainDialog() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "tell application \"System Events\" to set frontmost of process \"SecurityAgent\" to true"]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try? p.run()
    }

    /// Sites dont l'élément Trousseau ne se relit pas en silence par l'assistant TEL QU'IL EST SIGNÉ
    /// AUJOURD'HUI : c'est la commande `probe` de l'assistant qui le dit (aucune fenêtre, quelques ms par
    /// site). `dump-keychain` ne montrait que des chemins, pas la signature, et classait à tort « migré » un
    /// élément créé par une version ad hoc — la fenêtre invisible du 28/09. Sans assistant embarqué, rien à
    /// migrer (les lectures ne sont de toute façon jamais silencieuses).
    func checkMigration() {
        guard let helper = keychainHelperPath else { if !sitesToMigrate.isEmpty { sitesToMigrate = [] }; return }
        if checkingMigration { return }
        checkingMigration = true
        let keys = sites.filter { $0.authProvider == nil }.map { $0.id }   // un site fournisseur n'a aucun secret à migrer
        let svc = service
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let need = Store.sitesNeedingMigration(keys, service: svc, helperPath: helper)
            DispatchQueue.main.async {
                guard let self else { return }
                self.checkingMigration = false
                if self.sitesToMigrate != need { self.sitesToMigrate = need }
            }
        }
    }

    /// Même détection que `trustedAppsByAccount` côté CLI (src/keychain.js) : un compte est de confiance
    /// pour l'assistant seulement si sa PREMIÈRE entrée d'accès (`decrypt`, juste après « access: ») porte
    /// « applications (N>0) » ET que le chemin de l'assistant apparaît dans cette même entrée. Vérifié sur
    /// un Trousseau réel : un élément créé par l'assistant (SecItemAdd, sans ACL explicite) a en entrée 0
    /// « applications (1): <chemin de l'assistant> (OK) » ; un élément créé par l'ancien outil
    /// (`security … -T ""`) a en entrée 0 « applications (0): » (partition `apple-tool:` en entrée 3, pas
    /// visible ici) — les deux cas sont donc déjà distingués par le premier « applications (N) » rencontré,
    /// pas besoin de chercher spécifiquement la partition. Comparaison en NFC des deux côtés : `dump-keychain`
    /// rend les chemins accentués en NFD (« é » décomposé), alors que le dépôt s'appelle « Sésame ».
    private static func sitesNeedingMigration(_ keys: [String], service: String, helperPath: String) -> [String] {
        guard !keys.isEmpty else { return [] }
        // Sonde de l'assistant (0.6.3+) : 0 silencieux, 3 fenêtre nécessaire, 44 absent, 1 = commande inconnue.
        var need: [String] = []
        var probeKnown = true
        for key in keys {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: helperPath)
            p.arguments = ["probe", service, key]
            p.standardOutput = Pipe(); p.standardError = Pipe()
            guard (try? p.run()) != nil else { probeKnown = false; break }
            p.waitUntilExit()
            switch p.terminationStatus {
            case 0, 44: break
            case 3: need.append(key)
            default: probeKnown = false
            }
            if !probeKnown { break }
        }
        if probeKnown { return need }
        return sitesNeedingMigrationByDump(keys, service: service, helperPath: helperPath)
    }

    /// Ancienne détection par `dump-keychain -a` (assistant sans `probe`) : par chemin, donc aveugle à la signature.
    private static func sitesNeedingMigrationByDump(_ keys: [String], service: String, helperPath: String) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["dump-keychain", "-a"]
        let outPipe = Pipe(); p.standardOutput = outPipe; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return keys }
        p.waitUntilExit()
        let dump = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let helperNFC = helperPath.precomposedStringWithCanonicalMapping
        var trustedHelperOnly: [String: Bool] = [:]
        for block in dump.components(separatedBy: "\nkeychain: ") {
            guard block.contains("\"svce\"<blob>=\"\(service)\"") && block.contains("access:") else { continue }
            guard let acct = firstMatch(#""acct"<blob>="([^"]+)""#, in: block) else { continue }
            guard let aclRange = block.range(of: "access:") else { continue }
            let acl = String(block[aclRange.upperBound...])
            let n = Int(firstMatch(#"applications \((\d+)\)"#, in: acl) ?? "") ?? (acl.contains("/usr/bin/security") ? 1 : 0)
            trustedHelperOnly[acct] = n > 0 && acl.precomposedStringWithCanonicalMapping.contains(helperNFC)
        }
        return keys.filter { trustedHelperOnly[$0] != true }
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges > 1 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    /// Migre les sites donnés (voir `sitesToMigrate`) : relit chacun via `/usr/bin/security -w` (la boîte de
    /// dialogue du Trousseau apparaît une fois par site, hors thread principal — elle ne bloque pas la
    /// barre), le réécrit via l'assistant embarqué (silencieux), vérifie avec `has`, journalise ok/échec
    /// (jamais la valeur). Le compte-rendu revient sur la file principale.
    func migrateKeychain(_ keys: [String], completion: @escaping (_ ok: Int, _ total: Int) -> Void) {
        guard let helper = keychainHelperPath, !keys.isEmpty else { completion(0, 0); return }
        let svc = service
        // La fenêtre du Trousseau est attachée au processus de l'assistant, enfant de cette app : l'app
        // active, la fenêtre arrive devant au lieu de se perdre derrière les autres.
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { DispatchQueue.main.async { completion(0, 0) }; return }
            var outcomes: [(String, Bool)] = []
            for key in keys {
                // 1er chemin, sans rien supprimer : une lecture par l'assistant lui-même. La fenêtre du
                // Trousseau s'ouvre ; « Toujours autoriser » ajoute la signature ACTUELLE (Developer ID,
                // stable d'une version à l'autre) à l'élément, qui se relit ensuite en silence. Vérifié
                // aussitôt par la sonde.
                _ = self.runHelper(helper, ["get", svc, key])
                if self.runHelper(helper, ["probe", svc, key]) == 0 {
                    outcomes.append((key, true))
                    DispatchQueue.main.async { self.log(site: key, action: "keychain_migrate", result: "ok", detail: "« Toujours autoriser » accordé à l'assistant, élément conservé") }
                    continue
                }
                // 2e chemin, si l'élément refuse toujours (partition d'un autre outil) : relu par l'outil
                // système (fenêtre), supprimé, puis réécrit À L'IDENTIQUE par l'assistant.
                let read = self.security(["find-generic-password", "-s", svc, "-a", key, "-w"])
                guard read.status == 0 else { outcomes.append((key, false)); continue }
                let value = read.out.trimmingCharacters(in: .newlines)
                guard let data = value.data(using: .utf8) else { outcomes.append((key, false)); continue }
                // L'ancien élément appartient à l'outil système : c'est lui qui le supprime, sinon SecItemAdd
                // répond « élément en double » (-25299).
                _ = self.security(["delete-generic-password", "-s", svc, "-a", key])
                _ = self.runHelper(helper, ["delete", svc, key])
                let writeStatus = self.runHelper(helper, ["set", svc, key], stdin: data)
                guard writeStatus == 0 else { outcomes.append((key, false)); continue }
                let ok = self.runHelper(helper, ["probe", svc, key]) == 0
                outcomes.append((key, ok))
                DispatchQueue.main.async { self.log(site: key, action: "keychain_migrate", result: ok ? "ok" : "échec", detail: "élément relu, supprimé et réécrit à l'identique par l'assistant") }
            }
            DispatchQueue.main.async {
                self.checkMigration()
                completion(outcomes.filter { $0.1 }.count, outcomes.count)
            }
        }
    }

    /// Relit sites.json. Renvoie false si le fichier existe mais est illisible (on n'écrit alors jamais par-dessus).
    @discardableResult
    private func loadSites() -> Bool {
        guard FileManager.default.fileExists(atPath: sitesFile.path) else { raw = [:]; sites = []; return true }
        guard let data = try? Data(contentsOf: sitesFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        raw = obj
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        let next = obj.keys.sorted().compactMap { key -> Site? in
            guard let s = obj[key] as? [String: Any] else { return nil }
            let lu = (s["lastUsed"] as? String).flatMap { iso.date(from: $0) ?? iso2.date(from: $0) }
            return Site(id: key, domain: s["domain"] as? String ?? "", loginUrl: s["loginUrl"] as? String ?? "",
                        policy: s["policy"] as? String ?? "ask", note: s["note"] as? String, lastUsed: lu,
                        authProvider: (s["authProvider"] as? String).flatMap { Store.providers.contains($0) ? $0 : nil },
                        account: s["account"] as? String)
        }
        if next != sites { sites = next }
        return true
    }

    private func loadJournal() {
        guard let text = try? String(contentsOf: journalFile, encoding: .utf8) else { events = []; return }
        let lines = text.split(separator: "\n").suffix(60)
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        var out: [Event] = []
        for (i, line) in lines.enumerated() {
            guard let d = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let tsS = o["ts"] as? String, let ts = iso.date(from: tsS) ?? iso2.date(from: tsS) else { continue }
            out.append(Event(id: "\(tsS)-\(i)", ts: ts, site: o["site"] as? String, action: o["action"] as? String ?? "?",
                             caller: o["caller"] as? String, result: o["result"] as? String, detail: o["detail"] as? String))
        }
        let next = Array(out.reversed())
        if next != events { events = next }
    }

    private func checkChrome() {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:9222/json/version")!)
        req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            let up = (resp as? HTTPURLResponse)?.statusCode == 200 && data != nil
            DispatchQueue.main.async { if self?.chromeUp != up { self?.chromeUp = up } }
        }.resume()
    }

    /// Demandes déposées par le serveur MCP : une fenêtre par demande, une seule fois ; les demandes périmées sont purgées.
    private func pollRequests() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: requestsDir.path) else { return }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        for n in names where n.hasSuffix(".json") {
            let file = requestsDir.appendingPathComponent(n)
            // Fichiers orphelins (serveur parti sans nettoyer) : au-delà de dix minutes, on les efface.
            if let attrs = try? FileManager.default.attributesOfItem(atPath: file.path), let m = attrs[.modificationDate] as? Date, Date().timeIntervalSince(m) > 600 {
                try? FileManager.default.removeItem(at: file); continue
            }
            if n.hasSuffix(".done.json") { continue }
            let id = String(n.dropLast(5))
            if shownRequests.contains(id) { continue }
            if FileManager.default.fileExists(atPath: requestsDir.appendingPathComponent(id + ".done.json").path) { continue }
            guard let d = try? Data(contentsOf: file),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let site = o["site"] as? String, let url = o["url"] as? String else { continue }
            let ts = (o["ts"] as? String).flatMap { iso.date(from: $0) ?? iso2.date(from: $0) } ?? Date()
            if Date().timeIntervalSince(ts) > 600 { continue }
            shownRequests.insert(id)
            let r = SiteRequest(id: id, site: site, url: url, reason: o["reason"] as? String ?? "", note: o["note"] as? String,
                                caller: o["caller"] as? String ?? "Claude", ts: ts, extraDomains: (o["extraDomains"] as? [String]) ?? [],
                                authProvider: (o["authProvider"] as? String).flatMap { Store.providers.contains($0) ? $0 : nil },
                                account: o["account"] as? String)
            Task { @MainActor in Windows.shared.showRequest(r, store: self) }
        }
    }

    /// Questions posées par le serveur (demande d'accès, nouveau domaine) : une fenêtre flottante par question,
    /// une seule fois ; quand le serveur retire sa question (délai écoulé, ou réponse consommée), la fenêtre
    /// se ferme d'elle-même.
    private func pollAsks() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: asksDir.path)) ?? []
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        var live: Set<String> = []
        for n in names where n.hasSuffix(".json") && !n.hasSuffix(".done.json") {
            let file = asksDir.appendingPathComponent(n)
            let id = String(n.dropLast(5))
            // Orphelin (serveur parti sans nettoyer) : au-delà de dix minutes, on l'efface.
            if let attrs = try? FileManager.default.attributesOfItem(atPath: file.path), let m = attrs[.modificationDate] as? Date, Date().timeIntervalSince(m) > 600 {
                try? FileManager.default.removeItem(at: file); continue
            }
            if FileManager.default.fileExists(atPath: asksDir.appendingPathComponent(id + ".done.json").path) { continue }
            live.insert(id)
            if asks.contains(where: { $0.id == id }) { continue }
            guard let d = try? Data(contentsOf: file),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            let ts = (o["ts"] as? String).flatMap { iso.date(from: $0) ?? iso2.date(from: $0) } ?? Date()
            let r = AccessRequest(id: id, kind: o["kind"] as? String ?? "generic", site: o["site"] as? String ?? "",
                                  domain: o["domain"] as? String ?? "", caller: o["caller"] as? String ?? "Claude",
                                  reason: o["reason"] as? String ?? "", channel: o["channel"] as? String ?? "",
                                  title: o["title"] as? String ?? "", message: o["message"] as? String ?? "",
                                  okLabel: o["okLabel"] as? String ?? "", cancelLabel: o["cancelLabel"] as? String ?? "",
                                  offerAlways: o["offerAlways"] as? Bool ?? false, ts: ts)
            asks.append(r)
            Task { @MainActor in Windows.shared.showAsk(r, store: self) }
        }
        // Questions retirées par le serveur : plus rien à répondre, la fenêtre se ferme.
        for gone in asks.filter({ !live.contains($0.id) }) {
            asks.removeAll { $0.id == gone.id }
            Task { @MainActor in Windows.shared.closeAsk(gone.id) }
        }
    }

    /// Réponse à une question : le serveur l'attend dans <id>.done.json. Idempotent : la première réponse compte.
    func resolveAsk(_ id: String, allowed: Bool, always: Bool) {
        let done = asksDir.appendingPathComponent(id + ".done.json")
        asks.removeAll { $0.id == id }
        Task { @MainActor in Windows.shared.closeAsk(id) }
        if FileManager.default.fileExists(atPath: done.path) { return }
        let o: [String: Any] = ["allowed": allowed, "always": always, "ts": ISO8601DateFormatter().string(from: Date())]
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: done, options: .atomic) }
    }

    /// Réponse à une demande : le serveur MCP attend ce fichier. Idempotent : la première réponse compte.
    func resolveRequest(_ id: String, saved: Bool) {
        let done = requestsDir.appendingPathComponent(id + ".done.json")
        if FileManager.default.fileExists(atPath: done.path) { return }
        let o: [String: Any] = ["status": saved ? "saved" : "refused", "ts": ISO8601DateFormatter().string(from: Date())]
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: done, options: .atomic) }
    }

    // MARK: écriture (mêmes règles que la CLI)

    private func saveSites() throws {
        let data = try JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted, .sortedKeys])
        let tmp = sitesFile.appendingPathExtension("tmp")
        try data.write(to: tmp, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try FileManager.default.replaceItemAt(sitesFile, withItemAt: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sitesFile.path)
    }

    /// Ajout au journal en O_APPEND (plusieurs écrivains : serveur, CLI, app), jamais de ligne tronquée.
    private func log(site: String?, action: String, result: String, detail: String? = nil) {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var o: [String: Any] = ["ts": iso.string(from: Date()), "action": action, "caller": "barre", "result": result]
        if let site { o["site"] = site }
        if let detail { o["detail"] = detail }
        guard let data = try? JSONSerialization.data(withJSONObject: o), let line = String(data: data, encoding: .utf8) else { return }
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let f = fopen(journalFile.path, "a") else { return }
        fputs(line + "\n", f)
        fclose(f)
        chmod(journalFile.path, 0o600)
    }

    func setPolicy(_ key: String, _ policy: String) {
        guard loadSites() else { lastError = t("err_sites_unreadable"); return }
        guard ["ask", "always", "revoked"].contains(policy), var s = raw[key] as? [String: Any] else { return }
        s["policy"] = policy; raw[key] = s
        do { try saveSites(); log(site: key, action: "policy", result: "ok", detail: policy); lastError = nil }
        catch { lastError = t("err_sites_write_failed", error.localizedDescription) }
        loadSites()
    }

    func toggleLock() {
        if locked {
            try? FileManager.default.removeItem(at: lockFile); log(site: nil, action: "unlock", result: "ok")
        } else {
            try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try? ISO8601DateFormatter().string(from: Date()).appending("\n").write(to: lockFile, atomically: true, encoding: .utf8)
            log(site: nil, action: "lock", result: "ok")
        }
        locked = FileManager.default.fileExists(atPath: lockFile.path)
    }

    func removeSite(_ key: String) {
        guard loadSites() else { lastError = t("err_sites_unreadable"); return }
        let had = security(["find-generic-password", "-s", service, "-a", key]).status == 0
        let delStatus: Int32
        if let helper = keychainHelperPath {
            delStatus = runHelper(helper, ["delete", service, key])
        } else {
            delStatus = security(["delete-generic-password", "-s", service, "-a", key]).status
        }
        if had && delStatus != 0 {
            lastError = t("err_keychain_delete_refused", key, "\(delStatus)")
            log(site: key, action: "remove_site", result: "échec", detail: "suppression Trousseau refusée (code \(delStatus))")
            return
        }
        raw.removeValue(forKey: key)
        do { try saveSites(); log(site: key, action: "remove_site", result: "ok", detail: had ? "site et secret supprimés" : "site supprimé (aucun secret)"); lastError = nil }
        catch { lastError = t("err_sites_write_failed", error.localizedDescription) }
        loadSites()
    }

    /// Enregistre un site : le secret va au Trousseau, jamais ailleurs. Quand l'assistant Trousseau
    /// embarqué dans ce bundle est présent, c'est lui qui crée l'élément (voir keychainHelperPath /
    /// runHelper) : l'élément lui appartient et il pourra le relire sans invite. Sinon, repli sur
    /// `security -T ""` (aucune application de confiance : chaque lecture demande).
    func addSite(name: String, url: String, username: String, password: String, note: String, extraDomains: [String] = [],
                 authProvider: String? = nil, account: String = "") -> String? {
        let key = Store.normalize(name)
        let viaProvider = authProvider != nil
        if let p = authProvider, !Store.providers.contains(p) { return t("err_internal") }
        let acct = account.trimmingCharacters(in: .whitespaces).lowercased()
        if viaProvider && !acct.isEmpty && !Store.looksLikeEmail(acct) { return t("err_account_invalid") }
        guard !key.isEmpty, key.count <= 64, key.range(of: #"^[a-z0-9._-]+$"#, options: .regularExpression) != nil else { return t("err_name_invalid") }
        guard let u = URL(string: url.trimmingCharacters(in: .whitespaces)), let host = u.host else { return t("err_url_invalid") }
        let local = ["127.0.0.1", "localhost"].contains(host)
        guard u.scheme == "https" || (local && u.scheme == "http") else { return t("err_https_required") }
        guard viaProvider || !password.isEmpty else { return t("err_password_empty") }
        guard loadSites() else { return t("err_sites_unreadable") }
        let existing = raw[key] as? [String: Any]
        let domain = existing?["domain"] as? String ?? Store.siteDomain(for: host)
        // Site connecté par un fournisseur d'identité : AUCUN secret, rien n'est écrit dans le Trousseau.
        if !viaProvider {
            let payload: [String: String] = ["username": username.trimmingCharacters(in: .whitespaces), "password": password]
            guard let pd = try? JSONSerialization.data(withJSONObject: payload) else { return t("err_internal") }
            let writeStatus: Int32
            if let helper = keychainHelperPath {
                writeStatus = runHelper(helper, ["set", service, key], stdin: pd)
            } else {
                guard let ps = String(data: pd, encoding: .utf8) else { return t("err_internal") }
                _ = security(["delete-generic-password", "-s", service, "-a", key])
                writeStatus = security(["add-generic-password", "-s", service, "-a", key, "-l", "Sésame — \(key)", "-D", "Identifiants Sésame (Claude)", "-T", "", "-w", ps]).status
            }
            guard writeStatus == 0 else {
                log(site: key, action: "add_site", result: "échec", detail: "écriture Trousseau (code \(writeStatus))")
                return t("err_keychain_write_refused", "\(writeStatus)")
            }
        }
        // Le Trousseau a pris quelques centaines de ms : on repart du fichier tel qu'il est maintenant.
        guard loadSites() else { return t("err_saved_sites_unreadable") }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var s: [String: Any] = (raw[key] as? [String: Any]) ?? existing ?? [:]
        s["domain"] = s["domain"] as? String ?? domain
        s["loginUrl"] = s["loginUrl"] as? String ?? u.absoluteString
        s["policy"] = s["policy"] as? String ?? "ask"
        if !note.isEmpty { s["note"] = note }
        // Mode de connexion : fournisseur (+ compte) ou mot de passe. Repasser en mot de passe efface le fournisseur.
        if let p = authProvider {
            s["authProvider"] = p
            if acct.isEmpty { s.removeValue(forKey: "account") } else { s["account"] = acct }
        } else {
            s.removeValue(forKey: "authProvider"); s.removeValue(forKey: "account")
        }
        if s["selectors"] == nil { s["selectors"] = [String: String]() }
        if s["createdAt"] == nil { s["createdAt"] = iso.string(from: Date()) }
        // Domaines supplémentaires (voir validateExtraDomain, src/config.js) : un champ non vide remplace
        // la liste (valeurs invalides silencieusement écartées) ; laissé vide, on garde ce qui existait déjà.
        if !extraDomains.isEmpty {
            let mainDomain = s["domain"] as? String ?? domain
            let cleaned = orderedUnique(extraDomains.compactMap { Store.validateExtraDomain(mainDomain: mainDomain, candidate: $0) })
            if cleaned.isEmpty { s.removeValue(forKey: "extraDomains") } else { s["extraDomains"] = cleaned }
        }
        raw[key] = s
        do { try saveSites() } catch { return t("err_saved_sites_write_failed", error.localizedDescription) }
        log(site: key, action: existing == nil ? "add_site" : "update_site", result: "ok", detail: "\(s["domain"] ?? domain), politique \(s["policy"] ?? "ask"), \(viaProvider ? "via \(authProvider ?? "")\(acct.isEmpty ? "" : " (compte \(acct))"), aucun secret" : "mot de passe"), saisi dans l'app Sésame")
        loadSites()
        lastError = nil
        return nil
    }

    /// Fournisseurs d'identité gérés (mêmes valeurs que AUTH_PROVIDERS, src/config.js).
    static let providers = ["google", "apple", "microsoft", "github"]

    static func looksLikeEmail(_ s: String) -> Bool {
        s.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil
    }

    /// Modifie fournisseur et compte d'un site déjà enregistré (fiche du panneau). N'écrit que dans sites.json :
    /// un site fournisseur n'a rien dans le Trousseau.
    func setProvider(_ key: String, provider: String, account: String) {
        guard Store.providers.contains(provider) else { return }
        let acct = account.trimmingCharacters(in: .whitespaces).lowercased()
        if !acct.isEmpty && !Store.looksLikeEmail(acct) { lastError = t("err_account_invalid"); return }
        guard loadSites() else { lastError = t("err_sites_unreadable"); return }
        guard var s = raw[key] as? [String: Any] else { return }
        s["authProvider"] = provider
        if acct.isEmpty { s.removeValue(forKey: "account") } else { s["account"] = acct }
        raw[key] = s
        do {
            try saveSites()
            log(site: key, action: "update_site", result: "ok", detail: "via \(provider)\(acct.isEmpty ? "" : " (compte \(acct))"), modifié dans l'app Sésame")
            lastError = nil
        } catch { lastError = t("err_sites_write_failed", error.localizedDescription) }
        loadSites()
    }

    func openChrome() {
        let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        guard FileManager.default.fileExists(atPath: chrome) else { lastError = t("err_no_chrome"); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: chrome)
        p.arguments = ["--remote-debugging-port=9222", "--user-data-dir=\(chromeProfile.path)", "--no-first-run", "--no-default-browser-check", "--password-store=basic", "about:blank"]
        p.standardOutput = nil; p.standardError = nil
        do { try p.run(); log(site: nil, action: "chrome_start", result: "ok", detail: "port 9222, depuis l'app Sésame") }
        catch { lastError = t("err_chrome_launch_failed", error.localizedDescription) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.checkChrome() }
    }

    // MARK: utilitaires

    @discardableResult
    private func security(_ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        do { try p.run() } catch { return (-1, "") }
        p.waitUntilExit()
        let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, s)
    }

    /// Chemin de l'assistant Trousseau embarqué dans ce bundle (à côté de SesameBar), s'il existe. Voir
    /// macos/Sources/SesameKeychain/main.swift : lui seul écrit/supprime en silence, `security` ne le peut plus.
    private var keychainHelperPath: String? {
        guard let exe = Bundle.main.executableURL else { return nil }
        let p = exe.deletingLastPathComponent().appendingPathComponent("sesame-keychain").path
        return FileManager.default.fileExists(atPath: p) ? p : nil
    }

    /// Lance l'assistant Trousseau avec les arguments donnés, en écrivant `stdin` sur son entrée standard
    /// (jamais en argv — un secret ne doit jamais apparaître dans la liste des processus). Renvoie
    /// uniquement le code de sortie : la sortie de l'assistant n'est ni lue ni journalisée ici.
    @discardableResult
    private func runHelper(_ path: String, _ args: [String], stdin: Data? = nil) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = Pipe(); p.standardError = Pipe()
        let inPipe = Pipe(); p.standardInput = inPipe
        do { try p.run() } catch { return -1 }
        if let stdin { inPipe.fileHandleForWriting.write(stdin) }
        try? inPipe.fileHandleForWriting.close()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// Identique à normalizeName (src/config.js) : minuscules, tout le reste devient un tiret.
    static func normalize(_ name: String) -> String {
        let lowered = name.trimmingCharacters(in: .whitespaces).lowercased()
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
        var out = ""; var dash = false
        for ch in lowered {
            if allowed.contains(ch) { out.append(ch); dash = false }
            else if !dash { out.append("-"); dash = true }
        }
        return out
    }

    /// Même règle que siteDomainFor (src/config.js). Suffixes à deux niveaux : on garde trois labels.
    static let twoLevelSuffixes: Set<String> = ["co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "ltd.uk", "plc.uk", "com.au", "net.au", "org.au", "edu.au", "gov.au", "co.nz", "org.nz", "govt.nz", "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp", "com.br", "com.mx", "co.za", "com.ar", "asso.fr", "gouv.fr", "com.tr", "co.in", "net.in", "org.in", "com.sg", "com.hk", "com.cn", "net.cn", "org.cn", "gov.cn", "co.kr", "or.kr", "go.kr", "com.tw", "co.il", "org.il", "com.pl", "com.ua", "com.my", "com.ph", "com.vn", "com.eg", "com.sa", "com.co", "com.pe", "com.ve", "com.uy", "co.id", "com.pk", "com.bd", "com.ng", "co.ke", "com.gh"]
    /// Hébergeurs mutualisés : chaque sous-domaine appartient à quelqu'un d'autre, on garde l'hôte entier.
    static let sharedSuffixes: Set<String> = ["github.io", "gitlab.io", "pages.dev", "workers.dev", "herokuapp.com", "netlify.app", "vercel.app", "web.app", "firebaseapp.com", "appspot.com", "azurewebsites.net", "cloudfront.net", "amazonaws.com", "myshopify.com", "wordpress.com", "blogspot.com", "notion.site", "wixsite.com", "squarespace.com", "webflow.io", "glitch.me", "repl.co", "fly.dev", "onrender.com", "surge.sh", "ngrok.io", "ngrok-free.app", "trycloudflare.com", "github.com", "gitlab.com", "sharepoint.com", "google.com", "googleusercontent.com", "live.com", "apple.com", "icloud.com"]

    static func siteDomain(for host: String) -> String {
        let h = host.lowercased()
        if h == "localhost" || h.range(of: #"^\d+\.\d+\.\d+\.\d+$"#, options: .regularExpression) != nil { return h }
        let parts = h.split(separator: ".").map(String.init)
        if parts.count <= 2 { return h }
        let last2 = parts.suffix(2).joined(separator: "."), last3 = parts.suffix(3).joined(separator: ".")
        if sharedSuffixes.contains(last2) || sharedSuffixes.contains(last3) { return h }
        return twoLevelSuffixes.contains(last2) ? last3 : last2
    }

    /// Même règle que validateExtraDomain (src/config.js) : domaine enregistrable distinct du domaine
    /// principal, jamais un hébergeur mutualisé, jamais une IP (sauf hôte local). Accepte un domaine nu ou
    /// une URL/hôte. Renvoie nil si refusé (silencieusement écarté par addSite : pas de canal d'erreur par
    /// domaine dans le champ « séparés par des virgules »).
    static func validateExtraDomain(mainDomain: String, candidate: String) -> String? {
        var raw = candidate.trimmingCharacters(in: .whitespaces).lowercased()
        guard !raw.isEmpty else { return nil }
        if let r = raw.range(of: #"^https?://"#, options: .regularExpression) { raw.removeSubrange(r) }
        if let r = raw.range(of: #"/.*$"#, options: .regularExpression) { raw.removeSubrange(r) }
        guard !raw.isEmpty else { return nil }
        let domain = siteDomain(for: raw)
        if domain.range(of: #"^\d+\.\d+\.\d+\.\d+$"#, options: .regularExpression) != nil, domain != "127.0.0.1" { return nil }
        if domain == mainDomain { return nil }
        if sharedSuffixes.contains(domain) { return nil }
        return domain
    }

    private func orderedUnique(_ arr: [String]) -> [String] {
        var seen = Set<String>(); var out: [String] = []
        for x in arr where !seen.contains(x) { seen.insert(x); out.append(x) }
        return out
    }
}
