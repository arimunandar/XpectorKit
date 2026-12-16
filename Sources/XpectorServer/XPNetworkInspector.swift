import SwiftUI
import UIKit
import ObjectiveC
import XpectorKit

// On-device network inspector (Wormholy-style): a live list of captured
// requests + a detail view with headers / request / response / cURL, copy
// buttons, and a Postman-style JSON viewer. Reads the raw capture buffer so the
// developer sees full-fidelity traffic for their own app — nothing leaves the
// device. Present with `XpectorServer.shared.presentInspector()` /
// `presentNetworkInspector()`, or enable shake-to-open via `enableShakeToInspect()`.

// MARK: - Store

final class XPNetworkInspectorStore: ObservableObject {
    @Published private(set) var entries: [XPNetworkEntry]
    private var observerID: UUID?

    init() {
        entries = XPNetworkCapture.shared.liveEntries().reversed()
        observerID = XPNetworkCapture.shared.addObserver { [weak self] entry in
            DispatchQueue.main.async {
                guard let self else { return }
                if let idx = self.entries.firstIndex(where: { $0.id == entry.id }) {
                    self.entries[idx] = entry
                } else {
                    self.entries.insert(entry, at: 0)
                }
            }
        }
    }

    deinit {
        if let observerID { XPNetworkCapture.shared.removeObserver(observerID) }
    }

    func clear() {
        XPNetworkCapture.shared.clearBuffer()
        entries = []
    }
}

// MARK: - Status pill

/// A failed request carries no status code, so a bare `statusCode` reads as an
/// empty row. Surface it as `ERR` in red — the same treatment the web viewers
/// give it — so a transport failure is never mistaken for a blank.
private extension XPNetworkEntry {
    var statusPillText: String {
        if error != nil { return "ERR" }
        return statusCode == 0 ? "—" : "\(statusCode)"
    }

    var statusPillColor: Color {
        error != nil ? XPTheme.red : XPTheme.status(statusCode)
    }
}

// MARK: - List

struct XPNetworkInspectorView: View {
    @StateObject private var store = XPNetworkInspectorStore()
    @State private var search = ""
    let onClose: () -> Void

    private var filtered: [XPNetworkEntry] {
        guard !search.isEmpty else { return store.entries }
        return store.entries.filter { $0.url.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        XPPanelScaffold(title: "Network", onClear: { store.clear() }, onClose: onClose) {
            XPSearchField(placeholder: "Filter by URL", text: $search)
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
            if filtered.isEmpty {
                XPEmptyState(icon: "network", text: store.entries.isEmpty ? "No requests captured yet" : "No matches")
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filtered) { entry in
                            NavigationLink(destination: XPNetworkEntryDetail(entry: entry)) {
                                XPNetworkRow(entry: entry)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 16)
                }
            }
        }
    }
}

private struct XPNetworkRow: View {
    let entry: XPNetworkEntry
    private var path: String {
        guard let u = URL(string: entry.url) else { return entry.url }
        return (u.path.isEmpty ? "/" : u.path)
    }
    private var host: String { URL(string: entry.url)?.host ?? "" }

    var body: some View {
        XPCard(padding: 11) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        XPPill(text: entry.statusPillText, color: entry.statusPillColor)
                        XPPill(text: entry.method.uppercased(), color: XPTheme.method(entry.method))
                        Spacer(minLength: 4)
                        Text("\(Int(entry.durationMs))ms")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(entry.durationMs > 1000 ? XPTheme.orange : XPTheme.txt3)
                    }
                    Text(path).font(.system(size: 13, design: .monospaced)).foregroundColor(XPTheme.txt).lineLimit(1)
                    Text(host).font(.system(size: 10, design: .monospaced)).foregroundColor(XPTheme.txt3).lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundColor(XPTheme.txt3)
            }
        }
    }
}

// MARK: - Detail

