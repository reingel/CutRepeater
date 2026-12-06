# CutRepeater


mp4, mp3를 로딩하여 문장 구조로 나누고 반복재생하여 어학학습하는 프로그램이다.

## 참조 프로젝트
~/dev/_language/LangRepeater: 학습 방법 참조
~/dev/util/VideoCutter: UI 참조

## 기능
- 열기: mp4, mp3를 불러온다.
- mp4의 경우 재생영상과 타임라인, mp3는 타임라인(음성파형)을 보여준다.
- 문장단위로 구분하고 구분선을 나타낸다.
- 재생커서와 구분선 이동 가능(VideoCutter 참조)
- 연속재생(구분선 무시), 반복재생(구분선을 만나면 이전 구분선으로 이동 후 정지) 모드
- 문장 이동(↑↓·A/D)과 S는 바로 재생한다. ⇧+←/→ 구분선 이동은 그 구분선을 선택하고 정지한다(구분선 수정용).
- 같은 이름의 .srt 파일이 있으면 불러와 영상 영역에 자막을 표시한다(mp3는 파형 아래, V 키로 보이기/숨기기).
- .srt가 있으면 자막 경계를 참고해 구분선을 추가한다(근처 쉼에 맞춤, 자막 안의 쉼 구분선은 제거).
- 마지막 재생 위치를 저장하고 열 때 복원한다.
- 앱을 실행하면 마지막으로 학습한 파일을 자동으로 연다(UserDefaults `lastMediaPath`, `CUTREPEATER_OPEN`이 있으면 그 파일이 우선).
- X로 미재생 문장을 표시한다(VideoCutter의 버림 표시와 같은 모양). 반복재생의 ↑↓·A/D 이동은 X 문장을 건너뛰고, 연속재생은 X 문장도 재생한다. 번호 클릭은 X 문장도 재생한다.

## 개발
- SwiftPM + SwiftUI(macOS 15+), Xcode 없이 Command Line Tools로 빌드한다. 미디어 분석은 Homebrew `ffmpeg`/`ffprobe` CLI를 호출하고, 재생은 AVPlayer로 한다.
- 빌드: `swift build` / 앱 번들: `scripts/build_app.sh` → `CutRepeater.app`
- 앱 아이콘: `swift scripts/make_icon.swift`로 `Resources/AppIcon.icns`(+미리보기 `AppIcon.png`)를 다시 그린다.
- 문장 분리 점검(GUI 없이): `.build/debug/CutRepeater --selftest <파일> [--params 무음기준dB,최소쉼,최소문장,최대문장] [--no-srt]`
- 파일을 연 채로 실행: `CUTREPEATER_OPEN=<파일> ./CutRepeater.app/Contents/MacOS/CutRepeater`
  - `CUTREPEATER_REPEAT=1`: 반복 모드로 연다
  - `CUTREPEATER_PLAY=<n>`: 로딩이 끝나면 n번째 문장을 재생한다
  - `CUTREPEATER_NAV=1,-1`: 그다음 1초 간격으로 ↓, ↑ 이동을 하고 도착한 문장 번호를 출력한다
  - `CUTREPEATER_DEBUG=1`: 반복 모드가 멈출 때 시각과, 타임라인이 자동 스크롤할 때 대상 줄을 출력한다
  - `CUTREPEATER_ZOOM=3`: 타임라인 확대 단계(1~4)
  - `CUTREPEATER_SCROLLTEST=1`: 타임라인을 첫 줄부터 끝 줄까지 한 줄씩 스크롤하고 걸린 시간(ms/줄)을 출력한 뒤 종료한다(성능 측정)
- 문장 분리 기본값은 `SplitParams`([SentenceSplitter.swift](Sources/CutRepeater/SentenceSplitter.swift))에 있다.
- 구분선은 미디어 옆 `<파일 이름>.cutrepeater.json`에 저장된다([SidecarStore.swift](Sources/CutRepeater/SidecarStore.swift)).
- macOS 27 SDK의 `@State`는 Xcode 전용 매크로라서 CLT에서 빌드되지 않는다. 대신 `@ViewState`(typealias)를 쓴다.
- 타임라인 행은 `LazyVStack`으로 그린다. `VStack`으로 그리면 썸네일이 도착할 때마다 모든 행이 다시 그려진다. 그러면 메인 스레드가 밀려 반복 모드 정지가 0.8초까지 늦어진 적이 있다.
- NSEvent 로컬 모니터에서는 그 이벤트 종류에 있는 속성만 읽는다. 예를 들어 휠 이벤트에서 `magnification`을 읽으면 NSInternalInconsistencyException이 나고, AppKit이 그 이벤트를 버려서 휠 스크롤이 통째로 동작하지 않는다.
- 타임라인 행을 그리는 코드는 행마다(스크롤 중 새 행이 생길 때마다) 실행된다. 그 안에서는 파일 전체를 훑는 계산을 하지 않는다. 예를 들어 잡음 수준 계산(전체 정렬)은 `Envelope`에 한 번만 해 두고, 문장 범위는 `ProjectModel.segments(in:_:)` 이진 탐색으로 구한다. 파형 min/max는 `Envelope.range`(블록 피라미드)로 읽는다.
