import Cocoa
import Security

// MARK: - Models

enum Provider: String, CaseIterable {
    case anthropic, openai
    var displayName: String {
        switch self { case .anthropic: return "Anthropic"; case .openai: return "OpenAI" }
    }
    var shortName: String {
        switch self { case .anthropic: return "A"; case .openai: return "O" }
    }
    var color: NSColor {
        switch self { case .anthropic: return .systemOrange; case .openai: return .systemGreen }
    }
    var keychainKey: String {
        switch self { case .anthropic: return "com.tokenbar.anthropic-key"; case .openai: return "com.tokenbar.openai-key" }
    }
}

enum TimePeriod: String, CaseIterable {
    case today, week, month
    var label: String {
        switch self { case .today: return "Today"; case .week: return "7d"; case .month: return "30d" }
    }
    var days: Int {
        switch self { case .today: return 0; case .week: return 7; case .month: return 30 }
    }
}

enum DisplayMode: String, CaseIterable {
    case combined, split, graph, tokens
    var menuLabel: String {
        switch self {
        case .combined: return "Combined Cost"
        case .split: return "Split Cost"
        case .graph: return "Graph"
        case .tokens: return "Total Tokens"
        }
    }
}

enum RefreshInterval: Int, CaseIterable {
    case five = 5, fifteen = 15, thirty = 30, sixty = 60
    var label: String { "\(rawValue) min" }
    var seconds: TimeInterval { TimeInterval(rawValue * 60) }
}

struct ModelBreakdown {
    var modelName: String
    var inputTokens: Int
    var outputTokens: Int
    var cost: Double  // USD
}

struct ProviderUsage {
    var provider: Provider
    var totalCost: Double  // USD
    var totalInputTokens: Int
    var totalOutputTokens: Int
    var models: [ModelBreakdown]
    var error: String?
}

// Anthropic API response models
struct AnthropicCostResponse: Codable {
    let data: [AnthropicCostItem]
}
struct AnthropicCostItem: Codable {
    let amount: String  // cents as string
}

struct AnthropicUsageResponse: Codable {
    let data: [AnthropicUsageItem]
}
struct AnthropicUsageItem: Codable {
    let model: String?
    let input_tokens: Int?
    let output_tokens: Int?
    let input_cost: Double?   // cost in cents
    let output_cost: Double?  // cost in cents
}

// OpenAI API response models
struct OpenAICostResponse: Codable {
    let data: [OpenAICostBucket]
}
struct OpenAICostBucket: Codable {
    let results: [OpenAICostResult]?
}
struct OpenAICostResult: Codable {
    let amount: OpenAICostAmount?
    let line_item: String?
}
struct OpenAICostAmount: Codable {
    let value: Double?
}

struct OpenAIUsageResponse: Codable {
    let data: [OpenAIUsageBucket]
}
struct OpenAIUsageBucket: Codable {
    let results: [OpenAIUsageResult]?
}
struct OpenAIUsageResult: Codable {
    let input_tokens: Int?
    let output_tokens: Int?
    let model: String?
    let input_cost_in_major: Double?   // USD
    let output_cost_in_major: Double?  // USD
}

// MARK: - Keychain

func keychainSave(key: String, value: String) -> Bool {
    keychainDelete(key: key)
    guard let data = value.data(using: .utf8) else { return false }
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrAccount as String: key,
        kSecValueData as String: data,
    ]
    return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
}

func keychainLoad(key: String) -> String? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrAccount as String: key,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: AnyObject?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
}

@discardableResult
func keychainDelete(key: String) -> Bool {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrAccount as String: key,
    ]
    return SecItemDelete(query as CFDictionary) == errSecSuccess
}

// MARK: - API Client

enum APIError: Error {
    case noKey
    case invalidResponse(Int)
    case decodingError(String)
    case networkError(String)
}

func dateRange(for period: TimePeriod) -> (start: String, end: String) {
    let cal = Calendar.current
    let now = Date()
    let end = cal.startOfDay(for: cal.date(byAdding: .day, value: 1, to: now)!)
    let start: Date
    switch period {
    case .today: start = cal.startOfDay(for: now)
    case .week: start = cal.date(byAdding: .day, value: -7, to: cal.startOfDay(for: now))!
    case .month: start = cal.date(byAdding: .day, value: -30, to: cal.startOfDay(for: now))!
    }
    let fmt = ISO8601DateFormatter()
    fmt.formatOptions = [.withInternetDateTime]
    return (fmt.string(from: start), fmt.string(from: end))
}

func unixRange(for period: TimePeriod) -> (start: Int, end: Int) {
    let cal = Calendar.current
    let now = Date()
    let end = cal.startOfDay(for: cal.date(byAdding: .day, value: 1, to: now)!)
    let start: Date
    switch period {
    case .today: start = cal.startOfDay(for: now)
    case .week: start = cal.date(byAdding: .day, value: -7, to: cal.startOfDay(for: now))!
    case .month: start = cal.date(byAdding: .day, value: -30, to: cal.startOfDay(for: now))!
    }
    return (Int(start.timeIntervalSince1970), Int(end.timeIntervalSince1970))
}

