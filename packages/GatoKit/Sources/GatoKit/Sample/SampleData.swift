import Foundation

/// Demo content matching docs/design (Main, Lector, Buzones, Relay) so the UI runs in the
/// simulator without real accounts. Never touches the network or the Keychain.
public enum SampleData {
    public static let personal = Account(id: "0b6f3a52-1c1e-4c1a-9a51-000000000001", kind: .gmail, label: "Personal",
                                         email: "yo@gmail.com", imapHost: "imap.gmail.com", smtpHost: "smtp.gmail.com",
                                         smtpPort: 465, auth: .password, colorHex: "#0284C7", sortOrder: 0)
    public static let icloud = Account(id: "0b6f3a52-1c1e-4c1a-9a51-000000000002", kind: .icloud, label: "iCloud",
                                       email: "yo@icloud.com", imapHost: "imap.mail.me.com", smtpHost: "smtp.mail.me.com",
                                       smtpPort: 587, auth: .password, colorHex: "#DB2777", sortOrder: 1)
    public static let trabajo = Account(id: "0b6f3a52-1c1e-4c1a-9a51-000000000003", kind: .outlook, label: "Trabajo",
                                        email: "yo@empresa.com", imapHost: "outlook.office365.com",
                                        smtpHost: "smtp-mail.outlook.com", smtpPort: 587, auth: .xoauth2,
                                        colorHex: "#EA580C", sortOrder: 2)
    public static let dominio = Account(id: "0b6f3a52-1c1e-4c1a-9a51-000000000004", kind: .imap, label: "Dominio",
                                        email: "yo@midominio.mx", imapHost: "mail.midominio.mx", auth: .password,
                                        colorHex: "#16A34A", sortOrder: 3)
    public static let accounts = [personal, icloud, trabajo, dominio]

    struct Item {
        var account: Account
        var from: MailAddress
        var day: Int // 0 today, -1 yesterday, …
        var hour: Int
        var minute: Int
        var subject: String
        var preview: String
        var unread = false
        var starred = false
        var attachment: (name: String, mime: String, bytes: Int)?
        var html: String?
        var uid: Int64
    }

    static func items() -> [Item] {
        [
            Item(account: personal, from: .init(name: "Ana Ruiz", address: "ana.ruiz@gmail.com"), day: 0, hour: 9, minute: 41,
                 subject: "Cena del sábado", preview: "Reservé en el lugar de la esquina para las 8. ¿Llevas tú el vino o lo compro de camino?",
                 unread: true, uid: 48213),
            Item(account: trabajo, from: .init(name: "Pablo Torres", address: "pablo.torres@empresa.com"), day: 0, hour: 9, minute: 12,
                 subject: "Minuta de la reunión de hoy", preview: "Adjunto la minuta con los pendientes. Te toca revisar el punto 3 antes del viernes.",
                 unread: true, attachment: ("Minuta_2_dic.docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", 38_912), uid: 7712),
            Item(account: icloud, from: .init(name: "Banco Norte", address: "avisos@banconorte.example"), day: 0, hour: 8, minute: 15,
                 subject: "Tu estado de cuenta de noviembre", preview: "Ya está disponible tu estado de cuenta. Puedes revisarlo en el PDF adjunto.",
                 unread: true, attachment: ("Estado_de_cuenta_nov.pdf", "application/pdf", 186_368), uid: 3301),
            Item(account: trabajo, from: .init(name: "Marco Díaz", address: "marco.diaz@empresa.com"), day: 0, hour: 7, minute: 58,
                 subject: "Revisión del contrato Q1", preview: "Te dejo los comentarios de legal en el documento. ¿Lo vemos mañana a las 10?",
                 unread: true, starred: true, attachment: ("Contrato_Q1_comentarios.pdf", "application/pdf", 421_888),
                 html: marcoHTML, uid: 7710),
            Item(account: dominio, from: .init(name: "Farmacia Central", address: "pedidos@farmaciacentral.example"), day: 0, hour: 6, minute: 30,
                 subject: "Tu pedido está listo para recoger", preview: "Puedes pasar hoy hasta las 21:00 con tu número de pedido 4821.",
                 unread: true, uid: 912),
            Item(account: dominio, from: .init(name: "GitHub", address: "notifications@github.com"), day: -1, hour: 18, minute: 20,
                 subject: "[gato] Relay: reconexión tras timeout de IDLE", preview: "Se abrió un issue nuevo en el repositorio con los logs de la última caída.",
                 uid: 911),
            Item(account: trabajo, from: .init(name: "Laura Méndez", address: "laura.mendez@empresa.com"), day: -1, hour: 11, minute: 5,
                 subject: "Vacaciones de diciembre", preview: "Confirmo que del 22 al 3 estoy fuera. Dejo a Pablo como contacto para el cierre.",
                 starred: true, uid: 7705),
            Item(account: personal, from: .init(name: "Aerolínea Sur", address: "checkin@aerolineasur.example"), day: -3, hour: 16, minute: 2,
                 subject: "Tu pase de abordar MEX → MAD", preview: "Embarque a las 21:05 por la puerta 34. Presenta este pase desde tu teléfono.",
                 attachment: ("Pase_MEX_MAD.pdf", "application/pdf", 98_304), uid: 48190),
            Item(account: icloud, from: .init(name: "Diseño Semanal", address: "hola@disenosemanal.example"), day: -4, hour: 10, minute: 0,
                 subject: "Cinco apps que rediseñaron su bandeja", preview: "Esta semana: densidad, gestos y por qué los filtros rápidos ganan a las carpetas.",
                 html: newsletterHTML, uid: 3290),
        ]
    }

