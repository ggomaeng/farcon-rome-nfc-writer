import SwiftUI
import CoreNFC

// MARK: - Models

struct WriteTarget: Codable, Identifiable, Equatable {
    let fid: Int
    let username: String
    let displayName: String
    let url: String
    var id: Int { fid }
}

struct TargetsResponse: Codable {
    let targets: [WriteTarget]
    let scriptWritten: [String]
}

// MARK: - Progress (UserDefaults)

final class ProgressStore: ObservableObject {
    @Published private(set) var phoneWritten: Set<Int> = []
    private let key = "farcon-nfc-phone-written-v1"

    init() {
        if let arr = UserDefaults.standard.array(forKey: key) as? [Int] {
            phoneWritten = Set(arr)
        }
    }

    func mark(_ fid: Int) {
        phoneWritten.insert(fid)
        save()
    }

    func unmark(_ fid: Int) {
        phoneWritten.remove(fid)
        save()
    }

    func reset() {
        phoneWritten = []
        save()
    }

    private func save() {
        UserDefaults.standard.set(Array(phoneWritten), forKey: key)
    }
}

// MARK: - NFC Writer

final class NFCWriter: NSObject, ObservableObject, NFCTagReaderSessionDelegate {
    enum WriteState: Equatable {
        case idle
        case writing(fid: Int)
        case success(fid: Int)
        case failure(fid: Int, message: String)
    }

    @Published var state: WriteState = .idle
    var onSuccess: ((Int) -> Void)?

    private var session: NFCTagReaderSession?
    private var pendingURL: URL?
    private var pendingFid: Int?

    func write(url: URL, fid: Int) {
        guard NFCTagReaderSession.readingAvailable else {
            state = .failure(fid: fid, message: "This iPhone does not support NFC")
            return
        }
        pendingURL = url
        pendingFid = fid
        DispatchQueue.main.async { self.state = .writing(fid: fid) }

        let s = NFCTagReaderSession(pollingOption: [.iso14443], delegate: self, queue: nil)
        s?.alertMessage = "Hold card flat on the back of the iPhone (top edge)"
        s?.begin()
        session = s
    }

    // MARK: NFCTagReaderSessionDelegate

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        DispatchQueue.main.async {
            switch self.state {
            case .success, .failure:
                return
            case .writing(let fid):
                let nfcErr = error as? NFCReaderError
                if nfcErr?.code == .readerSessionInvalidationErrorUserCanceled {
                    self.state = .idle
                } else {
                    self.state = .failure(fid: fid, message: error.localizedDescription)
                }
            case .idle:
                return
            }
        }
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let tag = tags.first, case .miFare(let mifareTag) = tag else {
            session.invalidate(errorMessage: "Tag is not MIFARE / NTAG")
            self.publishFailure("Tag is not MIFARE / NTAG")
            return
        }

        session.connect(to: tag) { error in
            if let error = error {
                let msg = "Connect: \(error.localizedDescription)"
                session.invalidate(errorMessage: msg)
                self.publishFailure(msg)
                return
            }

            mifareTag.queryNDEFStatus { ndefStatus, _, error in
                if let error = error {
                    let msg = "Query: \(error.localizedDescription)"
                    session.invalidate(errorMessage: msg)
                    self.publishFailure(msg)
                    return
                }
                guard ndefStatus == .readWrite else {
                    let msg = ndefStatus == .readOnly ? "Tag is locked (read-only)" : "Tag is not NDEF"
                    session.invalidate(errorMessage: msg)
                    self.publishFailure(msg)
                    return
                }

                guard
                    let url = self.pendingURL,
                    let fid = self.pendingFid,
                    let payload = NFCNDEFPayload.wellKnownTypeURIPayload(url: url)
                else {
                    let msg = "Internal: missing payload"
                    session.invalidate(errorMessage: msg)
                    self.publishFailure(msg)
                    return
                }

                let message = NFCNDEFMessage(records: [payload])
                mifareTag.writeNDEF(message) { error in
                    if let error = error {
                        let msg = "Write: \(error.localizedDescription)"
                        session.invalidate(errorMessage: msg)
                        self.publishFailure(msg)
                    } else {
                        session.alertMessage = "✓ Wrote FID \(fid)"
                        session.invalidate()
                        DispatchQueue.main.async {
                            self.state = .success(fid: fid)
                            self.onSuccess?(fid)
                        }
                    }
                }
            }
        }
    }

    private func publishFailure(_ message: String) {
        DispatchQueue.main.async {
            if let fid = self.pendingFid {
                self.state = .failure(fid: fid, message: message)
            } else {
                self.state = .idle
            }
        }
    }
}

// MARK: - Targets loader

