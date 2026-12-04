import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var showControls = true
    @State private var pinDraft = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.connected {
                VideoSurface(
                    layer: model.displayLayer,
                    videoSize: model.videoSize
                ) { phase, x, y in
                    model.sendTouch(phase: phase, x: x, y: y)
                }
                .ignoresSafeArea()

                VStack {
                    if showControls {
                        topBar
                        Spacer()
                        bottomBar
                    } else {
                        // 隐藏控制条后仍留一条细线，点它唤回按钮。
                        VStack {
                            Spacer()
                            Button { showControls = true } label: {
                                Capsule().fill(Color.white.opacity(0.35)).frame(width: 90, height: 4)
                            }
                            .padding(.bottom, 12)
                        }
                    }
                }
                .animation(.easeOut(duration: 0.2), value: showControls)
                .onTapGesture { showControls.toggle() }

                // 诊断条：常显。收=每秒收到的帧，丢=layer 忙而丢掉的帧，入=真正交给渲染的帧，
                // 间隔=这一秒里平均/最长的两帧间隔。丢帧数为 0 却仍然卡，说明瓶颈在手机端编码。
                statsHud
            } else {
                waitingView
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            pinDraft = model.pin
            model.start()
        }
        // 前后台切换必须显式启停：iOS 挂起 App 之后监听端口还在，但没人 accept，
        // 手机侧看到的是「等不到回应」。回到前台重新 bind 一次最干净。
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                model.start()
            case .background:
                model.stop()
            default:
                break
            }
        }
    }

    private var statsHud: some View {
        VStack {
            HStack {
                Text(model.statsText)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                Spacer()
            }
            .padding(.leading, 16)
            .padding(.top, showControls ? 66 : 12)
            Spacer()
        }
        .allowsHitTesting(false)
    }

    private var topBar: some View {
        HStack(spacing: 16) {
            Label("承象", systemImage: "rectangle.on.rectangle")
                .font(.headline)
            Spacer()
            Text(model.fpsText)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.green)
            if model.videoSize.width > 0 {
                Text("\(Int(model.videoSize.width))×\(Int(model.videoSize.height))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Button { model.setMuted(!model.muted) } label: {
                Image(systemName: model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
            Button { model.stop() } label: {
                Image(systemName: "xmark.circle.fill")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.72))
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            keyButton("返回", systemImage: "arrow.left") { model.sendKey(4) }
            keyButton("主屏", systemImage: "house") { model.sendKey(3) }
            keyButton("音量＋", systemImage: "volume.plus") { model.sendKey(24) }
            keyButton("音量－", systemImage: "volume.minus") { model.sendKey(25) }
            keyButton("播放/暂停", systemImage: "playpause") { model.sendKey(85) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.72))
    }

    private func keyButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var waitingView: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "rectangle.on.rectangle.angled")
                    .font(.system(size: 44))
                    .foregroundColor(.accentColor)

                Text("承象").font(.largeTitle.bold())
                Text("在素象里选「投屏 → 电脑/其他设备」，填入下面的地址和密码。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                VStack(spacing: 8) {
                    Text(model.address)
                        .font(.system(.title2, design: .monospaced))
                        .textSelection(.enabled)
                    HStack {
                        Text("密码")
                        TextField("", text: $pinDraft)
                            .frame(width: 140)
                            .font(.system(size: 30, weight: .bold, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.numberPad)
                            .onChange(of: pinDraft) { newValue in
                                model.setPin(newValue)
                            }
                    }
                }
                .padding()
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))

                Text("等待连接…")
                    .font(.footnote)
                    .foregroundColor(.secondary)

                Text(model.log)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(28)
        }
    }
}

@main
struct ChengXiangApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