struct XPNetworkEntryDetail: View {
    let entry: XPNetworkEntry
    @State private var tab = 0
    /// The rule now answering this request's method and path, re-read after each pick.
    @State private var activeMock: XPMockRule?

    var body: some View {
        ZStack {
            XPTheme.bg.ignoresSafeArea()
            VStack(spacing: 12) {
                XPCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 7) {
                            XPPill(text: entry.statusPillText, color: entry.statusPillColor)
                            XPPill(text: entry.method.uppercased(), color: XPTheme.method(entry.method))
                            Spacer()
                            Text("\(Int(entry.durationMs))ms · \(entry.bytesReceived) B")
                                .font(.system(size: 11, design: .monospaced)).foregroundColor(XPTheme.txt3)
                        }
                        Text(entry.url).font(.system(size: 12.5, design: .monospaced))
                            .foregroundColor(XPTheme.txt).textSelection(.enabled).lineLimit(3)
                    }
                }

                Picker("", selection: $tab) {
                    Text("Headers").tag(0)
                    Text("Request").tag(1)
                    Text("Response").tag(2)
                    Text("cURL").tag(3)
                }
                .pickerStyle(.segmented)

                tabContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        .navigationTitle("Request")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { mockMenu } }
        .onAppear(perform: readActiveMock)
    }

    /// Picks what this request's method and path get next time, without the agent API.
    private var mockMenu: some View {
        Menu {
            ForEach(XPMockCase.allCases, id: \.self) { mockCase in
                if let rule = mockCase.rule(for: entry) {
                    Button(mockCase.title) {
                        XPMockStore.shared.set(rule)
                        readActiveMock()
                    }
                }
            }
            if let activeMock {
                Button("Remove this mock", role: .destructive) {
                    XPMockStore.shared.remove(id: activeMock.id)
                    readActiveMock()
                }
            }
            if !XPMockStore.shared.all().isEmpty {
                Button("Remove all mocks", role: .destructive) {
                    XPMockStore.shared.removeAll()
                    readActiveMock()
                }
            }
        } label: {
            Text(activeMock == nil ? "Mock" : "Mocked")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(activeMock == nil ? XPTheme.accent : XPTheme.red)
        }
        .disabled(XPMockCase.key(for: entry) == nil)
    }

    private func readActiveMock() {
        guard let key = XPMockCase.key(for: entry) else { activeMock = nil; return }
        activeMock = XPMockStore.shared.all().last { $0.matches(method: key.method, path: key.path) }
    }

    @ViewBuilder private var tabContent: some View {
        switch tab {
        case 0:
            ScrollView {
                VStack(spacing: 12) {
                    if let err = entry.error {
                        XPCard { Text(err).font(.system(size: 12)).foregroundColor(XPTheme.red).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                    XPInspectorSection(title: "Request Headers", copyText: headerText(entry.requestHeaders)) {
                        XPHeaderList(headers: entry.requestHeaders)
                    }
                    XPInspectorSection(title: "Response Headers", copyText: headerText(entry.responseHeaders)) {
                        XPHeaderList(headers: entry.responseHeaders)
                    }
                }
                .padding(.bottom, 16)
            }
        case 1:
            XPBodyTab(title: "Request Body", text: entry.requestBodyPreview, formFields: requestFormFields)
        case 2:
            XPBodyTab(title: "Response Body", text: entry.responseBodyPreview)
        default:
            XPBodyTab(title: "cURL", text: buildCurl(entry), isJSON: false, tint: XPTheme.orange)
        }
    }

    /// Decoded fields when the request body is an `application/x-www-form-urlencoded`
    /// payload — `nil` for JSON and everything else, which the body tab renders as before.
    private var requestFormFields: [XPFormField]? {
        guard let body = entry.requestBodyPreview, !body.isEmpty,
              !XPInspectorJSON.isLikelyJSON(body),
              xpIsFormBody(contentType: entry.requestHeaders.first { $0.key.lowercased() == "content-type" }?.value,
                           body: body)
        else { return nil }
        return xpParseFormFields(body)
    }

    private func headerText(_ headers: [String: String]) -> String? {
        guard !headers.isEmpty else { return nil }
        return headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
    }
}

private struct XPInspectorSection<Content: View>: View {
    let title: String
    let copyText: String?
    let content: Content
    @State private var copied = false

    init(title: String, copyText: String?, @ViewBuilder content: () -> Content) {
        self.title = title
        self.copyText = copyText
        self.content = content()
    }

    var body: some View {
        XPCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title.uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(XPTheme.txt3)
                    Spacer()
                    if let copyText, !copyText.isEmpty {
                        Button {
                            UIPasteboard.general.string = copyText
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(copied ? XPTheme.accent : XPTheme.txt2)
                        }
                    }
                }
                content
            }
        }
    }
}