@MainActor
final class TargetsLoader: ObservableObject {
    @Published var targets: [WriteTarget] = []
    @Published var scriptWritten: Set<Int> = []
    @Published var isLoading = true
    @Published var loadError: String?

    private let endpoint = URL(string: "https://farcon.vercel.app/api/nfc-targets")!

    func load() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            var request = URLRequest(url: endpoint)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, _) = try await URLSession.shared.data(for: request)
            let decoded = try JSONDecoder().decode(TargetsResponse.self, from: data)
            self.targets = decoded.targets
            self.scriptWritten = Set(decoded.scriptWritten.compactMap(Int.init))
        } catch {
            self.loadError = error.localizedDescription
        }
    }
}

// MARK: - Views

struct ContentView: View {
    @StateObject private var loader = TargetsLoader()
    @StateObject private var progress = ProgressStore()
    @StateObject private var writer = NFCWriter()
    @State private var overrideFidText = ""
    @State private var cursorIndex: Int? = nil

    private var completedSet: Set<Int> {
        loader.scriptWritten.union(progress.phoneWritten)
    }

    private var remaining: [WriteTarget] {
        loader.targets.filter { !completedSet.contains($0.fid) }
    }

    private var overrideTarget: WriteTarget? {
        guard let fid = Int(overrideFidText.trimmingCharacters(in: .whitespaces)) else { return nil }
        return loader.targets.first(where: { $0.fid == fid })
    }

    private var active: WriteTarget? {
        if let target = overrideTarget { return target }
        guard let i = cursorIndex, i >= 0, i < loader.targets.count else { return nil }
        return loader.targets[i]
    }

    private var activeIsCompleted: Bool {
        guard let target = active else { return false }
        return completedSet.contains(target.fid)
    }

    private var eyebrowText: String {
        if overrideTarget != nil { return "MANUAL WRITE" }
        if activeIsCompleted { return "REVIEW" }
        return "NEXT"
    }

    private func firstUnwrittenIndex() -> Int? {
        for (i, t) in loader.targets.enumerated() where !completedSet.contains(t.fid) {
            return i
        }
        return nil
    }

    private func goPrevious() {
        guard let i = cursorIndex, i > 0 else { return }
        cursorIndex = i - 1
        writer.state = .idle
    }

    private func goNext() {
        guard let i = cursorIndex, i < loader.targets.count - 1 else { return }
        cursorIndex = i + 1
        writer.state = .idle
    }

