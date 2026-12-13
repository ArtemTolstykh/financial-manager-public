import SwiftUI

struct SignInView: View {
    @Binding var address: String
    let session: MobileSession
    @Environment(\.colorScheme) private var scheme
    @FocusState private var passwordFocused: Bool
    @State private var accepting = false
    @State private var login = ""
    @State private var invitation = ""
    @State private var password = ""

    init(address: Binding<String>, session: MobileSession) {
        _address = address
        self.session = session
        #if DEBUG
        // Simulator UI tests supply synthetic credentials without recording password keystrokes.
        let fixture = ProcessInfo.processInfo.environment
        if let testPassword = fixture["FM_UI_PASSWORD"] {
            let code = fixture["FM_UI_INVITATION"]
            _accepting = State(initialValue: code != nil)
            _invitation = State(initialValue: code ?? "")
            _login = State(initialValue: fixture["FM_UI_LOGIN"] ?? "")
            _password = State(initialValue: testPassword)
        }
        #endif
    }

    var body: some View {
        let colors = FinanceColors(scheme)
        NavigationStack {
            Form {
                Section("Сервер") {
                    TextField("Адрес HTTPS", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section(accepting ? "Приглашение" : "Учётная запись") {
                    if accepting {
                        SecureField("Код приглашения", text: $invitation)
                            .accessibilityIdentifier("invitation-code")
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        TextField("Имя пользователя", text: $login)
                            .accessibilityIdentifier("login-name")
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    SecureField(accepting ? "Новый пароль" : "Пароль", text: $password)
                        .accessibilityIdentifier("login-password")
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($passwordFocused)
                        .submitLabel(.go)
                        .onSubmit(submit)
                    if accepting {
                        Text("От 12 до 128 символов.").font(.footnote).foregroundStyle(colors.secondary)
                    }
                    Button(accepting ? "Создать аккаунт" : "Войти", action: submit)
                        .accessibilityIdentifier("submit-session")
                        .disabled(!canSubmit)
                }
                Section {
                    Button(accepting ? "Вернуться ко входу" : "Принять приглашение") {
                        accepting.toggle()
                        invitation = ""
                        password = ""
                    }
                    .accessibilityIdentifier("toggle-invitation")
                    if let message = session.message {
                        Text(message).foregroundStyle(colors.error)
                        Button("Восстановить сессию") {
                            Task { await session.restore(address: address) }
                        }
                    }
                }
            }
            .disabled(session.busy)
            .scrollContentBackground(.hidden)
            .background(colors.background)
            .navigationTitle(accepting ? "Создание аккаунта" : "Вход")
            .overlay {
                if session.busy { ProgressView().padding().background(.regularMaterial, in: Capsule()) }
            }
        }
        .tint(colors.accent)
    }

    private var canSubmit: Bool {
        (accepting ? !invitation.isEmpty && password.count >= 12 : !login.isEmpty && !password.isEmpty)
    }

    private func submit() {
        guard canSubmit, !session.busy else { return }
        let submittedLogin = login
        let submittedPassword = password
        let submittedInvitation = accepting ? invitation : nil
        passwordFocused = false
        Task {
            await session.signIn(address: address, login: submittedLogin, password: submittedPassword,
                                 invitation: submittedInvitation)
            password = ""
        }
    }
}