func fetchAnthropicData(period: TimePeriod) async -> ProviderUsage {
    guard let key = keychainLoad(key: Provider.anthropic.keychainKey) else {
        return ProviderUsage(provider: .anthropic, totalCost: 0, totalInputTokens: 0,
                             totalOutputTokens: 0, models: [], error: "No API key")
    }

    let range = dateRange(for: period)
    let baseHeaders = [
        "x-api-key": key,
        "anthropic-version": "2023-06-01",
    ]

    // Fetch usage (which includes per-model cost and token breakdown)
    var usage = ProviderUsage(provider: .anthropic, totalCost: 0, totalInputTokens: 0,
                              totalOutputTokens: 0, models: [])

    do {
        var urlStr = "https://api.anthropic.com/v1/organizations/usage"
            + "?start_date=\(range.start)&end_date=\(range.end)"
            + "&group_by=model"
        urlStr = urlStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? urlStr

        guard let url = URL(string: urlStr) else {
            usage.error = "Invalid URL"
            return usage
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in baseHeaders { req.setValue(v, forHTTPHeaderField: k) }

        let (data, response) = try await URLSession.shared.data(for: req)
        let httpResp = response as? HTTPURLResponse

        if httpResp?.statusCode == 401 || httpResp?.statusCode == 403 {
            usage.error = "Invalid API key"
            return usage
        }
        if let code = httpResp?.statusCode, code >= 400 {
            usage.error = "API error (\(code))"
            return usage
        }

        // Parse the response - Anthropic usage endpoint returns per-model data
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let items = json["data"] as? [[String: Any]] {
            var modelMap: [String: ModelBreakdown] = [:]
            for item in items {
                let model = item["model"] as? String ?? "unknown"
                let input = item["input_tokens"] as? Int ?? 0
                let output = item["output_tokens"] as? Int ?? 0

                // Cost fields - try multiple possible field names
                let inputCostCents = item["input_cost"] as? Double ?? 0
                let outputCostCents = item["output_cost"] as? Double ?? 0
                let totalCostCents = inputCostCents + outputCostCents

                if var existing = modelMap[model] {
                    existing.inputTokens += input
                    existing.outputTokens += output
                    existing.cost += totalCostCents / 100.0
                    modelMap[model] = existing
                } else {
                    modelMap[model] = ModelBreakdown(
                        modelName: model, inputTokens: input, outputTokens: output,
                        cost: totalCostCents / 100.0
                    )
                }
            }

            usage.models = modelMap.values.sorted { $0.cost > $1.cost }
            usage.totalCost = usage.models.reduce(0) { $0 + $1.cost }
            usage.totalInputTokens = usage.models.reduce(0) { $0 + $1.inputTokens }
            usage.totalOutputTokens = usage.models.reduce(0) { $0 + $1.outputTokens }
        }
    } catch {
        usage.error = error.localizedDescription
    }

    return usage
}

func fetchOpenAIData(period: TimePeriod) async -> ProviderUsage {
    guard let key = keychainLoad(key: Provider.openai.keychainKey) else {
        return ProviderUsage(provider: .openai, totalCost: 0, totalInputTokens: 0,
                             totalOutputTokens: 0, models: [], error: "No API key")
    }

    let range = unixRange(for: period)
    let authHeader = ["Authorization": "Bearer \(key)"]

    var usage = ProviderUsage(provider: .openai, totalCost: 0, totalInputTokens: 0,
                              totalOutputTokens: 0, models: [])

    // Fetch costs
    do {
        let costUrl = "https://api.openai.com/v1/organization/costs"
            + "?start_time=\(range.start)&end_time=\(range.end)"
            + "&group_by=line_item"

        guard let url = URL(string: costUrl) else {
            usage.error = "Invalid URL"
            return usage
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in authHeader { req.setValue(v, forHTTPHeaderField: k) }

        let (data, response) = try await URLSession.shared.data(for: req)
        let httpResp = response as? HTTPURLResponse

        if httpResp?.statusCode == 401 || httpResp?.statusCode == 403 {
            usage.error = "Invalid API key"
            return usage
        }
        if let code = httpResp?.statusCode, code >= 400 {
            usage.error = "API error (\(code))"
            return usage
        }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let buckets = json["data"] as? [[String: Any]] {
            var total = 0.0
            for bucket in buckets {
                if let results = bucket["results"] as? [[String: Any]] {
                    for result in results {
                        if let amount = result["amount"] as? [String: Any],
                           let value = amount["value"] as? Double {
                            total += value
                        }
                    }
                }
            }
            usage.totalCost = total
        }
    } catch {
        usage.error = error.localizedDescription
        return usage
    }

    // Fetch usage/completions for per-model breakdown
    do {
        let usageUrl = "https://api.openai.com/v1/organization/usage/completions"
            + "?start_time=\(range.start)&end_time=\(range.end)"
            + "&group_by=model"

        guard let url = URL(string: usageUrl) else { return usage }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in authHeader { req.setValue(v, forHTTPHeaderField: k) }

        let (data, response) = try await URLSession.shared.data(for: req)
        let httpResp = response as? HTTPURLResponse

        guard let code = httpResp?.statusCode, code < 400 else { return usage }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let buckets = json["data"] as? [[String: Any]] {
            var modelMap: [String: ModelBreakdown] = [:]
            for bucket in buckets {
                if let results = bucket["results"] as? [[String: Any]] {
                    for result in results {
                        let model = result["model"] as? String ?? "unknown"
                        let input = result["input_tokens"] as? Int ?? 0
                        let output = result["output_tokens"] as? Int ?? 0

                        let inputCost = result["input_cost_in_major"] as? Double ?? 0
                        let outputCost = result["output_cost_in_major"] as? Double ?? 0

                        if var existing = modelMap[model] {
                            existing.inputTokens += input
                            existing.outputTokens += output
                            existing.cost += inputCost + outputCost
                            modelMap[model] = existing
                        } else {
                            modelMap[model] = ModelBreakdown(
                                modelName: model, inputTokens: input, outputTokens: output,
                                cost: inputCost + outputCost
                            )
                        }
                    }
                }
            }
            usage.models = modelMap.values.sorted { $0.cost > $1.cost }
            usage.totalInputTokens = usage.models.reduce(0) { $0 + $1.inputTokens }
            usage.totalOutputTokens = usage.models.reduce(0) { $0 + $1.outputTokens }
        }
    } catch {
        // Non-fatal: we already have cost data
    }

    return usage
}

// MARK: - Cache

struct CacheEntry {
    var anthropic: ProviderUsage
    var openai: ProviderUsage
    var timestamp: Date
    var period: TimePeriod
}

var cache: CacheEntry?

func isCacheValid(for period: TimePeriod, interval: RefreshInterval) -> Bool {
    guard let c = cache, c.period == period else { return false }
    return Date().timeIntervalSince(c.timestamp) < interval.seconds
}

func invalidateCache() { cache = nil }

// MARK: - Formatting

func formatCost(_ amount: Double) -> String {
    if amount < 0.01 && amount > 0 { return "<$0.01" }
    if amount >= 100 { return String(format: "$%.0f", amount) }
    return String(format: "$%.2f", amount)
}

func formatTokens(_ count: Int) -> String {
    if count >= 1_000_000_000 { return String(format: "%.1fB", Double(count) / 1_000_000_000) }
    if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
    if count >= 1_000 { return String(format: "%.1fK", Double(count) / 1_000) }
    return "\(count)"
}

func formatModelName(_ name: String) -> String {
    // Clean up model names for display
    var clean = name
    // Remove date suffixes like -20241022
    if let range = clean.range(of: #"-\d{8}$"#, options: .regularExpression) {
        clean.removeSubrange(range)
    }
    // Remove common prefixes
    for prefix in ["claude-", "gpt-"] {
        if clean.hasPrefix(prefix) {
            // Keep the prefix but capitalize nicely
            break
        }
    }
    return clean
}

// MARK: - Drawing

let kMaxHistory = 30
var costHistory: [Provider: [Double]] = [.anthropic: [], .openai: []]

func pushCostValue(_ value: Double, provider: Provider) {
    var history = costHistory[provider] ?? []
    history.append(value)
    if history.count > kMaxHistory { history.removeFirst(history.count - kMaxHistory) }
    costHistory[provider] = history
}

func drawSparkline(in rect: NSRect, history: [Double], color: NSColor, maxSamples: Int) {
    NSColor.gray.withAlphaComponent(0.2).setFill()
    NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
    guard history.count >= 1 else { return }

    let maxVal = max(history.max() ?? 1, 0.01)
    let step = rect.width / CGFloat(maxSamples - 1)
    let xOff = step * CGFloat(maxSamples - history.count)

    if history.count == 1 {
        let y = rect.minY + rect.height * CGFloat(history[0] / maxVal)
        color.setStroke()
        let p = NSBezierPath(); p.move(to: NSPoint(x: rect.minX, y: y))
        p.line(to: NSPoint(x: rect.maxX, y: y)); p.lineWidth = 1.5; p.stroke()
        return
    }

    let line = NSBezierPath()
    for (i, val) in history.enumerated() {
        let x = xOff + rect.minX + step * CGFloat(i)
        let y = rect.minY + rect.height * CGFloat(min(val, maxVal) / maxVal)
        if i == 0 { line.move(to: NSPoint(x: x, y: y)) }
        else { line.line(to: NSPoint(x: x, y: y)) }
    }

    let fill = line.copy() as! NSBezierPath
    fill.line(to: NSPoint(x: xOff + rect.minX + step * CGFloat(history.count - 1), y: rect.minY))
    fill.line(to: NSPoint(x: xOff + rect.minX, y: rect.minY))
    fill.close()

    NSGraphicsContext.current?.saveGraphicsState()
    NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).addClip()
    color.withAlphaComponent(0.25).setFill(); fill.fill()
    color.setStroke(); line.lineWidth = 1.5
    line.lineCapStyle = .round; line.lineJoinStyle = .round; line.stroke()
    NSGraphicsContext.current?.restoreGraphicsState()
}

func makeDualCostImage(width: CGFloat = 64, height: CGFloat = 18) -> NSImage {
    let pad: CGFloat = 2; let gap: CGFloat = 3
    let gw = (width - pad * 2 - gap) / 2; let gh = height - pad * 2
    let img = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
        drawSparkline(in: NSRect(x: pad, y: pad, width: gw, height: gh),
                      history: costHistory[.anthropic] ?? [], color: .systemOrange, maxSamples: kMaxHistory)
        drawSparkline(in: NSRect(x: pad + gw + gap, y: pad, width: gw, height: gh),
                      history: costHistory[.openai] ?? [], color: .systemGreen, maxSamples: kMaxHistory)
        return true
    }
    img.isTemplate = false
    return img
}

