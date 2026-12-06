// main.swift — macOS 极简音乐播放器（横版紧凑布局）
// Ctrl 之外的功能：F8 播放/暂停；Option+← 从头播放；空格 播放/暂停（窗口激活时）
// 支持从 Finder「打开方式 → MiniPlayer」直接打开音频

import SwiftUI
import AVFoundation
import AppKit
import Combine
import MediaPlayer
import Carbon.HIToolbox

// MARK: - 日志

enum MPLog {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MiniPlayer.log")
    static func w(_ s: String) {
        guard let d = "\(Date()) \(s)\n".data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile(); fh.write(d); try? fh.close()
        } else {
            try? d.write(to: url)
        }
    }
}

// MARK: - 全局热键

final class GlobalHotKey {
    static let shared = GlobalHotKey()
    var handler: (() -> Void)?
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var registered = false

    func register() {
        guard !registered else { return }
        registered = true

        var hotKeyID = EventHotKeyID(signature: OSType(0x4D504C4C), id: 1)   // 'MPLL'
        let status = RegisterEventHotKey(UInt32(kVK_LeftArrow), UInt32(optionKey),
                                         hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr { NSLog("MiniPlayer: 注册 Option+← 失败 (\(status))") }

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { (_, event, _) -> OSStatus in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            if hk.id == 1 {
                DispatchQueue.main.async { GlobalHotKey.shared.handler?() }
            }
            return noErr
        }, 1, &spec, nil, &eventHandler)
    }
}

// MARK: - 布局

enum LayoutMode {
    case landscape
    case portrait
}

// MARK: - 播放引擎

final class PlayerModel: ObservableObject {
    static let shared = PlayerModel()

    @Published var fileName: String = "未选择音频文件"
    @Published var isPlaying: Bool = false
    @Published var duration: Double = 0
    @Published var currentTime: Double = 0
    @Published var sliderValue: Double = 0
    @Published var pitchChoice: Int = -2
    @Published var speed: Double = 1.0
    @Published var message: String? = nil
    @Published var recent: [URL] = []
    @Published var recentIndex: Int = 0
    @Published var layout: LayoutMode = .landscape
    @Published var channel: Int = 0      // 0=双声道, -1=左, 1=右

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let channelMixer = AVAudioMixerNode()

    private var file: AVAudioFile?
    private var sampleRate: Double = 44100
    private var isDragging = false
    private var anchorDate: Date?
    private var anchorPosition: Double = 0
    private var scheduleGeneration = 0
    private var remoteTokens: [(MPRemoteCommand, Any)] = []

    private let recentKey = "recentFiles"

    init() {
        engine.attach(player)
        engine.attach(timePitch)
        engine.attach(channelMixer)
        timePitch.pitch = Float(pitchChoice * 100)
        timePitch.rate = Float(speed)
        setupRemoteCommands()
        loadRecent()
    }

    // MARK: 最近播放