    static let marcoHTML = """
    <html><head><style>.firma{color:#62666F;font-size:13px}</style></head><body>
    <p>Hola,</p>
    <p>Te dejo los comentarios de legal en el documento adjunto. Lo principal está en la cláusula 7: piden acotar la penalización por retraso y aclarar quién absorbe los costos de envío.</p>
    <p>¿Lo vemos mañana a las 10? Si te queda mejor otra hora, avísame y muevo la llamada.</p>
    <p>Saludos,<br>Marco</p>
    <p class="firma"><img src="https://empresa.example/firma/logo.png" alt="Empresa" width="96"><br>Marco Díaz · Legal y contratos</p>
    <img src="https://tracker.example/open?id=7710" width="1" height="1">
    <script>alert('esto nunca corre')</script>
    </body></html>
    """

    static let newsletterHTML = """
    <html><body style="background:#FAFAFB">
    <table width="100%" cellpadding="0" cellspacing="0"><tr><td align="center">
    <table width="560" style="max-width:100%;background:#FFFFFF;border-radius:12px" cellpadding="20"><tr><td>
    <h2 style="margin:0 0 8px">Cinco apps que rediseñaron su bandeja</h2>
    <img src="https://disenosemanal.example/portada.jpg" alt="Portada" width="520">
    <p>Esta semana: densidad, gestos y por qué los filtros rápidos ganan a las carpetas.</p>
    <p><a href="https://disenosemanal.example/articulo?utm_source=mail">Leer el artículo</a> ·
       <a href="https://xn--diseosemanal-thb.example/baja">https://disenosemanal.example/baja</a></p>
    </td></tr></table></td></tr></table></body></html>
    """