    private func advanceToNextUnwritten() {
        guard let i = cursorIndex else {
            cursorIndex = firstUnwrittenIndex()
            return
        }
        for j in (i + 1)..<loader.targets.count where !completedSet.contains(loader.targets[j].fid) {
            cursorIndex = j
            return
        }
        // No unwritten after current — try wrapping back to find any remaining.
        cursorIndex = firstUnwrittenIndex()
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header

                if loader.isLoading {
                    ProgressView().padding()
                } else if let err = loader.loadError {
                    errorView(err)
                } else if let target = active {
                    if overrideTarget == nil {
                        navigationBar
                    }
                    cardView(target)
                    writeButton(target)
                    if overrideTarget == nil {
                        Button("Skip this card") {
                            progress.mark(target.fid)
                            writer.state = .idle
                            advanceToNextUnwritten()
                        }
                        .foregroundColor(.purple)
                    } else {
                        Button("Clear override") {
                            overrideFidText = ""
                        }
                        .foregroundColor(.purple)
                    }
                    statusView
                } else {
                    allDoneView
                }

                tools
            }
            .padding()
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            writer.onSuccess = { [weak progress] fid in
                progress?.mark(fid)
            }
            await loader.load()
            if cursorIndex == nil {
                cursorIndex = firstUnwrittenIndex() ?? 0
            }
        }
        .onChange(of: writer.state) { newState in
            if case .success = newState, overrideTarget == nil {
                advanceToNextUnwritten()
            }
        }
    }

    // MARK: navigation

    @ViewBuilder
    private var navigationBar: some View {
        HStack {
            Button {
                goPrevious()
            } label: {
                Label("Prev", systemImage: "chevron.left")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.medium))
            }
            .disabled(cursorIndex.map { $0 <= 0 } ?? true)
            .opacity((cursorIndex ?? 0) <= 0 ? 0.4 : 1)

            Spacer()

            if let i = cursorIndex {
                Text("#\(i + 1) of \(loader.targets.count)")
                    .font(.caption)
                    .foregroundColor(.gray)
            }

            Spacer()

            Button {
                goNext()
            } label: {
                Label("Next", systemImage: "chevron.right")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.medium))
                    .environment(\.layoutDirection, .rightToLeft)
            }
            .disabled(cursorIndex.map { $0 >= loader.targets.count - 1 } ?? true)
            .opacity((cursorIndex ?? 0) >= loader.targets.count - 1 ? 0.4 : 1)
        }
        .foregroundColor(.purple)
        .padding(.vertical, 4)
    }

    // MARK: header

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("FARCON NFC WRITER")
                .font(.caption)
                .foregroundColor(.gray)
            HStack(alignment: .firstTextBaseline) {
                Text("\(completedSet.count)")
                    .font(.title.weight(.bold))
                Text("/ \(loader.targets.count) written")
                    .font(.title3)
                    .foregroundColor(.gray)
                Spacer()
                Text("\(remaining.count) left")
                    .font(.subheadline)
                    .foregroundColor(.gray)
            }
            ProgressView(
                value: Double(completedSet.count),
                total: max(Double(loader.targets.count), 1)
            )
            .tint(.purple)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: card

    @ViewBuilder
    private func cardView(_ target: WriteTarget) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(eyebrowText)
                    .font(.caption)
                    .foregroundColor(.gray)
                if activeIsCompleted && overrideTarget == nil {
                    Text("✓ ALREADY WRITTEN")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.green)
                }
            }
            Text("FID \(target.fid)")
                .font(.system(size: 44, weight: .bold))
            Text("@\(target.username)")
                .font(.title2)
                .foregroundColor(Color(red: 0.75, green: 0.5, blue: 1.0))
            if target.displayName.lowercased() != target.username.lowercased() {
                Text(target.displayName)
                    .font(.body)
                    .foregroundColor(.gray)
            }
            Text(target.url)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.gray)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(
            LinearGradient(
                colors: [Color(red: 0.10, green: 0.04, blue: 0.15), Color(red: 0.16, green: 0.07, blue: 0.25)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.purple.opacity(0.3), lineWidth: 1)
        )
        .foregroundColor(.white)
    }

    // MARK: write button

    @ViewBuilder
    private func writeButton(_ target: WriteTarget) -> some View {
        Button {
            guard let url = URL(string: target.url) else { return }
            writer.write(url: url, fid: target.fid)
        } label: {
            Text(buttonLabel)
                .font(.title2.weight(.semibold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(
                    LinearGradient(
                        colors: [Color.purple, Color(red: 0.29, green: 0.05, blue: 0.38)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .cornerRadius(14)
        }
        .disabled(isWriting)
        .opacity(isWriting ? 0.6 : 1)
    }

    private var isWriting: Bool {
        if case .writing = writer.state { return true }
        return false
    }

    private var buttonLabel: String {
        if case .writing = writer.state { return "Hold card to back of iPhone…" }
        return "Tap to Write"
    }

    // MARK: status

    @ViewBuilder
    private var statusView: some View {
        switch writer.state {
        case .idle:
            EmptyView()
        case .writing:
            EmptyView()
        case .success(let fid):
            Text("✓ Wrote FID \(fid). Lift card and continue.")
                .font(.callout)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.15))
                .foregroundColor(.green)
                .cornerRadius(10)
        case .failure(let fid, let msg):
            VStack(alignment: .leading, spacing: 4) {
                Text("✗ FID \(fid)")
                    .font(.callout.weight(.semibold))
                Text(msg)
                    .font(.caption)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.15))
            .foregroundColor(.red)
            .cornerRadius(10)
        }
    }

    // MARK: all-done / error

    @ViewBuilder
    private var allDoneView: some View {
        VStack(spacing: 12) {
            Text("🎉")
                .font(.system(size: 64))
            Text("All cards written")
                .font(.title2.weight(.semibold))
                .foregroundColor(.white)
        }
        .padding(40)
    }

    @ViewBuilder
    private func errorView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Text("Failed to load targets")
                .font(.headline)
                .foregroundColor(.red)
            Text(message)
                .font(.caption)
                .foregroundColor(.gray)
            Button("Retry") {
                Task { await loader.load() }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    // MARK: tools

    @ViewBuilder
    private var tools: some View {
        DisclosureGroup("Tools") {
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Override FID (write out of stack order)")
                        .font(.caption)
                        .foregroundColor(.gray)
                    TextField("e.g. 725", text: $overrideFidText)
                        .keyboardType(.numberPad)
                        .padding(10)
                        .background(Color.white.opacity(0.08))
                        .cornerRadius(8)
                }
                Button("Refresh from server") {
                    Task { await loader.load() }
                }
                Button("Reset local progress") {
                    progress.reset()
                }
                .foregroundColor(.red)
                Text("Local: \(progress.phoneWritten.count) | Server: \(loader.scriptWritten.count)")
                    .font(.caption)
                    .foregroundColor(.gray)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, 8)
        }
        .padding()
        .background(Color.white.opacity(0.04))
        .cornerRadius(10)
        .foregroundColor(.white)
    }
}