    private func loadRecent() {
        let paths = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        recent = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func remember(_ url: URL) {
        var paths = (UserDefaults.standard.stringArray(forKey: recentKey) ?? [])
            .filter { $0 != url.path }
        paths.insert(url.path, at: 0)
        if paths.count > 10 { paths = Array(paths.prefix(10)) }
        UserDefaults.standard.set(paths, forKey: recentKey)
        loadRecent()
        recentIndex = 0
    }

    // MARK: 列表键盘选择

    func moveSelection(_ delta: Int) {
        guard !recent.isEmpty else { return }
        recentIndex = max(0, min(recent.count - 1, recentIndex + delta))
    }

    func playSelected() {
        guard recentIndex >= 0, recentIndex < recent.count else { return }
        open(url: recent[recentIndex])
    }

    // MARK: 媒体键

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        let play = center.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.play() }
            return .success
        }
        let pause = center.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.pause() }
            return .success
        }
        let toggle = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.togglePlay() }
            return .success
        }
        remoteTokens = [(center.playCommand, play),
                        (center.pauseCommand, pause),
                        (center.togglePlayPauseCommand, toggle)]
    }

    private func updateNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: fileName,
            MPMediaItemPropertyArtist: "MiniPlayer",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? speed : 0.0,
        ]
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    // MARK: 打开文件

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio]
        panel.message = "选择要播放的音频文件"
        panel.prompt = "打开"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url: url)
    }

    func open(url: URL) {
        load(url: url) { [weak self] ok in
            if ok { self?.play() }
        }
    }

    private func load(url: URL, completion: ((Bool) -> Void)? = nil) {
        stop()
        message = "加载中…"

        let url = url
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                // 大头：读文件（外置盘可能很慢）——放到后台
                let f = try AVAudioFile(forReading: url)
                let sr = f.processingFormat.sampleRate
                let dur = Double(f.length) / sr

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.file = f
                    self.sampleRate = sr
                    self.duration = dur
                    self.fileName = url.lastPathComponent
                    self.message = nil

                    self.engine.disconnectNodeOutput(self.player)
                    self.engine.disconnectNodeOutput(self.timePitch)
                    self.engine.disconnectNodeOutput(self.channelMixer)
                    self.engine.connect(self.player, to: self.timePitch, format: f.processingFormat)
                    self.engine.connect(self.timePitch, to: self.channelMixer, format: f.processingFormat)
                    self.engine.connect(self.channelMixer, to: self.engine.mainMixerNode, format: f.processingFormat)
                    self.applyChannel()
                    self.engine.prepare()
                    if !self.engine.isRunning { try? self.engine.start() }

                    self.currentTime = 0
                    self.sliderValue = 0
                    self.remember(url)
                    self.updateNowPlaying()
                    completion?(true)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.file = nil
                    self.message = "无法读取该音频：\(error.localizedDescription)"
                    completion?(false)
                }
            }
        }
    }

    // MARK: 控制

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    func play() {
        guard let f = file else { return }
        if !engine.isRunning { try? engine.start() }
        if currentTime >= duration { currentTime = 0 }

        let startFrame = AVAudioFramePosition(currentTime * sampleRate)
        guard startFrame < f.length else { return }
        startSegment(from: startFrame)
        updateNowPlaying()
    }

    private func startSegment(from frame: AVAudioFramePosition) {
        guard let f = file else { return }
        let remaining = f.length - frame
        guard remaining > 0 else { return }

        scheduleGeneration += 1
        let gen = scheduleGeneration

        player.stop()
        player.scheduleSegment(f, startingFrame: frame,
                               frameCount: AVAudioFrameCount(remaining),
                               at: nil) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.scheduleGeneration == gen else { return }
                self.finishPlayback()
            }
        }
        player.play()

        anchorPosition = Double(frame) / sampleRate
        anchorDate = Date()
        currentTime = anchorPosition
        isPlaying = true
    }

    private func finishPlayback() {
        guard let f = file, f.length > 0 else {
            isPlaying = false
            anchorDate = nil
            currentTime = duration
            anchorPosition = duration
            sliderValue = duration
            updateNowPlaying()
            return
        }
        // 播放结束后自动从头再播（单曲循环）
        currentTime = 0
        anchorPosition = 0
        startSegment(from: 0)
        updateNowPlaying()
    }

    func pause() {
        guard isPlaying else { return }
        currentTime = livePosition()
        scheduleGeneration += 1
        player.stop()
        anchorDate = nil
        anchorPosition = currentTime
        isPlaying = false
        updateNowPlaying()
    }

    func stop() {
        scheduleGeneration += 1
        player.stop()
        isPlaying = false
        anchorDate = nil
        currentTime = 0
        anchorPosition = 0
        sliderValue = 0
        updateNowPlaying()
    }

    func playFromStart() {
        stop()
        play()
    }

    func seek(to time: Double) {
        guard let f = file else { return }
        let clamped = min(max(time, 0), duration)
        currentTime = clamped
        sliderValue = clamped
        anchorPosition = clamped

        if isPlaying {
            let startFrame = AVAudioFramePosition(clamped * sampleRate)
            if startFrame < f.length {
                startSegment(from: startFrame)
            } else {
                finishPlayback()
            }
        } else {
            anchorDate = nil
        }
        updateNowPlaying()
    }

    func applyPitch() { timePitch.pitch = Float(pitchChoice * 100) }

    func applyChannel() { channelMixer.pan = Float(channel) }

    func applySpeed() {
        if isPlaying {
            let pos = livePosition()
            anchorPosition = pos
            anchorDate = Date()
            currentTime = pos
        }
        timePitch.rate = Float(speed)
        updateNowPlaying()
    }

    func setDragging(_ dragging: Bool) { isDragging = dragging }

    private func livePosition() -> Double {
        guard isPlaying, let anchor = anchorDate else { return currentTime }
        return min(duration, anchorPosition + Date().timeIntervalSince(anchor) * speed)
    }

    func refresh() {
        guard !isDragging else { return }
        if isPlaying { currentTime = livePosition() }
        sliderValue = currentTime
    }
}

// MARK: - 界面

private var spaceKeyMonitor: Any?

