import SwiftUI

/// Help ▸ Keyboard Shortcuts (⌘?): the keys and mouse actions, in their own window.
struct HelpView: View {
    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Self.sections, id: \.title) { section in
                    Text(section.title)
                        .font(.callout.weight(.semibold))
                        .padding(.top, 10)
                    Divider()
                    ForEach(section.items, id: \.0) { key, text in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(key)
                                .font(.callout.monospaced().weight(.semibold))
                                .frame(width: 120, alignment: .leading)
                            Text(text)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 420, idealWidth: 480, minHeight: 400, idealHeight: 640)
        .glassWindowBackground()
    }

    static let sections: [(title: String, items: [(String, String)])] = [
        (tr("파일", "File"), [
            ("⌘O", tr("열기 (끌어다 놓기도 가능)", "Open (or drag and drop)")),
            ("⌘U", tr("YouTube·Apple 팟캐스트 링크 열기", "Open a YouTube or Apple Podcasts link")),
            (tr("파일 메뉴", "File menu"), tr("최근 항목 열기", "Open Recent")),
            ("⌘K", tr("문장 다시 나누기 (Split)", "Split into sentences again")),
        ]),
        (tr("재생 목록", "Playlist"), [
            ("⌘L", tr("재생 목록 창 (붙어 있으면 보이기 / 감추기)", "Playlist window (docked: show / hide)")),
            ("⌘B", tr("기본 패널 보이기 / 숨기기", "Show / hide the main panel")),
            ("⌘D", tr("현재 항목을 재생 목록에 추가", "Add the open item to the playlist")),
            ("⌘] / ⌘[", tr("다음 / 이전 항목", "Next / previous item")),
            (tr("연속 재생", "Continuous"), tr("항목이 끝나면 다음 항목 재생", "The next item plays when one ends")),
            (tr("반복 재생", "Repeat"), tr("마지막 문장에서 ↓ = 다음 항목, 첫 문장에서 ↑ = 이전 항목의 마지막 문장", "↓ on the last sentence = next item, ↑ on the first = the previous item's last sentence")),
        ]),
        (tr("재생", "Playback"), [
            ("Space", tr("재생 / 정지", "Play / pause")),
            ("M", tr("연속 ↔ 반복 재생", "Continuous ↔ repeat")),
            ("1 / 2", tr("연속 / 반복 재생", "Continuous / repeat")),
            ("0", tr("처음으로 가서 재생", "Go to the start and play")),
            ("S", tr("현재 문장 처음부터 재생", "Replay the current sentence")),
            ("↑ / ↓, A / D, K / J", tr("이전 / 다음 문장 재생", "Play the previous / next sentence")),
            (tr("번호 클릭", "Click number"), tr("그 문장 재생", "Play that sentence")),
            ("V", tr("화면 자막 켜기 / 끄기", "Show / hide the subtitle on screen")),
            ("⇧V", tr("왼쪽 문장 목록 가리기 / 모두 보이기", "Mask / show the sentence list")),
            ("X", tr("현재 문장 미재생 표시 / 해제 (반복 재생의 ↑↓·A/D가 건너뜀)", "Mark / unmark the sentence as skipped (↑↓, A/D pass it in repeat mode)")),
            ("B", tr("현재 문장 북마크 / 해제 (녹색으로 표시)", "Bookmark / unbookmark the sentence (tinted green)")),
            ("Tab / ⇧Tab", tr("다음 / 이전 북마크 문장 재생 (끝에서 처음으로 돌아감)", "Play the next / previous bookmarked sentence (wraps around)")),
        ]),
        (tr("커서", "Cursor"), [
            (tr("드래그", "Drag"), tr("커서 이동", "Move the cursor")),
            ("← / →", tr("커서 1초 이동", "Move the cursor 1 s")),
            ("⇧ + ← / →", tr("커서 미세 이동 (1프레임 · 0.01초)", "Nudge the cursor (1 frame · 0.01 s)")),
            ("⌥ + ← / →", tr("이전 / 다음 구분선으로 이동 후 정지 (선택)", "Go to the previous / next boundary, stop and select it")),
            (tr("⌘ + 휠, 핀치", "⌘ + wheel, pinch"), tr("타임라인 확대 / 축소", "Zoom the timeline in / out")),
            ("⇧ + + / −", tr("타임라인 확대 / 축소", "Zoom the timeline in / out")),
            ("⌘T", tr("타임라인 보이기 / 숨기기", "Show / hide the timeline")),
            (tr("드래그(타임라인 위 막대)", "Drag (bar above the timeline)"), tr("타임라인 높이 조절 (보이는 줄 수, 최소 1줄)", "Resize the timeline (rows shown, at least one)")),
        ]),
        (tr("구분선", "Boundaries"), [
            (tr("클릭(선)", "Click (line)"), tr("구분선 선택", "Select a boundary")),
            (tr("드래그(선)", "Drag (line)"), tr("구분선 이동 (선 위에서 ↔ 커서)", "Move a boundary (↔ pointer over it)")),
            ("⌘ + ← / →", tr("선택한 구분선 1프레임 이동 (구분선 앞뒤 자막을 두 줄로 보여 줌)", "Move the selected boundary by a frame (shows the subtitles on both sides)")),
            ("C", tr("커서 위치에 구분선 추가", "Add a boundary at the cursor")),
            (tr("더블클릭", "Double-click"), tr("그 위치에 구분선 추가", "Add a boundary there")),
            ("⌘ + Delete", tr("선택한 구분선 삭제", "Delete the selected boundary")),
            (tr("우클릭(선)", "Right-click (line)"), tr("구분선 삭제 메뉴", "Menu to delete a boundary")),
            (tr("우클릭", "Right-click"), tr("재생 위치 이후 구분선 모두 삭제 (노래 단위로 나눌 때)", "Delete every boundary after the playhead (splitting by song)")),
        ]),
    ]
}

/// Help menu item that opens the shortcuts window.
struct HelpMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(tr("키보드 단축키", "Keyboard Shortcuts")) { openWindow(id: HelpView.windowID) }
            .keyboardShortcut("/", modifiers: [.command, .shift])
    }
}

extension HelpView {
    static let windowID = "help"
}
