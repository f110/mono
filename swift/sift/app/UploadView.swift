import AppKit
import AuthenticationServices
import Observation
import SiftGooglePhotos
import SiftLibrary
import SwiftUI

/// The state of the upload to Google Photos. Only one upload is executed at the same time.
@MainActor
@Observable
public final class UploadModel {
    public enum State: Equatable {
        case idle
        /// The user is asked for the permission by the browser.
        case authorizing
        case uploading(completed: Int, total: Int)
    }

    public private(set) var state = State.idle
    /// The reason why the upload couldn't be started.
    public private(set) var failure: String?

    private let model: BrowserModel
    private let configuration: AppConfiguration
    @ObservationIgnored private var task: Task<Void, Never>?

    init(model: BrowserModel, configuration: AppConfiguration) {
        self.model = model
        self.configuration = configuration
    }

    func plan(_ ids: [Int64]) async -> UploadPlan? {
        failure = nil
        let library = model.library
        do {
            return try await Task.detached(priority: .userInitiated) { try UploadPlan(library: library, ids: ids) }.value
        } catch {
            failure = "\(error)"
            return nil
        }
    }

    /// Uploads the files in the background after the user gives the permission.
    func start(_ plan: UploadPlan, rule: AlbumRule, clientID: String, onAuthorized: @escaping () -> Void) {
        guard state == .idle else { return }
        state = .authorizing
        failure = nil
        let (transport, authenticate) = (configuration.transport, configuration.authenticate)
        let authorizer = Authorizer(clientID: clientID, store: configuration.tokenStore, transport: transport) { try await authenticate($0, $1) }
        let client = Client(transport: transport) { try await authorizer.accessToken() }
        let uploader = Uploader(library: model.library, client: client)
        task = Task {
            defer { state = .idle }
            do {
                try await authorizer.authorize()
                try Task.checkCancellation()
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    failure = "\(error)"
                }
                return
            }
            state = .uploading(completed: 0, total: plan.files.count)
            onAuthorized()
            do {
                let failures = try await uploader.upload(plan, rule: rule) { await self.advance() }
                if !failures.isEmpty {
                    let details = failures.prefix(3).map { "\($0.name): \($0.message)" }.joined(separator: ", ")
                    model.errorMessages.append(BrowserModel.ErrorMessage(title: "\(failures.count)枚の写真をアップロードできません", details: details))
                }
            } catch {
                guard !Task.isCancelled else { return }
                model.errorMessages.append(BrowserModel.ErrorMessage(title: "Google Photosへのアップロードを中断しました", details: error.localizedDescription))
            }
        }
    }

    func cancel() {
        task?.cancel()
    }

    private func advance() {
        guard case .uploading(let completed, let total) = state else { return }
        state = .uploading(completed: completed + 1, total: total)
    }
}

/// Decides the albums of the selected photos before the upload.
struct UploadView: View {
    let uploads: UploadModel
    let ids: [Int64]
    let defaults: UserDefaults
    let close: () -> Void

    @AppStorage private var clientID: String
    @State private var template: String
    @State private var plan: UploadPlan?

    init(uploads: UploadModel, ids: [Int64], defaults: UserDefaults, close: @escaping () -> Void) {
        self.uploads = uploads
        self.ids = ids
        self.defaults = defaults
        self.close = close
        _template = State(initialValue: defaults.string(forKey: AppConfiguration.albumTemplateKey) ?? AlbumRule().template)
        _clientID = AppStorage(wrappedValue: "", AppConfiguration.googleClientIDKey, store: defaults)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if let plan {
                    Section("Google Photosにアップロード") {
                        LabeledContent("送信するJPEG", value: count(plan.files.count)).accessibilityIdentifier("upload-count")
                        ForEach(skipped(plan), id: \.reason) { LabeledContent($0.reason, value: count($0.count)) }
                    }
                    Section {
                        TextField("アルバム名", text: $template, prompt: Text("アルバムに入れない")).accessibilityIdentifier("upload-album")
                    } footer: {
                        Text(
                            """
                            \(AlbumRule.placeholders.joined(separator: "、")) は撮影日時の年、月、日に置き換わります。\
                            Siftの外で作成したアルバムには追加できないため、同じ名前でもSiftのアルバムを別に作成します。
                            """
                        )
                        .foregroundStyle(.secondary)
                    }
                    Section("アルバムごとの枚数") {
                        ForEach(plan.albums(rule), id: \.title) { album in
                            LabeledContent(album.title ?? "アルバムに入れない", value: count(album.files.count))
                                .accessibilityIdentifier("upload-album-\(album.title ?? "")")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(uploads.state != .idle)
            HStack {
                if uploads.state == .authorizing {
                    ProgressView().controlSize(.small)
                    Text("ブラウザでGoogleアカウントへのアクセスを許可してください")
                } else if clientID.isEmpty {
                    Text("設定でOAuthのクライアントIDを入力してください").accessibilityIdentifier("upload-unavailable")
                } else if let failure = uploads.failure {
                    Text(failure).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("upload-failure")
                }
                Spacer()
                Button("キャンセル", role: .cancel) {
                    uploads.cancel()
                    close()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("upload-cancel")
                Button("アップロード") {
                    guard let plan else { return }
                    defaults.set(template, forKey: AppConfiguration.albumTemplateKey)
                    uploads.start(plan, rule: rule, clientID: clientID, onAuthorized: close)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan?.files.isEmpty != false || clientID.isEmpty || uploads.state != .idle)
                .accessibilityIdentifier("upload-start")
            }
            .padding()
        }
        .frame(width: 520, height: 460)
        .task { plan = await uploads.plan(ids) }
    }

    private var rule: AlbumRule { AlbumRule(template: template) }

    private func count(_ value: Int) -> String {
        "\(value.formatted())枚"
    }

    private func skipped(_ plan: UploadPlan) -> [(reason: String, count: Int)] {
        [
            ("アップロード済みのため送信しない", plan.uploadedCount), ("JPEGがないため送信しない", plan.unsupportedCount),
            ("ボリュームが未接続のため送信しない", plan.offlineCount),
        ].filter { $0.1 > 0 }
    }
}

/// Opens the page of the authorization by the default browser.
@MainActor
final class WebAuthentication: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, any Error>?

    func start(_ url: URL, callbackScheme: String) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                // The handler is called on any thread.
                let session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme)) { @Sendable url, error in
                    let result = url.map { Result.success($0) } ?? .failure(error ?? CancellationError())
                    Task { @MainActor in self.finish(result) }
                }
                session.presentationContextProvider = self
                self.session = session
                if !session.start() {
                    finish(.failure(GooglePhotosError("ブラウザで認証を開始できません")))
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.session?.cancel()
                self.finish(.failure(CancellationError()))
            }
        }
    }

    /// Only the first result is used because it isn't documented whether the handler is called when the session is cancelled by the application.
    private func finish(_ result: Result<URL, any Error>) {
        if case .failure(ASWebAuthenticationSessionError.canceledLogin) = result {
            continuation?.resume(throwing: CancellationError())
        } else {
            continuation?.resume(with: result)
        }
        continuation = nil
        session = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.mainWindow ?? ASPresentationAnchor()
    }
}