// MARK: - Display mode

let kDisplayModeKey = "displayMode"
let kTimePeriodKey = "timePeriod"
let kRefreshIntervalKey = "refreshInterval"

// MARK: - Launch at Login

func launchAgentDir() -> String { NSHomeDirectory() + "/Library/LaunchAgents" }
func launchAgentPath() -> String { launchAgentDir() + "/com.tokenbar.app.plist" }

func appBundlePath() -> String {
    let exec = Foundation.ProcessInfo.processInfo.arguments[0]
    let url = URL(fileURLWithPath: exec)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let appPath = url.appendingPathComponent("TokenBar.app").path
    if FileManager.default.fileExists(atPath: appPath + "/Contents/MacOS/TokenBar") {
        return appPath
    }
    return exec
}

func isLaunchAtLoginEnabled() -> Bool {
    FileManager.default.fileExists(atPath: launchAgentPath())
}

func setLaunchAtLogin(_ enabled: Bool) {
    if enabled {
        let plist: [String: Any] = [
            "Label": "com.tokenbar.app",
            "ProgramArguments": ["/usr/bin/open", "-a", appBundlePath()],
            "RunAtLoad": true,
        ]
        try? FileManager.default.createDirectory(atPath: launchAgentDir(), withIntermediateDirectories: true)
        (plist as NSDictionary).write(toFile: launchAgentPath(), atomically: true)
    } else {
        try? FileManager.default.removeItem(atPath: launchAgentPath())
    }
}

// MARK: - Section state

let kCollapsedKey = "collapsedSections"
var collapsedSections: Set<String> = {
    Set(UserDefaults.standard.stringArray(forKey: kCollapsedKey) ?? [])
}()

func isSectionCollapsed(_ key: String) -> Bool { collapsedSections.contains(key) }

func toggleSectionState(_ key: String) {
    if collapsedSections.contains(key) { collapsedSections.remove(key) }
    else { collapsedSections.insert(key) }
    UserDefaults.standard.set(Array(collapsedSections), forKey: kCollapsedKey)
}

// MARK: - HoverView

class HoverView: NSView {
    var onClick: (() -> Void)?
    private var area: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 4
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area!)
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
    }
    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = nil
    }
    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
    }
    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) { onClick?() }
        layer?.backgroundColor = bounds.contains(loc)
            ? NSColor.labelColor.withAlphaComponent(0.06).cgColor : nil
    }
}

// MARK: - Settings Panel

class SettingsPanel: NSPanel {
    var anthropicField: NSSecureTextField!
    var openaiField: NSSecureTextField!
    var onSave: (() -> Void)?