private struct XPHeaderList: View {
    let headers: [String: String]
    var body: some View {
        if headers.isEmpty {
            Text("None").font(.system(size: 12)).foregroundColor(XPTheme.txt3)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(headers.sorted { $0.key < $1.key }, id: \.key) { k, v in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(k).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundColor(XPTheme.txt)
                        Text(xpReadableValue(v)).font(.system(size: 11, design: .monospaced)).foregroundColor(XPTheme.txt2).textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

// MARK: - Body tab (UITextView-backed for speed + no truncation on large bodies)

private struct XPBodyTab: View {
    let title: String
    let text: String?
    var isJSON: Bool = true
    var formFields: [XPFormField]? = nil
    var tint: Color? = nil
    @State private var copied = false

    /// Copy what is on screen: the decoded table for a form body, the raw text otherwise.
    private var copyText: String {
        if let formFields { return XPInspectorJSON.formText(formFields) }
        return text ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundColor(XPTheme.txt3)
                Spacer()
                if let t = text, !t.isEmpty {
                    Button {
                        UIPasteboard.general.string = copyText
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(copied ? XPTheme.accent : XPTheme.txt2)
                    }
                }
            }
            if let t = text, !t.isEmpty {
                XPCodeView(source: t, isJSON: isJSON && formFields == nil && XPInspectorJSON.isLikelyJSON(t),
                           formFields: formFields, tint: tint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(XPTheme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(XPTheme.line, lineWidth: 1))
            } else {
                XPEmptyState(icon: "doc.text", text: "Empty")
            }
        }
        .padding(.bottom, 12)
    }
}

/// Renders code/JSON in a UITextView — native lazy glyph layout handles large
/// bodies without the truncation/stutter of thousands of SwiftUI Text views.
private struct XPCodeView: View {
    let source: String
    let isJSON: Bool
    var formFields: [XPFormField]? = nil
    var tint: Color? = nil
    @State private var attributed: NSAttributedString?

    var body: some View {
        Group {
            if let attributed {
                XPTextViewRep(attributed: attributed)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Formatting…").font(.system(size: 12)).foregroundColor(XPTheme.txt3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            guard attributed == nil else { return }
            let src = source
            let json = isJSON
            let fields = formFields
            let fixed: UIColor? = tint.map { UIColor($0) }
            DispatchQueue.global(qos: .userInitiated).async {
                let result: NSAttributedString
                if let fields {
                    result = XPInspectorJSON.attributedForm(fields)
                } else if json {
                    result = XPInspectorJSON.attributedJSON(XPInspectorJSON.pretty(src))
                } else {
                    result = XPInspectorJSON.attributedPlain(src, color: fixed)
                }
                DispatchQueue.main.async { self.attributed = result }
            }
        }
    }
}

private struct XPTextViewRep: UIViewRepresentable {
    let attributed: NSAttributedString
    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        tv.textContainer.lineFragmentPadding = 0
        tv.alwaysBounceVertical = true
        tv.indicatorStyle = .white
        tv.contentInsetAdjustmentBehavior = .always
        return tv
    }
    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.attributedText !== attributed { tv.attributedText = attributed }
    }
}

private enum XPInspectorJSON {
    static func isLikelyJSON(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }

    /// Order-preserving pretty-printer that also tolerates truncated previews.
    static func pretty(_ text: String) -> String {
        var result = ""
        var indent = 0
        var inString = false
        var escaped = false
        func pad(_ n: Int) -> String { String(repeating: "  ", count: max(0, n)) }
        for ch in text {
            if escaped { result.append(ch); escaped = false; continue }
            if ch == "\\" { result.append(ch); escaped = true; continue }
            if ch == "\"" { inString.toggle(); result.append(ch); continue }
            if inString { result.append(ch); continue }
            switch ch {
            case "{", "[": indent += 1; result.append(ch); result.append("\n"); result.append(pad(indent))
            case "}", "]": indent -= 1; result.append("\n"); result.append(pad(indent)); result.append(ch)
            case ",": result.append(","); result.append("\n"); result.append(pad(indent))
            case ":": result.append(": ")
            case " ", "\n", "\r", "\t": break
            default: result.append(ch)
            }
        }
        return result
    }

    private static let regex = try? NSRegularExpression(
        pattern: #"("(?:\\.|[^"\\])*"\s*:)|("(?:\\.|[^"\\])*")|\b(true|false|null)\b|(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)"#
    )

    private static let codeFont = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let cKey = UIColor(red: 0.878, green: 0.424, blue: 0.459, alpha: 1)
    private static let cStr = UIColor(red: 0.596, green: 0.765, blue: 0.475, alpha: 1)
    private static let cNum = UIColor(red: 0.820, green: 0.604, blue: 0.400, alpha: 1)
    private static let cLit = UIColor(red: 0.337, green: 0.714, blue: 0.761, alpha: 1)
    private static let cBase = UIColor(white: 0.93, alpha: 1)
    private static let cLineNo = UIColor(white: 1, alpha: 0.30)

    static func attributedJSON(_ json: String) -> NSAttributedString {
        let lines = json.components(separatedBy: "\n")
        let width = max(2, String(lines.count).count)
        let out = NSMutableAttributedString()
        for (i, line) in lines.enumerated() {
            out.append(NSAttributedString(string: String(format: "%\(width)d  ", i + 1),
                                          attributes: [.font: codeFont, .foregroundColor: cLineNo]))
            appendHighlighted(line, to: out)
            out.append(NSAttributedString(string: "\n", attributes: [.font: codeFont, .foregroundColor: cBase]))
        }
        return out
    }

    /// Renders a form body as an aligned name/value table. A value that is itself JSON
    /// gets pretty-printed and indented under its field name rather than left as one
    /// percent-encoded run.
    static func attributedForm(_ fields: [XPFormField]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let width = min(22, fields.map { $0.name.count }.max() ?? 0) + 2
        for f in fields {
            let name = f.name.padding(toLength: max(width, f.name.count + 2), withPad: " ", startingAt: 0)
            out.append(NSAttributedString(string: name, attributes: [.font: codeFont, .foregroundColor: cKey]))
            if isLikelyJSON(f.value) {
                let pad = String(repeating: " ", count: name.count)
                appendHighlighted(pretty(f.value).components(separatedBy: "\n").joined(separator: "\n" + pad), to: out)
            } else {
                out.append(NSAttributedString(string: f.value, attributes: [.font: codeFont, .foregroundColor: cStr]))
            }
            out.append(NSAttributedString(string: "\n", attributes: [.font: codeFont, .foregroundColor: cBase]))
        }
        return out
    }

    /// Plain-text mirror of `attributedForm`, for the copy button.
    static func formText(_ fields: [XPFormField]) -> String {
        fields.map { "\($0.name) = \(isLikelyJSON($0.value) ? pretty($0.value) : $0.value)" }
            .joined(separator: "\n")
    }

    static func attributedPlain(_ text: String, color: UIColor?) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: codeFont, .foregroundColor: color ?? cBase])
    }

    private static func appendHighlighted(_ line: String, to out: NSMutableAttributedString) {
        let ns = line as NSString
        guard let regex else {
            out.append(NSAttributedString(string: line, attributes: [.font: codeFont, .foregroundColor: cBase]))
            return
        }
        var last = 0
        for m in regex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
            if m.range.location > last {
                out.append(NSAttributedString(string: ns.substring(with: NSRange(location: last, length: m.range.location - last)),
                                              attributes: [.font: codeFont, .foregroundColor: cBase]))
            }
            let color: UIColor = m.range(at: 1).location != NSNotFound ? cKey
                : m.range(at: 2).location != NSNotFound ? cStr
                : m.range(at: 3).location != NSNotFound ? cLit : cNum
            out.append(NSAttributedString(string: ns.substring(with: m.range),
                                          attributes: [.font: codeFont, .foregroundColor: color]))
            last = m.range.location + m.range.length
        }
        if last < ns.length {
            out.append(NSAttributedString(string: ns.substring(from: last),
                                          attributes: [.font: codeFont, .foregroundColor: cBase]))
        }
    }
}

