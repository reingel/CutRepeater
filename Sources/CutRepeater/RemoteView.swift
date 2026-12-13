import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// File ▸ 아이폰 리모컨: turn the remote server on, and a QR code / address to open on the iPhone.
struct RemoteSheet: View {
    let server: RemoteServer
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("아이폰 리모컨", "iPhone Remote")).font(.title2.weight(.semibold))
            Toggle(tr("리모컨 켜기", "Turn on the remote"), isOn: Binding(get: { server.isEnabled }, set: { server.isEnabled = $0 }))
                .toggleStyle(.switch)

            if let error = server.lastError {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            if server.isRunning {
                let urls = server.urls
                HStack(alignment: .top, spacing: 18) {
                    if let url = urls.first, let qr = Self.qrImage(url) {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 180, height: 180)
                            .padding(8)
                            .background(.white, in: RoundedRectangle(cornerRadius: 8))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(tr("1. 아이폰을 Mac과 같은 Wi-Fi에 연결합니다.", "1. Connect the iPhone to the same Wi-Fi as the Mac."))
                        Text(tr("2. 카메라로 QR을 찍어 Safari로 엽니다.", "2. Scan the QR code with the Camera and open it in Safari."))
                        Text(tr("3. 공유 → 홈 화면에 추가 하면 앱처럼 전체 화면으로 열립니다.", "3. Share → Add to Home Screen, then open it from the icon: full screen, without the address bar."))
                        Text(tr("위 1/3: 연속/반복 모드, 현재 문장 북마크(B). 아래 2/3: 탭 = 재생/정지(Space), 두 번 탭 = 자막 켬/끔(V), ← 쓸기 = 이전 문장(A), → 쓸기 = 다음 문장(D), ↑ 쓸기 = 문장 다시(S)", "Top third: continuous / repeat mode, bookmark the current sentence (B). Bottom two-thirds: tap = play / pause (Space), double tap = subtitles on / off (V), swipe ← = previous sentence (A), swipe → = next sentence (D), swipe ↑ = replay the sentence (S)"))
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(urls, id: \.self) { url in
                    HStack {
                        Text(url).font(.callout.monospaced()).textSelection(.enabled)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help(tr("주소 복사", "Copy address"))
                    }
                }
                SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.status(server.lastCommandAt, now: context.date))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(tr(".local 주소로 안 열리면 숫자(IP) 주소를 쓰세요. 주소의 토큰이 있어야 조작할 수 있습니다.", "If the .local address doesn't open, use the numeric (IP) one. Only an address with its token can control the app."))
                    .font(.caption).foregroundStyle(.secondary)
            } else if server.isEnabled && server.lastError == nil {
                ProgressView().controlSize(.small)
            }

            HStack {
                Spacer()
                Button(tr("닫기", "Close"), action: onClose).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private static func status(_ last: Date?, now: Date) -> String {
        guard let last else { return tr("아직 받은 명령이 없습니다", "No commands received yet") }
        let s = max(0, Int(now.timeIntervalSince(last)))
        return s < 2 ? tr("방금 명령을 받았습니다", "Command just received") : tr("\(s)초 전 명령을 받았습니다", "Last command \(s) s ago")
    }

    /// A crisp QR code for `text`.
    static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