struct RecentRow: View {
    let url: URL
    let isCurrent: Bool
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Text(url.lastPathComponent)
            .font(.system(size: 15))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.vertical, 3)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.accentColor.opacity(0.35)
                          : (isCurrent ? Color.accentColor.opacity(0.15) : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5)
            )
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: action)
            .help(url.path)
    }
}

struct ContentView: View {
    @ObservedObject private var model = PlayerModel.shared
    private let ticker = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            if model.layout == .landscape {
                landscapeBody
            } else {
                portraitBody
            }
        }
        .onReceive(ticker) { _ in model.refresh() }
        .onChange(of: model.layout) { _, _ in
            DispatchQueue.main.async { clampWindowToScreen() }
        }
        .onAppear {
            NSApp.activate(ignoringOtherApps: true)
            GlobalHotKey.shared.handler = { PlayerModel.shared.playFromStart() }
            GlobalHotKey.shared.register()
            installSpaceKey()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { clampWindowToScreen() }
        }
        .onDisappear {
            if let m = spaceKeyMonitor {
                NSEvent.removeMonitor(m)
                spaceKeyMonitor = nil
            }
        }
    }

    // MARK: 横屏

    private var landscapeBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            slider
            if let message = model.message {
                Text(message).font(.system(size: 14)).foregroundStyle(.red)
            }
            HStack(alignment: .center, spacing: 10) {
                controlColumn
                transport
                Spacer(minLength: 0)
                recentPanel
            }
            .frame(maxHeight: .infinity)
        }
        .padding(22)
        .frame(width: 900, height: 330)
    }

    // MARK: 竖屏

    private var portraitBody: some View {
        VStack(spacing: 8) {
            Text(model.fileName)
                .font(.system(size: 21, weight: .semibold))
                .lineLimit(1)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)

            HStack {
                Text(fmt(model.currentTime))
                Spacer()
                Text(fmt(model.duration))
            }
            .font(.system(size: 14, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)

            slider

            if let message = model.message {
                Text(message).font(.system(size: 13)).foregroundStyle(.red)
            }

            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(model.recent.prefix(10).enumerated()), id: \.element) { idx, url in
                    RecentRow(url: url,
                              isCurrent: url.lastPathComponent == model.fileName,
                              isSelected: idx == model.recentIndex) {
                        model.open(url: url)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 0) {
                Button { model.togglePlay() } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 44))
                        .frame(width: 112, height: 112)
                        .background(Circle().fill(Color.accentColor.opacity(0.15)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(model.duration == 0)

                Button { model.stop() } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 26))
                        .frame(width: 74, height: 74)
                        .background(Circle().fill(Color.secondary.opacity(0.12)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(model.duration == 0)
            }

            portraitControls
        }
        .padding(12)
        .frame(width: 270, height: 820)
    }

    private var portraitControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("变调").font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
            HStack(spacing: 5) {
                chipSmall("原调", model.pitchChoice == 0) { model.pitchChoice = 0; model.applyPitch() }
                chipSmall("-1", model.pitchChoice == -1) { model.pitchChoice = -1; model.applyPitch() }
                chipSmall("-2", model.pitchChoice == -2) { model.pitchChoice = -2; model.applyPitch() }
            }
            Text("速度").font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
            HStack(spacing: 5) {
                chipSmall("0.5×", model.speed == 0.5) { model.speed = 0.5; model.applySpeed() }
                chipSmall("0.75×", model.speed == 0.75) { model.speed = 0.75; model.applySpeed() }
                chipSmall("0.9×", model.speed == 0.9) { model.speed = 0.9; model.applySpeed() }
                chipSmall("原速", model.speed == 1.0) { model.speed = 1.0; model.applySpeed() }
            }
            Text("声道").font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
            HStack(spacing: 5) {
                chipSmall("双", model.channel == 0) { model.channel = 0; model.applyChannel() }
                chipSmall("左", model.channel == -1) { model.channel = -1; model.applyChannel() }
                chipSmall("右", model.channel == 1) { model.channel = 1; model.applyChannel() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chipSmall(_ title: String, _ selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(selected ? Color.accentColor : Color.secondary.opacity(0.15))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 顶部

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(model.fileName)
                .font(.system(size: 32, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text("\(fmt(model.currentTime)) / \(fmt(model.duration))")
                .font(.system(size: 22, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private var slider: some View {
        Slider(
            value: Binding(get: { model.sliderValue },
                           set: { model.sliderValue = $0 }),
            in: 0...max(model.duration, 0.01),
            onEditingChanged: { editing in
                model.setDragging(editing)
                if !editing { model.seek(to: model.sliderValue) }
            }
        )
        .controlSize(.large)
        .tint(.accentColor)
    }

    // MARK: 左：三组选项竖排

    private var controlColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            controlRow("变调") {
                chip("原调", model.pitchChoice == 0) { model.pitchChoice = 0; model.applyPitch() }
                chip("-1", model.pitchChoice == -1) { model.pitchChoice = -1; model.applyPitch() }
                chip("-2", model.pitchChoice == -2) { model.pitchChoice = -2; model.applyPitch() }
            }
            controlRow("速度") {
                chip("0.5×", model.speed == 0.5) { model.speed = 0.5; model.applySpeed() }
                chip("0.75×", model.speed == 0.75) { model.speed = 0.75; model.applySpeed() }
                chip("0.9×", model.speed == 0.9) { model.speed = 0.9; model.applySpeed() }
                chip("原速", model.speed == 1.0) { model.speed = 1.0; model.applySpeed() }
            }
            controlRow("声道") {
                chip("双", model.channel == 0) { model.channel = 0; model.applyChannel() }
                chip("左", model.channel == -1) { model.channel = -1; model.applyChannel() }
                chip("右", model.channel == 1) { model.channel = 1; model.applyChannel() }
            }
        }
    }

    private func controlRow<Content: View>(_ title: String,
                                           @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)
            HStack(spacing: 8, content: content)
        }
    }

    // MARK: 中：播放/停止

    private var transport: some View {
        HStack(spacing: 26) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 58))
                    .frame(width: 148, height: 148)
                    .background(Circle().fill(Color.accentColor.opacity(0.15)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(model.duration == 0)

            Button { model.stop() } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 36))
                    .frame(width: 96, height: 96)
                    .background(Circle().fill(Color.secondary.opacity(0.12)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(model.duration == 0)
        }
    }

    // MARK: 右：最近播放（无标题）

    private var recentPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(model.recent.prefix(10).enumerated()), id: \.element) { idx, url in
                    RecentRow(url: url,
                              isCurrent: url.lastPathComponent == model.fileName,
                              isSelected: idx == model.recentIndex) {
                        model.open(url: url)
                    }
                }
            }
        }
        .frame(width: 200)
    }

    // MARK: 工具

    private func clampWindowToScreen() {
        guard let w = NSApp.windows.first(where: { $0.title == "MiniPlayer" }),
              let vf = (w.screen ?? NSScreen.main)?.visibleFrame else { return }
        var f = w.frame
        if f.width > vf.width { f.size.width = vf.width }
        if f.height > vf.height { f.size.height = vf.height }
        if f.maxX > vf.maxX { f.origin.x = vf.maxX - f.width }
        if f.minX < vf.minX { f.origin.x = vf.minX }
        if f.maxY > vf.maxY { f.origin.y = vf.maxY - f.height }
        if f.minY < vf.minY { f.origin.y = vf.minY }
        w.setFrame(f, display: true)
    }

    private func installSpaceKey() {
        guard spaceKeyMonitor == nil else { return }
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let win = NSApp.keyWindow, win.title == "MiniPlayer" else { return event }
            if win.firstResponder is NSTextView { return event }
            let flags = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.function, .numericPad])
            guard flags.isEmpty else { return event }
            let model = PlayerModel.shared
            switch event.keyCode {
            case 49:                       // 空格：播放/暂停
                model.togglePlay()
                return nil
            case 126:                      // ↑
                model.moveSelection(-1)
                return nil
            case 125:                      // ↓
                model.moveSelection(1)
                return nil
            case 36, 76:                   // 回车：播放选中
                model.playSelected()
                return nil
            default:
                return event
            }
        }
    }

    private func chip(_ title: String, _ selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .frame(minWidth: 48)
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .background(selected ? Color.accentColor : Color.secondary.opacity(0.15))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func fmt(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - 打开文件（Finder）

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            PlayerModel.shared.open(url: url)
        }
    }
}

// MARK: - App

@main
struct MiniPlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Window("MiniPlayer", id: "main") {
            ContentView()
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开音频…") { PlayerModel.shared.chooseFile() }
                    .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button("横屏界面") { PlayerModel.shared.layout = .landscape }
                    .keyboardShortcut("1", modifiers: [.command, .option])
                Button("竖屏界面") { PlayerModel.shared.layout = .portrait }
                    .keyboardShortcut("2", modifiers: [.command, .option])
            }
        }
    }
}