// MARK: - Form bodies

/// One field of an `application/x-www-form-urlencoded` body, kept both as it went over
/// the wire (`rawName`/`raw`) and percent-decoded for display.
private struct XPFormField {
    let name: String
    let rawName: String
    let value: String
    let raw: String
}

/// Percent-decodes one form token. `+` means space in a form body, unlike in a URL path.
private func xpFormDecode(_ s: String) -> String {
    s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? s
}

/// Splits an `application/x-www-form-urlencoded` body into its fields, preserving wire
/// order. Returns `nil` when the body isn't cleanly splittable, so callers fall back to
/// showing the raw blob.
private func xpParseFormFields(_ body: String) -> [XPFormField]? {
    guard !body.isEmpty else { return nil }
    var out: [XPFormField] = []
    for seg in body.components(separatedBy: "&") {
        guard let eq = seg.firstIndex(of: "="), eq != seg.startIndex else { return nil }
        let rawName = String(seg[..<eq])
        let raw = String(seg[seg.index(after: eq)...])
        out.append(XPFormField(name: xpFormDecode(rawName), rawName: rawName,
                               value: xpFormDecode(raw), raw: raw))
    }
    return out
}

/// Trusts the Content-Type when it says so, and otherwise falls back to the shape of the
/// body — plenty of servers send form payloads with no content type at all.
private func xpIsFormBody(contentType: String?, body: String) -> Bool {
    if contentType?.lowercased().hasPrefix("application/x-www-form-urlencoded") == true { return true }
    let segs = body.components(separatedBy: "&")
    guard segs.count > 1 else { return false }
    for seg in segs {
        guard let eq = seg.firstIndex(of: "="), eq != seg.startIndex else { return false }
        if seg[..<eq].contains(where: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }) { return false }
    }
    return true
}