    /// Fills `store` with the demo accounts, folders and messages. Dates are relative to `now`
    /// with the clock times of the design (9:41, 9:12, …).
    public static func seed(into store: MailStore, now: Date = Date(), calendar: Calendar = .current) throws {
        for account in accounts { try store.save(account) }
        var inboxes: [String: Folder] = [:]
        for account in accounts {
            let archiveRole: FolderRole = account.kind == .gmail ? .all : .archive
            let archivePath = account.kind == .gmail ? "[Gmail]/All Mail" : "Archive"
            let folders = try store.upsertFolders(accountID: account.id, [
                Folder(accountID: account.id, path: "INBOX", role: .inbox, delimiter: "/"),
                Folder(accountID: account.id, path: archivePath, role: archiveRole, delimiter: "/"),
                Folder(accountID: account.id, path: account.kind == .gmail ? "[Gmail]/Trash" : "Trash", role: .trash, delimiter: "/"),
                Folder(accountID: account.id, path: account.kind == .gmail ? "[Gmail]/Spam" : "Junk", role: .junk, delimiter: "/"),
                Folder(accountID: account.id, path: account.kind == .gmail ? "[Gmail]/Sent Mail" : "Sent", role: .sent, delimiter: "/"),
                Folder(accountID: account.id, path: account.kind == .gmail ? "[Gmail]/Drafts" : "Drafts", role: .drafts, delimiter: "/"),
            ])
            var inbox = folders.first { $0.role == .inbox }!
            try store.updateCheckpoint(folderID: inbox.id!, uidValidity: 1, uidNext: 50_000, highestModseq: nil, lastSeenUID: 49_999)
            inbox.uidValidity = 1
            inboxes[account.id] = inbox
        }

        let startOfToday = calendar.startOfDay(for: now)
        for item in items() {
            let day = calendar.date(byAdding: .day, value: item.day, to: startOfToday)!
            let date = calendar.date(bySettingHour: item.hour, minute: item.minute, second: 0, of: day)!
            var flags: MessageFlags = []
            if !item.unread { flags.insert(.seen) }
            if item.starred { flags.insert(.flagged) }
            let message = MailMessage(accountID: item.account.id, messageIDHeader: "sample-\(item.uid)@gato.local",
                                      subject: item.subject, from: item.from,
                                      to: [MailAddress(name: "Yo", address: item.account.email)], date: date,
                                      size: Int64(item.attachment?.bytes ?? 4_000), preview: item.preview, flags: flags,
                                      hasAttachments: item.attachment != nil)
            let inbox = inboxes[item.account.id]!
            try store.upsertHeaders([IncomingHeader(uid: item.uid, message: message, references: [])], in: inbox)
            guard let id = try store.message(for: NotificationRoute(accountID: item.account.id, mailbox: "INBOX",
                                                                     uid: UInt32(item.uid), uidValidity: 1))?.id
            else { continue }
            let raw = rawMessage(item, date: date)
            try store.saveBody(messageID: id, parsed: try MIMEParser.parse(raw), rawSize: raw.count)
        }
    }

    static func rawMessage(_ item: Item, date: Date) -> Data {
        let html = item.html ?? "<html><body><p>\(HTMLSanitizer.escape(item.preview))</p><p>— \(HTMLSanitizer.escape(item.from.displayName))</p></body></html>"
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        var s = """
        From: \(item.from.name ?? "") <\(item.from.address)>\r
        To: Yo <\(item.account.email)>\r
        Subject: \(item.subject)\r
        Date: \(df.string(from: date))\r
        Message-ID: <sample-\(item.uid)@gato.local>\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="gato-sample"\r
        \r
        --gato-sample\r
        Content-Type: multipart/alternative; boundary="gato-alt"\r
        \r
        --gato-alt\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        \(ReplyComposer.htmlToText(html) ?? item.preview)\r
        --gato-alt\r
        Content-Type: text/html; charset=utf-8\r
        Content-Transfer-Encoding: base64\r
        \r
        \(Data(html.utf8).base64EncodedString(options: .lineLength76Characters))\r
        --gato-alt--\r

        """
        if let att = item.attachment {
            var payload = Data("%PDF-1.4\n% Gato sample\n".utf8)
            payload.append(Data(count: max(0, att.bytes - payload.count)))
            s += """
            --gato-sample\r
            Content-Type: \(att.mime); name="\(att.name)"\r
            Content-Disposition: attachment; filename="\(att.name)"\r
            Content-Transfer-Encoding: base64\r
            \r
            \(payload.base64EncodedString(options: .lineLength76Characters))\r

            """
        }
        s += "--gato-sample--\r\n"
        return Data(s.utf8)
    }

    /// What the Relay screen shows in sample mode.
    public static func relayStatus(now: Date = Date()) -> RelayStatus {
        let since = Calendar.current.date(bySettingHour: 7, minute: 12, second: 0, of: now) ?? now
        return RelayStatus(version: "0.1.0", devices: 1, accounts: [
            .init(id: personal.id, label: "Personal", kind: "gmail", state: "idle", since: since, detail: nil,
                  lastNotificationAt: now.addingTimeInterval(-180)),
            .init(id: icloud.id, label: "iCloud", kind: "icloud", state: "idle", since: since, detail: nil, lastNotificationAt: nil),
            .init(id: trabajo.id, label: "Trabajo", kind: "outlook", state: "idle", since: since, detail: "token renovado 8:40",
                  lastNotificationAt: nil),
            .init(id: dominio.id, label: "Dominio", kind: "imap", state: "polling", since: since, detail: "sin IDLE",
                  lastNotificationAt: nil),
        ])
    }
}