    convenience init() {
        self.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 220),
                  styleMask: [.titled, .closable], backing: .buffered, defer: true)
        title = "API Keys"
        isFloatingPanel = true
        level = .floating

        let content = NSView(frame: contentRect(forFrameRect: frame))

        let titleLabel = NSTextField(labelWithString: "Configure API Keys")
        titleLabel.font = .boldSystemFont(ofSize: 14)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(titleLabel)

        let anthropicLabel = NSTextField(labelWithString: "Anthropic Admin Key:")
        anthropicLabel.font = .systemFont(ofSize: 12)
        anthropicLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(anthropicLabel)

        anthropicField = NSSecureTextField()
        anthropicField.placeholderString = "sk-ant-admin..."
        anthropicField.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(anthropicField)

        let openaiLabel = NSTextField(labelWithString: "OpenAI Admin Key:")
        openaiLabel.font = .systemFont(ofSize: 12)
        openaiLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(openaiLabel)

        openaiField = NSSecureTextField()
        openaiField.placeholderString = "sk-admin-..."
        openaiField.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(openaiField)

        let saveBtn = NSButton(title: "Save", target: self, action: #selector(saveKeys))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        saveBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(saveBtn)

        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelKeys))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(cancelBtn)

        let hint = NSTextField(labelWithString: "Keys are stored in macOS Keychain. Admin-level API keys required.")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor
        hint.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(hint)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),

            anthropicLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 16),
            anthropicLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),

            anthropicField.topAnchor.constraint(equalTo: anthropicLabel.bottomAnchor, constant: 4),
            anthropicField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            anthropicField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),

            openaiLabel.topAnchor.constraint(equalTo: anthropicField.bottomAnchor, constant: 12),
            openaiLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),

            openaiField.topAnchor.constraint(equalTo: openaiLabel.bottomAnchor, constant: 4),
            openaiField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            openaiField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),

            hint.topAnchor.constraint(equalTo: openaiField.bottomAnchor, constant: 8),
            hint.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),

            saveBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            saveBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),

            cancelBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            cancelBtn.trailingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: -8),
        ])

        contentView = content

        // Load existing keys (show placeholder dots if key exists)
        if keychainLoad(key: Provider.anthropic.keychainKey) != nil {
            anthropicField.placeholderString = "••••••••  (key saved)"
        }
        if keychainLoad(key: Provider.openai.keychainKey) != nil {
            openaiField.placeholderString = "••••••••  (key saved)"
        }
    }

    @objc func saveKeys() {
        let antKey = anthropicField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let oaiKey = openaiField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        if !antKey.isEmpty {
            _ = keychainSave(key: Provider.anthropic.keychainKey, value: antKey)
        }
        if !oaiKey.isEmpty {
            _ = keychainSave(key: Provider.openai.keychainKey, value: oaiKey)
        }

        invalidateCache()
        onSave?()
        close()
    }

    @objc func cancelKeys() {
        close()
    }
}

// MARK: - PopoverViewController

class PopoverViewController: NSViewController {
    let W: CGFloat = 300
    let pad: CGFloat = 12
    var innerW: CGFloat { W - pad * 2 }
    let rowH: CGFloat = 22

    var mainStack: NSStackView!

    // Time period pills
    var periodButtons: [NSButton] = []
    var timePeriod: TimePeriod = .today

    // Summary labels
    var totalCostLabel: NSTextField!
    var totalTokensLabel: NSTextField!
    var lastUpdatedLabel: NSTextField!
    var noBanner: NSView?

    // Provider sections
    var anthropicDetails: NSStackView!; var anthropicChevron: NSImageView!; var anthropicSummary: NSTextField!
    var openaiDetails: NSStackView!; var openaiChevron: NSImageView!; var openaiSummary: NSTextField!

    // Dynamic model rows
    var anthropicModelStack: NSStackView!
    var openaiModelStack: NSStackView!
    var anthropicCostLabel: NSTextField!
    var openaiCostLabel: NSTextField!
    var anthropicTokenLabel: NSTextField!
    var openaiTokenLabel: NSTextField!
    var anthropicErrorLabel: NSTextField?
    var openaiErrorLabel: NSTextField?

    // Settings section
    var settingsDetails: NSStackView!; var settingsChevron: NSImageView!; var settingsSummary: NSTextField!
    var dispChecks: [NSTextField] = []
    var intervalChecks: [NSTextField] = []

    var displayMode: DisplayMode = .combined
    var refreshInterval: RefreshInterval = .fifteen
    var loginCheck: NSTextField!

    // Callbacks
    var onTimePeriodChanged: ((TimePeriod) -> Void)?
    var onDisplayModeChanged: ((DisplayMode) -> Void)?
    var onRefreshIntervalChanged: ((RefreshInterval) -> Void)?
    var onConfigureKeys: (() -> Void)?
    var onQuit: (() -> Void)?
    var onToggleLogin: (() -> Void)?

    // MARK: - View lifecycle

