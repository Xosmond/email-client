import AuthenticationServices
import GatoKit
import SwiftUI

/// "Agregar cuenta": Gmail (Google sign-in, or app password), iCloud (app password),
/// Outlook (Microsoft sign-in), custom IMAP. Sign-in is OAuth2 + PKCE.
struct AddAccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var webAuth

    @State private var kind: AccountKind = .gmail
    @State private var name = "Personal"
    @State private var email = ""
    @State private var password = ""
    @State private var host = ""
    @State private var port = "993"
    @State private var smtpHost = ""
    @State private var smtpPort = "587"
    @State private var colorHex = AccountPalette.colors[0].hex
    @State private var relayEnabled = true
    @State private var busy = false
    @State private var error: String?
    /// Outlook / Gmail: tokens from Microsoft or Google sign-in.
    @State private var oauthRefreshToken: String?
    @State private var oauthAccessToken: String?
    /// Gmail: fall back to an app password instead of Google sign-in.
    @State private var gmailAppPassword = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button("Cancelar") { dismiss() }.foregroundStyle(Palette.accent).buttonStyle(.plain)
                Spacer()
                Text("Agregar cuenta").font(.system(size: 16, weight: .semibold))
                Spacer()
                Color.clear.frame(width: 64, height: 1)
            }
            .frame(height: 40)

            ScrollView {
                VStack(spacing: 10) {
                    providerPicker
                    form
                    if usesOAuth { signInButton }
                    if kind == .gmail {
                        Button(gmailAppPassword ? "Usar Iniciar sesión con Google" : "Usar contraseña de aplicación") {
                            gmailAppPassword.toggle()
                            oauthRefreshToken = nil
                            error = nil
                        }
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.accent)
                        .buttonStyle(.plain)
                    }
                    if let help = Self.help[kind], !(kind == .gmail && !gmailAppPassword) {
                        helpCard(title: help.title, steps: help.steps)
                    }
                    colorCard
                    if let error {
                        Text(error).font(.system(size: 13)).foregroundStyle(Palette.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)

            Button(action: connect) {
                ZStack {
                    if busy { ProgressView().tint(.white) } else { Text("Conectar").font(.system(size: 16, weight: .semibold)) }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(canConnect ? Palette.accent : Palette.accent.opacity(0.4), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .foregroundStyle(.white)
                .shadow(color: Palette.accent.opacity(0.28), radius: 10, y: 8)
            }
            .buttonStyle(.plain)
            .disabled(!canConnect || busy)
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .background(Palette.ground.ignoresSafeArea())
        .onChange(of: kind) { _, k in
            name = Self.defaultName[k] ?? ""
            colorHex = AccountPalette.colors[[AccountKind.gmail, .icloud, .outlook, .imap].firstIndex(of: k) ?? 0].hex
            error = nil
            // A token from one provider never carries over to another account type.
            oauthRefreshToken = nil
            oauthAccessToken = nil
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 640)
        #endif
    }

    static let defaultName: [AccountKind: String] = [.gmail: "Personal", .icloud: "iCloud", .outlook: "Trabajo", .imap: "Dominio"]
    static let hint: [AccountKind: String] = [.gmail: "tu@gmail.com", .icloud: "tu@icloud.com", .outlook: "tu@empresa.com", .imap: "tu@midominio.mx"]
    static let help: [AccountKind: (title: String, steps: [String])] = [
        .gmail: ("Contraseña de aplicación de Google", [
            "Activa la verificación en dos pasos en tu cuenta de Google.",
            "Abre Seguridad › Contraseñas de aplicación y crea una llamada Gato.",
            "Pega aquí las 16 letras. No es tu contraseña normal.",
        ]),
        .icloud: ("Contraseña específica de app", [
            "Entra a account.apple.com con tu Apple ID.",
            "En Inicio de sesión y seguridad, crea una contraseña específica de app.",
            "Pégala aquí. Una sola sirve para este iPhone y tu Mac.",
        ]),
    ]

    private var canConnect: Bool {
        guard email.contains("@"), !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch kind {
        case _ where usesOAuth: return oauthRefreshToken != nil || model.isSample
        case .imap: return !password.isEmpty && !host.isEmpty && Int(port) != nil && Int(smtpPort) != nil
        default: return !password.isEmpty
        }
    }

    // MARK: Pieces

    private var providerPicker: some View {
        HStack(spacing: 3) {
            ForEach(AccountKind.allCases) { k in
                let on = k == kind
                Button { kind = k } label: {
                    Text(k.displayName)
                        .font(.system(size: 13, weight: on ? .semibold : .medium))
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(on ? Palette.card : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .shadow(color: on ? Palette.ink.opacity(0.14) : .clear, radius: 1.5, y: 1)
                        .foregroundStyle(Palette.ink)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Palette.segment, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Proveedor")
    }

    private var form: some View {
        VStack(spacing: 0) {
            formRow("Nombre") { TextField("", text: $name) }
            Divider().overlay(Palette.lines)
            formRow("Correo") {
                TextField(Self.hint[kind] ?? "", text: $email)
                    .textContentType(.emailAddress)
                    #if os(iOS)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }
            if !usesOAuth {
                Divider().overlay(Palette.lines)
                formRow(kind == .imap ? "Contraseña" : "Clave de app") {
                    SecureField("xxxx xxxx xxxx xxxx", text: $password).textContentType(.password)
                }
            }
            if kind == .imap {
                Divider().overlay(Palette.lines)
                formRow("Servidor") {
                    HStack(spacing: 10) {
                        TextField("mail.midominio.mx", text: $host)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                        Text("Puerto").font(.system(size: 12)).foregroundStyle(Palette.mute)
                        TextField("993", text: $port).frame(width: 44)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    }
                }
                Divider().overlay(Palette.lines)
                formRow("Salida SMTP") {
                    HStack(spacing: 10) {
                        TextField(host.isEmpty ? "smtp.midominio.mx" : host, text: $smtpHost)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                        Text("Puerto").font(.system(size: 12)).foregroundStyle(Palette.mute)
                        TextField("587", text: $smtpPort).frame(width: 44)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    }
                }
            }
        }
        .textFieldStyle(.plain)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func formRow(_ label: String, @ViewBuilder field: () -> some View) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 14)).frame(width: 88, alignment: .leading)
            field().font(.system(size: 15))
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
    }

    /// Outlook always signs in with Microsoft; Gmail with Google unless the user picked an app password.
    private var usesOAuth: Bool { kind == .outlook || (kind == .gmail && !gmailAppPassword) }

    private var oauthProvider: OAuthProvider { kind == .gmail ? .google : .microsoft }

    private var signInButton: some View {
        Button(action: signIn) {
            HStack(spacing: 8) {
                Image(systemName: oauthRefreshToken == nil ? "rectangle.portrait.and.arrow.right" : "checkmark.circle.fill")
                    .foregroundStyle(oauthRefreshToken == nil ? Palette.accent : Palette.okDot)
                Text(oauthRefreshToken == nil ? "Iniciar sesión con \(oauthProvider.displayName)"
                     : "Sesión iniciada con \(oauthProvider.displayName)")
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Palette.chipBorder, lineWidth: 1))
            .foregroundStyle(Palette.ink)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func helpCard(title: String, steps: [String]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: "key").font(.system(size: 14, weight: .semibold))
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .top, spacing: 9) {
                    Text("\(i + 1)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Palette.accent, in: Circle())
                    Text(step).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .foregroundStyle(Palette.accentDeep)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var colorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Color de la cuenta").font(.system(size: 14))
            HStack(spacing: 12) {
                ForEach(AccountPalette.colors, id: \.hex) { c in
                    let on = c.hex == colorHex
                    Button { colorHex = c.hex } label: {
                        Circle().fill(Color(hexString: c.hex)).frame(width: 30, height: 30)
                            .overlay(Circle().stroke(Palette.card, lineWidth: on ? 3 : 0).padding(0))
                            .overlay(Circle().stroke(Color(hexString: c.hex), lineWidth: on ? 2 : 0).padding(-3))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Color \(c.name)")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            Divider().overlay(Palette.lines)
            Toggle(isOn: $relayEnabled) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Avisos con el relay").font(.system(size: 14))
                    Text(model.relayPaired ? "Se envía sellada a tu servidor" : "Empareja el relay para recibir avisos")
                        .font(.system(size: 12)).foregroundStyle(Palette.mute)
                }
            }
            .tint(Palette.accent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: Actions

    private func makeAccount() -> Account {
        var account = Account.make(kind: kind, label: name.trimmingCharacters(in: .whitespaces),
                                   email: email.trimmingCharacters(in: .whitespaces).lowercased(), colorHex: colorHex,
                                   imapHost: kind == .imap ? host.trimmingCharacters(in: .whitespaces).lowercased() : nil,
                                   imapPort: kind == .imap ? Int(port) : nil, relayEnabled: relayEnabled)
        if usesOAuth { account.auth = .xoauth2 }
        if kind == .imap {
            // Empty SMTP host: most hosting uses the same server for both.
            let typed = smtpHost.trimmingCharacters(in: .whitespaces).lowercased()
            account.smtpHost = typed.isEmpty ? account.imapHost : typed
            account.smtpPort = Int(smtpPort) ?? 587
        }
        return account
    }

    private func connect() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            let account = makeAccount()
            do {
                switch kind {
                case _ where usesOAuth:
                    let refresh = oauthRefreshToken ?? ""
                    let token = oauthAccessToken ?? ""
                    try await model.addAccount(account, secret: refresh,
                                               credential: .oauth(username: account.username, accessToken: { token }))
                default:
                    // App passwords are shown with spaces by Google; IMAP ignores them, so strip.
                    let secret = kind == .imap ? password : password.replacingOccurrences(of: " ", with: "")
                    try await model.addAccount(account, secret: secret,
                                               credential: .password(username: account.username, password: secret))
                }
                dismiss()
            } catch {
                self.error = "No se pudo conectar: \(error.localizedDescription)"
            }
        }
    }

    private func signIn() {
        if model.isSample {
            oauthRefreshToken = "sample"
            return
        }
        guard let config = OAuthConfig.fromBundle(oauthProvider) else {
            error = OAuthError.notConfigured.errorDescription
            return
        }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            let oauth = OAuthClient(config: config)
            let pkce = PKCE.generate()
            do {
                let callback = try await webAuth.authenticate(
                    using: oauth.authorizationURL(pkce: pkce, loginHint: email.isEmpty ? nil : email),
                    callback: .customScheme(config.callbackScheme),
                    preferredBrowserSession: .ephemeral,
                    additionalHeaderFields: [:])
                let code = try oauth.authorizationCode(from: callback, pkce: pkce)
                let tokens = try await oauth.exchange(code: code, pkce: pkce)
                oauthRefreshToken = tokens.refreshToken
                oauthAccessToken = tokens.accessToken
            } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
                // User closed the sheet.
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