/// Header values often carry structure — JSON payloads, cookie lists. Unfold those so
/// they read as more than one long line.
private func xpReadableValue(_ v: String) -> String {
    if XPInspectorJSON.isLikelyJSON(v) { return XPInspectorJSON.pretty(v) }
    let parts = v.components(separatedBy: "; ")
    return parts.count > 2 ? parts.joined(separator: "\n") : v
}

// MARK: - cURL

private func parseMultipartFields(_ body: String, boundary: String) -> [(name: String, value: String)] {
    var fields: [(name: String, value: String)] = []
    let parts = body.components(separatedBy: "--" + boundary)
    let pattern = try! NSRegularExpression(
        pattern: #"Content-Disposition:\s*form-data;\s*name="([^"]+)"\r?\n\r?\n([\s\S]*?)$"#)
    for part in parts {
        let range = NSRange(part.startIndex..., in: part)
        if let m = pattern.firstMatch(in: part, range: range),
           let nameRange = Range(m.range(at: 1), in: part),
           let valRange = Range(m.range(at: 2), in: part) {
            fields.append((
                name: String(part[nameRange]),
                value: String(part[valRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }
    }
    return fields
}

private func buildCurl(_ e: XPNetworkEntry) -> String {
    var parts = ["curl -sS"]
    if e.method.uppercased() != "GET" { parts.append("-X \(e.method.uppercased())") }
    parts.append(xpShellEscape(e.url))
    let skip: Set<String> = ["accept-encoding", "accept-language", "connection", "host", "content-length"]
    let ctEntry = e.requestHeaders.first { $0.key.lowercased() == "content-type" }
    let ctVal = ctEntry?.value ?? ""
    let isMultipart = ctVal.lowercased().hasPrefix("multipart/form-data")
    let boundary: String? = {
        guard isMultipart,
              let range = ctVal.range(of: "boundary=", options: .caseInsensitive)
        else { return nil }
        return String(ctVal[range.upperBound...]).trimmingCharacters(in: .whitespaces)
    }()
    let isForm = ctVal.lowercased().hasPrefix("application/x-www-form-urlencoded")
    // Sorted to match the Headers tab and to keep the command stable between
    // renders — Dictionary iteration order isn't guaranteed.
    let headers = e.requestHeaders.sorted { $0.key.lowercased() < $1.key.lowercased() }
    for (k, v) in headers where !skip.contains(k.lowercased()) {
        if boundary != nil, k.lowercased() == "content-type" { continue }
        parts.append("-H \(xpShellEscape("\(k): \(v)"))")
    }
    if let boundary, let b = e.requestBodyPreview, !b.isEmpty {
        for f in parseMultipartFields(b, boundary: boundary) {
            parts.append("-F \(xpShellEscape("\(f.name)=\(f.value)"))")
        }
    } else if let b = e.requestBodyPreview, !b.isEmpty {
        if let fields = isForm ? xpParseFormFields(b) : nil {
            for f in fields {
                // One --data* line per field: curl re-joins them with '&', so the request
                // replays unchanged. Fields carrying percent-encoding switch to
                // --data-urlencode, which shows the value as the JSON/text it really is
                // and lets curl re-encode it on send. The only divergence is escaping —
                // curl writes a space as '+' where this app writes %20 — and both decode
                // to the same value under the form-urlencoded rules. The name stays raw:
                // curl passes it through verbatim, so decoding it would put unescaped
                // bytes on the wire.
                if f.value != f.raw {
                    parts.append("--data-urlencode \(xpShellEscape("\(f.rawName)=\(f.value)"))")
                } else {
                    parts.append("--data \(xpShellEscape("\(f.rawName)=\(f.raw)"))")
                }
            }
        } else {
            parts.append("--data \(xpShellEscape(b))")
        }
    }
    // One argument per line, continued with a trailing backslash, so a long
    // request reads top-to-bottom instead of as one wrapped paragraph.
    return parts.joined(separator: " \\\n  ")
}

private func xpShellEscape(_ s: String) -> String {
    let safe = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/:@%+=,-")
    if s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// MARK: - Presentation

/// Holds a weak reference so the SwiftUI "Done" button can dismiss its host.
private final class XPInspectorDismisser {
    weak var host: UIViewController?
    func dismiss() { host?.dismiss(animated: true) }
}

public extension XpectorServer {
    /// Present the on-device inspector (**Network · Logs**) modally over the top
    /// view controller. Starts network capture if it isn't already running.
    func presentInspector(initialTab: XPInspectorTab = .network) {
        DispatchQueue.main.async {
            XPNetworkCapture.shared.ensureCapturing()
            URLProtocol.registerClass(XPURLProtocolInterceptor.self)
            XPURLProtocolInterceptor.installSessionConfigSwizzle()

            // Same for the Sockets tab: ensure WS capture is buffering and the
            // swizzle is installed so the tab works even when opened standalone
            // (shake-to-inspect) without the full server running. Not #if DEBUG:
            // the interceptor links no private symbols, so it's safe in dev/QA
            // (Staging/Canary) builds too.
            XPWebSocketCapture.shared.ensureCapturing()
            XPWebSocketInterceptor.install()

            guard let top = XPInspectorPresenter.topViewController() else { return }
            // Don't stack a second inspector.
            if top is UIHostingController<XPInspectorRoot> { return }

            let dismisser = XPInspectorDismisser()

            // The inspector's TabView tab bar inherits the host app's global
            // UITabBar appearance. An opaque / non-translucent host proxy makes
            // SwiftUI inset the scroll content above the bar, leaving a dead gap
            // at the bottom. Pin a translucent appearance for the inspector (so
            // content scrolls under the bar as designed) and restore the host's
            // on dismiss. Set before the hosting controller's tab bar is created.
            let tabProxy = UITabBar.appearance()
            let savedStandard = tabProxy.standardAppearance
            let savedScrollEdge = tabProxy.scrollEdgeAppearance
            let savedTranslucent = tabProxy.isTranslucent
            let translucentAppearance = UITabBarAppearance()
            translucentAppearance.configureWithDefaultBackground()
            tabProxy.standardAppearance = translucentAppearance
            tabProxy.scrollEdgeAppearance = translucentAppearance
            tabProxy.isTranslucent = true
            let restoreTabBarAppearance = {
                tabProxy.standardAppearance = savedStandard
                tabProxy.scrollEdgeAppearance = savedScrollEdge
                tabProxy.isTranslucent = savedTranslucent
            }

            let host = UIHostingController(
                rootView: XPInspectorRoot(initialTab: initialTab, onClose: {
                    restoreTabBarAppearance()
                    dismisser.dismiss()
                })
            )
            dismisser.host = host
            host.modalPresentationStyle = .fullScreen
            // Force dark for the whole modal so the system nav + tab bar chrome
            // render dark (scoped to this controller — the host app is untouched).
            host.overrideUserInterfaceStyle = .dark
            top.present(host, animated: true)
        }
    }

    /// Open straight to the Network tab.
    func presentNetworkInspector() { presentInspector(initialTab: .network) }

    /// Opt into shake-to-open: shaking the device presents the inspector.
    func enableShakeToInspect(_ enabled: Bool = true) {
        XPInspectorPresenter.shakeEnabled = enabled
        if enabled { XPInspectorPresenter.installShakeSwizzleOnce() }
    }
}

// MARK: - Shake-to-open (extends the shared presenter)

extension XPInspectorPresenter {
    static var shakeEnabled = false
    private static var didSwizzle = false

    static func installShakeSwizzleOnce() {
        guard !didSwizzle else { return }
        didSwizzle = true
        // Swizzle on UIResponder (where `motionEnded` and `xp_motionEnded` both
        // live) — NOT UIWindow. Resolving `motionEnded` via UIWindow returns the
        // inherited UIResponder method, so exchanging it affects all responders.
        let cls = UIResponder.self
        guard let original = class_getInstanceMethod(cls, #selector(UIResponder.motionEnded(_:with:))),
              let swizzled = class_getInstanceMethod(cls, #selector(UIResponder.xp_motionEnded(_:with:))) else { return }
        method_exchangeImplementations(original, swizzled)
    }
}

extension UIResponder {
    @objc func xp_motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        // Defined on UIResponder so the selector exists on every responder.
        // present() dedupes, so firing from each responder in the chain still
        // shows the inspector exactly once per shake.
        if XPInspectorPresenter.shakeEnabled, motion == .motionShake {
            XpectorServer.shared.presentInspector()
        }
        // After exchange this calls the original implementation.
        xp_motionEnded(motion, with: event)
    }
}