    override func loadView() {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        self.view = v

        mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 1
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: v.topAnchor, constant: pad),
            mainStack.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: pad),
            mainStack.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -pad),
            mainStack.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -pad),
            mainStack.widthAnchor.constraint(equalToConstant: innerW),
        ])

        buildTimePeriodPills()
        addSep()
        buildSummary()
        addSep()
        buildAnthropic()
        addSep()
        buildOpenAI()
        addSep()
        buildSettings()
        addSep()
        buildLoginAndQuit()

        applyCollapsedState()
        updateSize(animated: false)
    }

    // MARK: - Build sections

    func buildTimePeriodPills() {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(stack)

        for period in TimePeriod.allCases {
            let btn = NSButton(title: period.label, target: self, action: #selector(periodTapped(_:)))
            btn.bezelStyle = .recessed
            btn.setButtonType(.pushOnPushOff)
            btn.tag = TimePeriod.allCases.firstIndex(of: period)!
            btn.state = period == timePeriod ? .on : .off
            btn.font = .systemFont(ofSize: 11, weight: .medium)
            stack.addArrangedSubview(btn)
            periodButtons.append(btn)
        }

        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: innerW),
            row.heightAnchor.constraint(equalToConstant: 28),
            stack.centerXAnchor.constraint(equalTo: row.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])

        mainStack.addArrangedSubview(row)
    }

    @objc func periodTapped(_ sender: NSButton) {
        let idx = sender.tag
        timePeriod = TimePeriod.allCases[idx]
        for (i, btn) in periodButtons.enumerated() {
            btn.state = i == idx ? .on : .off
        }
        onTimePeriodChanged?(timePeriod)
    }

    func buildSummary() {
        totalCostLabel = label("—")
        totalCostLabel.font = .monospacedSystemFont(ofSize: 20, weight: .semibold)
        totalCostLabel.translatesAutoresizingMaskIntoConstraints = false

        let costRow = NSView()
        costRow.translatesAutoresizingMaskIntoConstraints = false
        costRow.addSubview(totalCostLabel)
        NSLayoutConstraint.activate([
            costRow.widthAnchor.constraint(equalToConstant: innerW),
            costRow.heightAnchor.constraint(equalToConstant: 30),
            totalCostLabel.leadingAnchor.constraint(equalTo: costRow.leadingAnchor, constant: 4),
            totalCostLabel.centerYAnchor.constraint(equalTo: costRow.centerYAnchor),
        ])
        mainStack.addArrangedSubview(costRow)

        totalTokensLabel = label("Tokens: —")
        totalTokensLabel.textColor = .secondaryLabelColor
        mainStack.addArrangedSubview(fullRow(totalTokensLabel))

        lastUpdatedLabel = label("")
        lastUpdatedLabel.textColor = .tertiaryLabelColor
        lastUpdatedLabel.font = .systemFont(ofSize: 10)
        mainStack.addArrangedSubview(fullRow(lastUpdatedLabel))
    }

    func buildAnthropic() {
        let (header, summary, chevron) = makeHeader("Anthropic", summary: "")
        anthropicSummary = summary; anthropicChevron = chevron
        header.onClick = { [weak self] in
            guard let self = self else { return }
            self.toggle("anthropic", self.anthropicDetails, self.anthropicChevron, self.anthropicSummary)
        }
        mainStack.addArrangedSubview(header)

        anthropicDetails = NSStackView()
        anthropicDetails.orientation = .vertical; anthropicDetails.alignment = .leading; anthropicDetails.spacing = 0
        anthropicDetails.translatesAutoresizingMaskIntoConstraints = false

        let (costRow, costVal) = kvRow("Cost", "—")
        anthropicCostLabel = costVal
        anthropicDetails.addArrangedSubview(costRow)

        let (tokRow, tokVal) = kvRow("Tokens", "—")
        anthropicTokenLabel = tokVal
        anthropicDetails.addArrangedSubview(tokRow)

        // Model breakdown container
        anthropicModelStack = NSStackView()
        anthropicModelStack.orientation = .vertical; anthropicModelStack.alignment = .leading; anthropicModelStack.spacing = 0
        anthropicModelStack.translatesAutoresizingMaskIntoConstraints = false
        anthropicDetails.addArrangedSubview(anthropicModelStack)

        mainStack.addArrangedSubview(anthropicDetails)
    }

    func buildOpenAI() {
        let (header, summary, chevron) = makeHeader("OpenAI", summary: "")
        openaiSummary = summary; openaiChevron = chevron
        header.onClick = { [weak self] in
            guard let self = self else { return }
            self.toggle("openai", self.openaiDetails, self.openaiChevron, self.openaiSummary)
        }
        mainStack.addArrangedSubview(header)

        openaiDetails = NSStackView()
        openaiDetails.orientation = .vertical; openaiDetails.alignment = .leading; openaiDetails.spacing = 0
        openaiDetails.translatesAutoresizingMaskIntoConstraints = false

        let (costRow, costVal) = kvRow("Cost", "—")
        openaiCostLabel = costVal
        openaiDetails.addArrangedSubview(costRow)

        let (tokRow, tokVal) = kvRow("Tokens", "—")
        openaiTokenLabel = tokVal
        openaiDetails.addArrangedSubview(tokRow)

        openaiModelStack = NSStackView()
        openaiModelStack.orientation = .vertical; openaiModelStack.alignment = .leading; openaiModelStack.spacing = 0
        openaiModelStack.translatesAutoresizingMaskIntoConstraints = false
        openaiDetails.addArrangedSubview(openaiModelStack)

        mainStack.addArrangedSubview(openaiDetails)
    }

    func buildSettings() {
        let (header, summary, chevron) = makeHeader("Settings", summary: "")
        settingsSummary = summary; settingsChevron = chevron
        header.onClick = { [weak self] in
            guard let self = self else { return }
            self.toggle("settings", self.settingsDetails, self.settingsChevron, self.settingsSummary)
        }
        mainStack.addArrangedSubview(header)

        settingsDetails = NSStackView()
        settingsDetails.orientation = .vertical; settingsDetails.alignment = .leading; settingsDetails.spacing = 0
        settingsDetails.translatesAutoresizingMaskIntoConstraints = false

        // Display mode label
        let dmLabel = label("Display Mode")
        dmLabel.font = .systemFont(ofSize: 11, weight: .medium)
        dmLabel.textColor = .secondaryLabelColor
        settingsDetails.addArrangedSubview(indentWrap(dmLabel))

        // Display mode options
        for mode in DisplayMode.allCases {
            let row = HoverView()
            row.translatesAutoresizingMaskIntoConstraints = false
            let ck = label(mode == displayMode ? "✓" : "")
            ck.textColor = .controlAccentColor
            ck.font = .systemFont(ofSize: 12, weight: .medium)
            ck.alignment = .center
            ck.translatesAutoresizingMaskIntoConstraints = false
            let lb = label(mode.menuLabel)
            lb.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(ck); row.addSubview(lb)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalToConstant: innerW),
                row.heightAnchor.constraint(equalToConstant: rowH),
                ck.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
                ck.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                ck.widthAnchor.constraint(equalToConstant: 18),
                lb.leadingAnchor.constraint(equalTo: ck.trailingAnchor, constant: 2),
                lb.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
            let m = mode
            row.onClick = { [weak self] in
                guard let self = self else { return }
                self.displayMode = m
                self.onDisplayModeChanged?(m)
                self.refreshDispChecks()
            }
            settingsDetails.addArrangedSubview(row)
            dispChecks.append(ck)
        }

        // Spacer
        let spacer1 = NSView()
        spacer1.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([spacer1.heightAnchor.constraint(equalToConstant: 6),
                                     spacer1.widthAnchor.constraint(equalToConstant: innerW)])
        settingsDetails.addArrangedSubview(spacer1)

        // Refresh interval label
        let riLabel = label("Refresh Interval")
        riLabel.font = .systemFont(ofSize: 11, weight: .medium)
        riLabel.textColor = .secondaryLabelColor
        settingsDetails.addArrangedSubview(indentWrap(riLabel))

        for interval in RefreshInterval.allCases {
            let row = HoverView()
            row.translatesAutoresizingMaskIntoConstraints = false
            let ck = label(interval == refreshInterval ? "✓" : "")
            ck.textColor = .controlAccentColor
            ck.font = .systemFont(ofSize: 12, weight: .medium)
            ck.alignment = .center
            ck.translatesAutoresizingMaskIntoConstraints = false
            let lb = label(interval.label)
            lb.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(ck); row.addSubview(lb)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalToConstant: innerW),
                row.heightAnchor.constraint(equalToConstant: rowH),
                ck.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
                ck.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                ck.widthAnchor.constraint(equalToConstant: 18),
                lb.leadingAnchor.constraint(equalTo: ck.trailingAnchor, constant: 2),
                lb.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
            let iv = interval
            row.onClick = { [weak self] in
                guard let self = self else { return }
                self.refreshInterval = iv
                self.onRefreshIntervalChanged?(iv)
                self.refreshIntervalChecks()
            }
            settingsDetails.addArrangedSubview(row)
            intervalChecks.append(ck)
        }

        // Spacer
        let spacer2 = NSView()
        spacer2.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([spacer2.heightAnchor.constraint(equalToConstant: 6),
                                     spacer2.widthAnchor.constraint(equalToConstant: innerW)])
        settingsDetails.addArrangedSubview(spacer2)

        // Configure API Keys button
        let keysRow = HoverView()
        keysRow.translatesAutoresizingMaskIntoConstraints = false
        let keysLabel = label("Configure API Keys...")
        keysLabel.textColor = .controlAccentColor
        keysLabel.translatesAutoresizingMaskIntoConstraints = false
        keysRow.addSubview(keysLabel)
        NSLayoutConstraint.activate([
            keysRow.widthAnchor.constraint(equalToConstant: innerW),
            keysRow.heightAnchor.constraint(equalToConstant: rowH),
            keysLabel.leadingAnchor.constraint(equalTo: keysRow.leadingAnchor, constant: 16),
            keysLabel.centerYAnchor.constraint(equalTo: keysRow.centerYAnchor),
        ])
        keysRow.onClick = { [weak self] in self?.onConfigureKeys?() }
        settingsDetails.addArrangedSubview(keysRow)

        mainStack.addArrangedSubview(settingsDetails)
    }

    func buildLoginAndQuit() {
        // Launch at Login
        let loginRow = HoverView()
        loginRow.translatesAutoresizingMaskIntoConstraints = false
        loginCheck = label("")
        loginCheck.textColor = .controlAccentColor
        loginCheck.font = .systemFont(ofSize: 12, weight: .medium)
        loginCheck.alignment = .center
        loginCheck.translatesAutoresizingMaskIntoConstraints = false
        let ll = label("Launch at Login"); ll.translatesAutoresizingMaskIntoConstraints = false
        loginRow.addSubview(loginCheck); loginRow.addSubview(ll)
        NSLayoutConstraint.activate([
            loginRow.widthAnchor.constraint(equalToConstant: innerW),
            loginRow.heightAnchor.constraint(equalToConstant: rowH),
            loginCheck.leadingAnchor.constraint(equalTo: loginRow.leadingAnchor, constant: 4),
            loginCheck.centerYAnchor.constraint(equalTo: loginRow.centerYAnchor),
            loginCheck.widthAnchor.constraint(equalToConstant: 18),
            ll.leadingAnchor.constraint(equalTo: loginCheck.trailingAnchor, constant: 2),
            ll.centerYAnchor.constraint(equalTo: loginRow.centerYAnchor),
        ])
        loginRow.onClick = { [weak self] in self?.onToggleLogin?() }
        mainStack.addArrangedSubview(loginRow)

        addSep()

        // Quit
        let qr = HoverView()
        qr.translatesAutoresizingMaskIntoConstraints = false
        let ql = label("Quit TokenBar"); ql.translatesAutoresizingMaskIntoConstraints = false
        let qs = label("⌘Q"); qs.textColor = .tertiaryLabelColor; qs.font = .systemFont(ofSize: 11)
        qs.translatesAutoresizingMaskIntoConstraints = false
        qr.addSubview(ql); qr.addSubview(qs)
        NSLayoutConstraint.activate([
            qr.widthAnchor.constraint(equalToConstant: innerW),
            qr.heightAnchor.constraint(equalToConstant: rowH),
            ql.leadingAnchor.constraint(equalTo: qr.leadingAnchor, constant: 4),
            ql.centerYAnchor.constraint(equalTo: qr.centerYAnchor),
            qs.trailingAnchor.constraint(equalTo: qr.trailingAnchor, constant: -4),
            qs.centerYAnchor.constraint(equalTo: qr.centerYAnchor),
        ])
        qr.onClick = { [weak self] in self?.onQuit?() }
        mainStack.addArrangedSubview(qr)
    }

    // MARK: - Collapsible toggle

    func toggle(_ key: String, _ details: NSStackView, _ chevron: NSImageView, _ summary: NSTextField?) {
        toggleSectionState(key)
        let collapsed = isSectionCollapsed(key)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.allowsImplicitAnimation = true
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

            details.isHidden = collapsed
            chevron.animator().frameCenterRotation = collapsed ? 0 : -90

            self.view.layoutSubtreeIfNeeded()
        } completionHandler: {
            self.updateSize(animated: true)
        }

        if let summary = summary { summary.isHidden = !collapsed }
    }

    func applyCollapsedState() {
        anthropicDetails.isHidden = isSectionCollapsed("anthropic")
        anthropicChevron.frameCenterRotation = isSectionCollapsed("anthropic") ? 0 : -90
        anthropicSummary.isHidden = !isSectionCollapsed("anthropic")

        openaiDetails.isHidden = isSectionCollapsed("openai")
        openaiChevron.frameCenterRotation = isSectionCollapsed("openai") ? 0 : -90
        openaiSummary.isHidden = !isSectionCollapsed("openai")

        settingsDetails.isHidden = isSectionCollapsed("settings")
        settingsChevron.frameCenterRotation = isSectionCollapsed("settings") ? 0 : -90
        settingsSummary.isHidden = !isSectionCollapsed("settings")
    }

    func updateSize(animated: Bool) {
        view.layoutSubtreeIfNeeded()
        let h = mainStack.fittingSize.height + pad * 2
        let size = NSSize(width: W, height: h)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.allowsImplicitAnimation = true
                self.preferredContentSize = size
            }
        } else {
            preferredContentSize = size
        }
    }

    // MARK: - Data update

    func update(anthropic: ProviderUsage, openai: ProviderUsage) {
        guard isViewLoaded else { return }

        let totalCost = anthropic.totalCost + openai.totalCost
        let totalTokens = anthropic.totalInputTokens + anthropic.totalOutputTokens
            + openai.totalInputTokens + openai.totalOutputTokens

        // Summary
        totalCostLabel.stringValue = formatCost(totalCost)
        totalTokensLabel.stringValue = "Tokens: \(formatTokens(totalTokens))"

        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        lastUpdatedLabel.stringValue = "Updated \(fmt.string(from: Date()))"

        // Anthropic section
        updateProviderSection(
            usage: anthropic, costLabel: anthropicCostLabel, tokenLabel: anthropicTokenLabel,
            modelStack: anthropicModelStack, summary: anthropicSummary
        )

        // OpenAI section
        updateProviderSection(
            usage: openai, costLabel: openaiCostLabel, tokenLabel: openaiTokenLabel,
            modelStack: openaiModelStack, summary: openaiSummary
        )

        // Login checkmark
        loginCheck.stringValue = isLaunchAtLoginEnabled() ? "✓" : ""

        // Settings summary
        settingsSummary.stringValue = displayMode.menuLabel

        // Remove no-keys banner if we have data
        if anthropic.error == nil || openai.error == nil {
            noBanner?.removeFromSuperview()
            noBanner = nil
        }

        updateSize(animated: true)
    }

    func updateProviderSection(usage: ProviderUsage, costLabel: NSTextField, tokenLabel: NSTextField,
                               modelStack: NSStackView, summary: NSTextField) {
        if let error = usage.error {
            costLabel.stringValue = error
            costLabel.textColor = .systemRed
            tokenLabel.stringValue = ""
            summary.stringValue = error
        } else {
            costLabel.stringValue = formatCost(usage.totalCost)
            costLabel.textColor = .labelColor
            let tokens = usage.totalInputTokens + usage.totalOutputTokens
            tokenLabel.stringValue = formatTokens(tokens)
            summary.stringValue = formatCost(usage.totalCost)
        }

        // Rebuild model rows
        for v in modelStack.arrangedSubviews { v.removeFromSuperview() }

        if !usage.models.isEmpty {
            // Mini header
            let mh = label("Models")
            mh.font = .systemFont(ofSize: 10, weight: .medium)
            mh.textColor = .tertiaryLabelColor
            modelStack.addArrangedSubview(indentWrap(mh))

            for model in usage.models {
                let name = formatModelName(model.modelName)
                let tokens = model.inputTokens + model.outputTokens
                let detail = "\(formatCost(model.cost))  \(formatTokens(tokens))"
                let (row, valL) = kvRow(name, detail)
                valL.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                modelStack.addArrangedSubview(row)
            }
        }
    }

    func showNoBanner() {
        guard noBanner == nil, isViewLoaded else { return }

        let banner = NSView()
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.15).cgColor
        banner.layer?.cornerRadius = 6

        let icon = NSTextField(labelWithString: "⬡")
        icon.font = .systemFont(ofSize: 14)
        icon.translatesAutoresizingMaskIntoConstraints = false

        let msg = NSTextField(labelWithString: "No API keys configured")
        msg.font = .systemFont(ofSize: 11, weight: .medium)
        msg.translatesAutoresizingMaskIntoConstraints = false

        let link = label("Configure in Settings ↓")
        link.font = .systemFont(ofSize: 10)
        link.textColor = .secondaryLabelColor
        link.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(icon); banner.addSubview(msg); banner.addSubview(link)

        NSLayoutConstraint.activate([
            banner.widthAnchor.constraint(equalToConstant: innerW),
            banner.heightAnchor.constraint(equalToConstant: 50),
            icon.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            msg.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            msg.topAnchor.constraint(equalTo: banner.topAnchor, constant: 8),
            link.leadingAnchor.constraint(equalTo: msg.leadingAnchor),
            link.topAnchor.constraint(equalTo: msg.bottomAnchor, constant: 2),
        ])

        // Insert after time period pills (index 2 = after pills + separator)
        if mainStack.arrangedSubviews.count > 2 {
            mainStack.insertArrangedSubview(banner, at: 2)
        } else {
            mainStack.addArrangedSubview(banner)
        }
        noBanner = banner
        updateSize(animated: false)
    }

    func refreshDispChecks() {
        for (i, mode) in DisplayMode.allCases.enumerated() {
            dispChecks[i].stringValue = mode == displayMode ? "✓" : ""
        }
        settingsSummary.stringValue = displayMode.menuLabel
    }

    func refreshIntervalChecks() {
        for (i, interval) in RefreshInterval.allCases.enumerated() {
            intervalChecks[i].stringValue = interval == refreshInterval ? "✓" : ""
        }
    }

    // MARK: - Helpers

    func label(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 12)
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    func makeHeader(_ title: String, summary: String?) -> (HoverView, NSTextField, NSImageView) {
        let row = HoverView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let tl = NSTextField(labelWithString: title)
        tl.font = .boldSystemFont(ofSize: 13)
        tl.translatesAutoresizingMaskIntoConstraints = false

        let sl = NSTextField(labelWithString: summary ?? "")
        sl.font = .systemFont(ofSize: 11)
        sl.textColor = .secondaryLabelColor
        sl.alignment = .right
        sl.translatesAutoresizingMaskIntoConstraints = false
        sl.isHidden = true

        let chevron = NSImageView()
        if let img = NSImage(systemSymbolName: "chevron.right",
                             accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold)) {
            chevron.image = img
        }
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.wantsLayer = true

        row.addSubview(tl); row.addSubview(sl); row.addSubview(chevron)

        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: innerW),
            row.heightAnchor.constraint(equalToConstant: 26),
            tl.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 4),
            tl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            chevron.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -6),
            chevron.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 12),
            chevron.heightAnchor.constraint(equalToConstant: 12),
            sl.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -4),
            sl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            sl.leadingAnchor.constraint(greaterThanOrEqualTo: tl.trailingAnchor, constant: 8),
        ])

        return (row, sl, chevron)
    }

    func kvRow(_ key: String, _ value: String) -> (NSView, NSTextField) {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let kl = label(key); kl.textColor = .secondaryLabelColor
        kl.translatesAutoresizingMaskIntoConstraints = false
        let vl = label(value); vl.alignment = .right
        vl.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(kl); row.addSubview(vl)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: innerW),
            row.heightAnchor.constraint(equalToConstant: 20),
            kl.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
            kl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            vl.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -6),
            vl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            vl.leadingAnchor.constraint(greaterThanOrEqualTo: kl.trailingAnchor, constant: 8),
        ])
        return (row, vl)
    }

    func indentWrap(_ tf: NSTextField) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        tf.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(tf)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: innerW),
            row.heightAnchor.constraint(equalToConstant: 20),
            tf.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
            tf.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    func fullRow(_ tf: NSTextField) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        tf.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(tf)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: innerW),
            row.heightAnchor.constraint(equalToConstant: rowH),
            tf.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 4),
            tf.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    func addSep() {
        let s = NSView()
        s.translatesAutoresizingMaskIntoConstraints = false
        s.wantsLayer = true
        s.layer?.backgroundColor = NSColor.separatorColor.cgColor
        mainStack.addArrangedSubview(s)
        NSLayoutConstraint.activate([
            s.widthAnchor.constraint(equalToConstant: innerW),
            s.heightAnchor.constraint(equalToConstant: 1),
        ])
        mainStack.setCustomSpacing(6, after: mainStack.arrangedSubviews[mainStack.arrangedSubviews.count - 2])
        mainStack.setCustomSpacing(6, after: s)
    }
}

