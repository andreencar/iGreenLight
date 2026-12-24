import SwiftUI

struct SignInView: View {
    @EnvironmentObject var auth: AuthManager
    #if os(iOS)
    @State private var verificationPage: IdentifiedURL?
    #endif

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 28) {
                    VStack(spacing: 10) {
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 48, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.bottom, 6)
                            .accessibilityHidden(true)
                        Text("iGreenLight").font(.largeTitle.bold())
                        Text("Xbox Remote Play and Cloud Gaming")
                            .font(.title3).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    signIn
                    #if os(iOS)
                    PhonePadEntry()
                    #endif
                }
                .padding(28)
                .frame(maxWidth: 470)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background { ConsoleBackdrop().ignoresSafeArea() }
        .environment(\.colorScheme, .dark)
        #if os(iOS)
        .sheet(item: $verificationPage) { SafariView(url: $0.url).ignoresSafeArea() }
        #endif
        .onChange(of: auth.state) { _, new in
            if case .awaitingCode(let code, let url) = new { openVerification(code: code, url: url) }
        }
    }

    @ViewBuilder private var signIn: some View {
        switch auth.state {
        case .checking, .signingIn:
            ProgressView("Signing in…")
        case .awaitingCode(let code, let url):
            VStack(spacing: 12) {
                Text("The sign-in page opens with this code already filled in.\nIf it doesn't, go to \(url) and enter it:")
                    .font(.headline).multilineTextAlignment(.center).foregroundStyle(.white)
                Text(code).font(.system(size: 40, weight: .bold, design: .monospaced)).textSelection(.enabled).foregroundStyle(Xbox.brightGreen)
                    .minimumScaleFactor(0.5).lineLimit(1)
                VStack(spacing: 10) {
                    XboxButton(id: "signin-open", title: "Reopen sign-in page") { openVerification(code: code, url: url) }
                    XboxButton(id: "signin-cancel", title: "Cancel", prominent: false) { auth.cancelSignIn() }
                }
                ProgressView().controlSize(.small)
                Text("Waiting for you to finish signing in…").font(.caption).foregroundStyle(Xbox.secondaryText)
            }
        case .failed(let msg):
            Text(msg).foregroundStyle(.red).multilineTextAlignment(.center).frame(maxWidth: 460)
            if auth.canRetry { XboxButton(id: "signin-tryagain", title: "Try again") { auth.retry() } }
            XboxButton(id: "signin-retry", title: "Sign in with Microsoft", systemImage: "arrow.right.circle.fill", prominent: false) { auth.startSignIn() }
        default:
            XboxButton(id: "signin-start", title: "Sign in with Microsoft", systemImage: "arrow.right.circle.fill", prominent: false) { auth.startSignIn() }
            Text("Your sign-in tokens are stored in Keychain.")
                .font(.caption).foregroundStyle(Xbox.secondaryText).multilineTextAlignment(.center)
        }
    }

    /// Opens Microsoft's device-login page with the code prefilled (`?otc=`, the link Microsoft puts in its own QR codes).
    /// The code is also copied, in case the page ignores the parameter.
    private func openVerification(code: String, url: String) {
        Platform.copy(code)
        var c = URLComponents(string: url)
        let items = (c?.queryItems ?? []) + [URLQueryItem(name: "otc", value: code)]
        c?.queryItems = items
        let page = c?.url?.absoluteString ?? url
        #if os(iOS)
        // In-app Safari: leaving the app would suspend it and stall the sign-in polling.
        if let u = URL(string: page) { verificationPage = IdentifiedURL(url: u) }
        #else
        auth.openVerificationPage(page)
        #endif
    }
}