// MARK: - AppDelegate

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    var popoverVC: PopoverViewController!
    var timer: Timer?
    var settingsPanel: SettingsPanel?

    var displayMode: DisplayMode = .combined
    var timePeriod: TimePeriod = .today
    var refreshInterval: RefreshInterval = .fifteen

    var latestAnthropic: ProviderUsage?
    var latestOpenAI: ProviderUsage?
    var isFetching = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Restore preferences
        if let saved = UserDefaults.standard.string(forKey: kDisplayModeKey),
           let mode = DisplayMode(rawValue: saved) {
            displayMode = mode
        }
        if let saved = UserDefaults.standard.string(forKey: kTimePeriodKey),
           let period = TimePeriod(rawValue: saved) {
            timePeriod = period
        }
        if let saved = UserDefaults.standard.object(forKey: kRefreshIntervalKey) as? Int,
           let interval = RefreshInterval(rawValue: saved) {
            refreshInterval = interval
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            // First-run: show hexagon
            button.title = "⬡"
            button.font = .systemFont(ofSize: 14)
        }

        popoverVC = PopoverViewController()
        popoverVC.displayMode = displayMode
        popoverVC.refreshInterval = refreshInterval
        popoverVC.timePeriod = timePeriod

        popoverVC.onDisplayModeChanged = { [weak self] mode in
            guard let self = self else { return }
            self.displayMode = mode
            UserDefaults.standard.set(mode.rawValue, forKey: kDisplayModeKey)
            self.refreshStatusBar()
        }
        popoverVC.onTimePeriodChanged = { [weak self] period in
            guard let self = self else { return }
            self.timePeriod = period
            UserDefaults.standard.set(period.rawValue, forKey: kTimePeriodKey)
            invalidateCache()
            self.fetchAll()
        }
        popoverVC.onRefreshIntervalChanged = { [weak self] interval in
            guard let self = self else { return }
            self.refreshInterval = interval
            UserDefaults.standard.set(interval.rawValue, forKey: kRefreshIntervalKey)
        }
        popoverVC.onConfigureKeys = { [weak self] in
            self?.showSettings()
        }
        popoverVC.onQuit = { NSApp.terminate(nil) }
        popoverVC.onToggleLogin = {
            setLaunchAtLogin(!isLaunchAtLoginEnabled())
        }

        popover = NSPopover()
        popover.contentViewController = popoverVC
        popover.behavior = .transient
        popover.animates = true

        // Initial fetch
        fetchAll()

        // Tick every 60s, but only fetch when cache is stale
        timer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func tick() {
        if !isCacheValid(for: timePeriod, interval: refreshInterval) {
            fetchAll()
        }
    }

    func fetchAll() {
        guard !isFetching else { return }
        isFetching = true

        let period = timePeriod

        Task {
            async let anthropicResult = fetchAnthropicData(period: period)
            async let openaiResult = fetchOpenAIData(period: period)

            let anthropic = await anthropicResult
            let openai = await openaiResult

            // Update cache
            cache = CacheEntry(anthropic: anthropic, openai: openai, timestamp: Date(), period: period)

            // Push to sparkline history
            pushCostValue(anthropic.totalCost, provider: .anthropic)
            pushCostValue(openai.totalCost, provider: .openai)

            await MainActor.run {
                self.latestAnthropic = anthropic
                self.latestOpenAI = openai
                self.isFetching = false
                self.refreshStatusBar()

                if self.popover.isShown {
                    self.popoverVC.update(anthropic: anthropic, openai: openai)
                }

                // Show no-keys banner if both have no key
                let hasAnyKey = keychainLoad(key: Provider.anthropic.keychainKey) != nil
                    || keychainLoad(key: Provider.openai.keychainKey) != nil
                if !hasAnyKey {
                    self.popoverVC.showNoBanner()
                }
            }
        }
    }

    func refreshStatusBar() {
        guard let button = statusItem.button else { return }

        let anthropicCost = latestAnthropic?.totalCost ?? 0
        let openaiCost = latestOpenAI?.totalCost ?? 0
        let totalCost = anthropicCost + openaiCost
        let totalTokens = (latestAnthropic?.totalInputTokens ?? 0) + (latestAnthropic?.totalOutputTokens ?? 0)
            + (latestOpenAI?.totalInputTokens ?? 0) + (latestOpenAI?.totalOutputTokens ?? 0)

        // If no keys configured, keep hexagon
        let hasAnyKey = keychainLoad(key: Provider.anthropic.keychainKey) != nil
            || keychainLoad(key: Provider.openai.keychainKey) != nil
        if !hasAnyKey {
            button.image = nil
            button.title = "⬡"
            button.font = .systemFont(ofSize: 14)
            button.imagePosition = .noImage
            statusItem.length = NSStatusItem.variableLength
            return
        }

        switch displayMode {
        case .combined:
            button.image = nil
            button.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            button.title = formatCost(totalCost)
            button.imagePosition = .noImage
            statusItem.length = NSStatusItem.variableLength

        case .split:
            button.image = nil
            button.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            button.title = "A:\(formatCost(anthropicCost)) O:\(formatCost(openaiCost))"
            button.imagePosition = .noImage
            statusItem.length = NSStatusItem.variableLength

        case .graph:
            button.title = ""
            button.image = makeDualCostImage()
            button.imagePosition = .imageOnly
            statusItem.length = 68

        case .tokens:
            button.image = nil
            button.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            button.title = formatTokens(totalTokens)
            button.imagePosition = .noImage
            statusItem.length = NSStatusItem.variableLength
        }
    }

    func showSettings() {
        if settingsPanel == nil {
            settingsPanel = SettingsPanel()
            settingsPanel?.onSave = { [weak self] in
                self?.fetchAll()
            }
        }
        settingsPanel?.center()
        settingsPanel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func togglePopover() {
        if popover.isShown {
            popover.close()
        } else if let button = statusItem.button {
            // Show first (forces view loading), then populate data
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()

            if let anthropic = latestAnthropic, let openai = latestOpenAI {
                popoverVC.update(anthropic: anthropic, openai: openai)
            }

            // Check if we should show no-keys banner
            let hasAnyKey = keychainLoad(key: Provider.anthropic.keychainKey) != nil
                || keychainLoad(key: Provider.openai.keychainKey) != nil
            if !hasAnyKey {
                popoverVC.showNoBanner()
            }

            // Trigger refresh if cache is stale
            if !isCacheValid(for: timePeriod, interval: refreshInterval) {
                fetchAll()
            }
        }
    }
}

// MARK: - Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
