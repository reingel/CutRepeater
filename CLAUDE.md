# CutRepeater


mp4, mp3를 로딩하여 문장 구조로 나누고 반복재생하여 어학학습하는 프로그램이다.

## 참조 프로젝트
~/dev/_language/LangRepeater: 학습 방법 참조
~/dev/util/VideoCutter: UI 참조

## 기능
- 열기: mp4, mp3를 불러온다.
- YouTube 열기(⌘U, 링크 끌어다 놓기도 가능): 내려받지 않고 스트림으로 바로 재생한다. yt-dlp로 HLS 주소를 얻어 AVPlayer로 재생하고, 실패하면 H.264+AAC 스트림을 합친 composition으로 대신한다. 파형은 ffmpeg가 오디오 스트림을 파이프로 읽어 만들고, 타임라인 썸네일은 YouTube storyboard 이미지를 잘라 쓴다. 스트림 URL이 만료되어 재생이 실패하면 다시 해석해 이어서 재생한다.
- YouTube 자막: 말하는 언어의 수동 자막을, 없으면 자동 자막(`<lang>-orig`)을 json3로 받아 문장 단위로 다시 나눈다([SentenceSegmenter.swift](Sources/CutRepeater/SentenceSegmenter.swift)). 문장 부호에서 끊고, 너무 긴 문장은 쉼표·쉼에서 나누고, 짧은 조각은 이웃과 합친다. 이 문장 자막의 경계로 구분선을 만든다. 로컬 .srt는 문장 재구성 없이 줄 단위 그대로 쓴다.
- 띄어쓰기 없는 언어(ja·zh·th)는 `NLTokenizer`로 단어 경계를 구해, 단어 중간(자동 자막·Whisper 조각 사이)에서 끊지 않는다(`SentenceSegmenter.hints`). 일본어는 형태소 단위라서 조사·조동사·접미사(た, ちゃん, ます…) 앞과 お·ご 뒤도 끊지 않는다. 문장 부호가 거의 없으면 문장 끝말(ます·です·ね·よ… 강, の·か·た… 약) 뒤에 짧은 쉼(강 0.15초, 약 0.35초)이 있을 때 문장을 끝낸다. Whisper는 일본어·중국어에 문장 부호가 있는 `initial_prompt`를 주어 。？！를 찍게 한다(`WhisperService.punctuationPrompts`, 결과 json의 `prompted`가 없는 예전 일본어·중국어 받아쓰기는 다시 받아쓴다).
- 자막이 없거나 자동 자막에 문장 부호가 거의 없으면 안내만 하고, 사이드 패널의 "Whisper로 받아쓰기"를 눌렀을 때만 faster-whisper(small)로 백그라운드 받아쓰기를 한다(캐시된 받아쓰기는 열 때 바로 쓴다). 끝나면 자막과 구분선을 새로 만든다(손으로 고친 구분선이 있으면 Split을 기다린다). Whisper 자막일 때는 "Whisper로 다시 받아쓰기"(확인 창, `startWhisper(again:)`)가 캐시를 무시하고 새로 받아쓴다. 결과는 끝날 때 바꿔 쓰므로 취소(`cancelWhisper`)하면 예전 받아쓰기가 남는다.
- 문장 나누기 설정(슬라이더·자막 경계 체크)은 메뉴의 설정…(⌘,, [SettingsView.swift](Sources/CutRepeater/SettingsView.swift))에 있다. 바꾸면 `ProjectModel.autoSplit()`이 다시 나눈다.
- 팟캐스트(Apple Podcasts 링크, ⌘U·끌어다 놓기): 에피소드 링크(`?i=<에피소드 ID>`)는 yt-dlp(`apple:podcasts`)로 오디오 주소·제목·길이를 얻고, 한 번 내려받아 `Podcasts/<에피소드 ID>/audio.<확장자>`와 `episode.json`으로 보관한다([PodcastService.swift](Sources/CutRepeater/PodcastService.swift)). 팟캐스트 서버가 요청·클라이언트마다 광고를 달리 끼워 길이가 달라지므로(The Daily: curl 1701초, ffmpeg 1822초) 스트리밍하지 않는다. 프로그램 링크(`id<프로그램>`만)는 iTunes Lookup API(`entity=podcastEpisode`)로 에피소드 목록을 보여 준다(에피소드 ID로 Lookup하면 결과가 없다). 자막이 없으므로 "Whisper로 받아쓰기"를 누르면 받아쓴다.
- 재생 목록(메뉴 "재생 목록", ⇧⌘L 창 [PlaylistView.swift](Sources/CutRepeater/PlaylistView.swift)): 이름 붙인 목록 여러 개를 UserDefaults `playlists`(JSON), 쓰는 목록을 `activePlaylist`에 둔다([PlaylistStore.swift](Sources/CutRepeater/PlaylistStore.swift)). 연속 재생은 항목이 끝나면(`PlaybackController.onReachEnd`) 다음 항목을 열어 처음부터 재생하고, 반복 재생은 `goToSegment(offset:)`가 첫·끝 문장을 넘어가면 이전 항목의 마지막 문장 / 다음 항목의 첫 문장을 연다(`openPlaylistNeighbour`, `playWhenReady`). 목록에서 연 항목은 지금 재생 모드를 이어 간다(`playlistMode`, 사이드카의 모드 대신). 학습 키(Space·화살표 등)는 메인 창에서만 받는다(`MainWindowReporter`), 다른 창의 목록·텍스트를 방해하지 않도록. 창은 앱이 활성일 때만 `level = .floating`(비활성이면 `.normal`, `PlaylistWindowSetup`)이라 앱을 쓰는 동안 늘 메인 창 앞에 있다. 창 크기는 `setFrameAutosaveName("PlaylistWindow")` + 뜬 뒤 `setFrameUsingName`(SwiftUI가 창 크기를 다시 정하므로)로 기억한다. 세 칸은 HSplitView 대신 HStack과 직접 만든 구분선이다(HSplitView는 저장한 폭을 지키지 않는다). 앞 두 칸 폭은 AppStorage `playlistCategoryWidth`·`playlistListWidth`, 자세히 보기 열 폭은 `playlistColumnSource`·`…Length`·`…Progress`·`…Status`(머리줄의 열 사이 드래그). 오른쪽 칸 보기는 목록·자세히·썸네일(AppStorage `playlistViewMode`). 항목(`Entry`)에 `duration`(열 때 `updateDuration`)과 `status`(학습 전·중·완료, 우클릭 메뉴, nil=학습 전)를 둔다(둘 다 선택 필드라 예전 목록도 읽힌다). 진행률은 사이드카의 `position` ÷ 길이(열린 항목은 재생 시각). 썸네일은 YouTube `i.ytimg.com/vi/<ID>/mqdefault.jpg`, 영상 파일은 10% 지점 프레임, 그 밖은 종류 아이콘.
- 최근 항목 열기: 파일 메뉴와 첫 화면에 파일·YouTube 영상·팟캐스트를 최근 순으로 15개까지 보여준다(UserDefaults `recentMedia`).
- mp4의 경우 재생영상과 타임라인, mp3는 타임라인(음성파형)을 보여준다. 영상 위에서 마우스 포인터가 5초 동안 멈춰 있으면 포인터를 감추고, 움직이면 다시 보인다(`hidesIdleCursor`).
- 문장단위로 구분하고 구분선을 나타낸다. T로 타임라인을 숨기고 보인다(UserDefaults `showTimeline`). 타임라인 위 막대를 드래그해 보이는 줄 수를 정한다(최소 1줄, 메인 영역 최소 높이까지, 음성·영상 따로 UserDefaults `timelineRowsAudio` 5 / `timelineRowsVideo` 3). 파일에 필요한 줄이 더 적으면 그 줄 수에 나눠 펼쳐 패널을 채운다. 스크롤은 모두 SwiftUI `ScrollPosition`으로 한다. 스크롤이 멈추면(0.15초 변화 없음, `onScrollPhaseChange`가 idle) 줄 경계(줄 높이+간격의 배수)로 맞춰 행이 잘리지 않게 하고(`scheduleSnap`), 재생 위치를 따라가는 자동 스크롤도 `scrollTo(y: 줄 × 피치)`로 정확히 줄 경계에 둔다(`RowFollower`). `scrollTo(id, anchor: .top)`은 6pt(줄 간격) 어긋나서, AppKit으로 위치를 고치면 SwiftUI와 서로 고치며 화면이 떨렸다.
- 타임라인 우클릭 메뉴 "재생 위치 이후 구분선 모두 삭제"(`removeCuts(after:)`, 확인 창): 음악 영상을 노래 단위로 나눌 때 쓴다. 합쳐진 문장은 북마크는 하나라도 있으면, X는 모두 X였을 때만 남는다.
- 재생커서와 구분선 이동 가능(VideoCutter 참조)
- 연속재생(구분선 무시), 반복재생(구분선을 만나면 이전 구분선으로 이동 후 정지) 모드
- 반복재생은 출력 장치 지연만큼 구분선보다 일찍 멈춘다([AudioOutput.swift](Sources/CutRepeater/AudioOutput.swift), CoreAudio 지연+안전 여유+버퍼, 0~0.4초, 블루투스 약 0.17초). 이미 보낸 소리는 멈춘 뒤에도 나오므로, 그대로 멈추면 다음 문장 첫소리가 들린다. 문장 시작 위치는 그대로다. `CUTREPEATER_STOP_LEAD=<초>`로 시험할 수 있다.
- 문장 이동(↑↓·A/D·K/J, LangRepeater처럼 J=다음, K=이전)과 S는 바로 재생한다. ←/→는 1초, ⇧+←/→는 1프레임 커서 이동이다. ⌥+←/→ 구분선 이동은 그 구분선을 선택하고 정지한다. ⌘는 구분선 편집이다(⌘+←/→ 선택한 구분선 1프레임 이동, ⌘+Delete 삭제).
- 같은 이름의 .srt 파일이 있으면 불러와 영상 영역에 자막을 표시한다(mp3는 파형 아래). V는 화면 자막(`showSubtitles`)을, ⇧V는 왼쪽 목록 가림(`revealList`)을 켜고 끈다. 둘 다 같은 이름의 UserDefaults에 기억한다. 상태 표시 버튼·리모컨 두 번 탭은 V와 같다.
- 왼쪽 패널 아래는 문장 목록이다(`SubtitleList`, ContentView). 문장마다 `sentenceTexts`를 LangRepeater처럼 가려서 보여 준다(`SubtitleMask`: 첫·끝 단어만, 나머지는 글자마다 `_`, `.,;:?!-'’`는 보임, 띄어쓰기 없는 언어는 첫·끝 글자). `revealList`(⇧V)이면 모든 문장이 가림 없이 보이고, 현재 문장을 가운데로 스크롤한다(⇧V로 줄 높이가 달라져도 현재 문장은 가운데에 둔다). 줄을 누르면 그 문장을 재생한다. 단축키 도움말은 메뉴의 도움말 → 키보드 단축키(⇧⌘/, `HelpView` 창)로 옮겼다.
- 화면 자막은 구분선을 따른다(`ProjectModel.sentenceTexts`). 자막 단어(YouTube json3·Whisper는 단어 시각, .srt는 줄 시각을 글자 수로 나눈 추정, `Subtitles.timedWords`)를 중심 시각이 들어가는 문장에 모은다. 구분선이 바뀔 때마다 다시 만들고, 현재 문장(`playback.currentSegment`)의 것을 보여 주므로 정지 중이나 쉼에서도 보인다. 구분선이 아직 없을 때만 재생 시각의 cue(`displayCue`)를 쓴다. 구분선을 편집하는 동안(`editingCut`: 클릭·드래그, ⌘←/→ 이동, 추가. ⌥←/→로 가서 선택만 한 것은 아니다. 다시 재생하면 선택이 풀린다)에는 V와 상관없이 구분선 앞 문장의 끝과 뒤 문장의 시작을 두 줄로 보여 준다(`selectedCutContext`). 자동 분리(Split)는 여전히 문장 cue(`subtitles`)의 경계를 쓴다.
- .srt가 있으면 자막 경계를 참고해 구분선을 추가한다(근처 쉼에 맞춤, 자막 안의 쉼 구분선은 제거).
- 마지막 재생 위치를 저장하고 열 때 복원한다.
- 앱을 실행하면 마지막으로 학습한 파일, YouTube 영상, 팟캐스트를 자동으로 연다(UserDefaults `lastMediaPath`에 경로나 YouTube·팟캐스트 URL, `CUTREPEATER_OPEN`이 있으면 그것이 우선).
- 아이폰 리모컨(파일 메뉴 "아이폰 리모컨…"): 앱이 포트 8765에 작은 HTTP 서버를 열고([RemoteServer.swift](Sources/CutRepeater/RemoteServer.swift)), 아이폰 Safari가 리모컨 페이지([RemotePage.swift](Sources/CutRepeater/RemotePage.swift))를 연다. 화면 위 1/3은 연속/반복 모드(M)와 현재 문장 북마크(B) 버튼, 아래 2/3에서 탭=Space, 두 번 탭=V(탭은 두 번째 탭을 0.25초 기다린다), 왼쪽으로 쓸기=A, 오른쪽으로 쓸기=D, 위로 쓸기=S. 페이지는 2초마다 `/state`로 버튼 상태를 맞춘다. 주소의 토큰(UserDefaults `remoteToken`)이 있어야 조작된다. 켜기 상태는 `remoteEnabled`.
- 언어: 맥 앱은 시스템(또는 앱별) 언어가 한국어면 한국어, 아니면 영어로 나온다. 문자열은 `tr("한국어", "English")`로 나란히 쓴다([Localization.swift](Sources/CutRepeater/Localization.swift)). 아이폰 페이지는 아이폰 언어(`navigator.language`)를 따른다.
- B로 문장을 북마크한다. 북마크한 문장은 타임라인에 녹색으로 칠하고 번호도 녹색이다. 구분선을 추가하면 두 문장이 북마크를 물려받고, 지워서 합치면 둘 중 하나라도 북마크였으면 남는다. 다시 나누면 X 표시와 같은 규칙으로 옮긴다. `.cutrepeater.json`의 `bookmarked`에 저장한다. Tab / ⇧Tab은 다음 / 이전 북마크 문장으로 가서 재생하고, 끝에서는 반대쪽 끝으로 순환한다(`goToBookmark`).
- X로 미재생 문장을 표시한다(VideoCutter의 버림 표시와 같은 모양). 반복재생의 ↑↓·A/D 이동은 X 문장을 건너뛰고, 연속재생은 X 문장도 재생한다. 번호 클릭은 X 문장도 재생한다.

## 개발
- SwiftPM + SwiftUI(macOS 15+), Xcode 없이 Command Line Tools로 빌드한다. 미디어 분석은 Homebrew `ffmpeg`/`ffprobe` CLI를 호출하고, 재생은 AVPlayer로 한다.
- 빌드: `swift build` / 앱 번들: `scripts/build_app.sh` → `CutRepeater.app`
- 앱 아이콘: `swift scripts/make_icon.swift`로 `Resources/AppIcon.icns`(+미리보기 `AppIcon.png`)를 다시 그린다.
- 문장 분리 점검(GUI 없이): `.build/debug/CutRepeater --selftest <파일 | YouTube URL·ID> [--params 무음기준dB,최소쉼,최소문장,최대문장] [--no-srt] [--whisper]`
  - YouTube면 자막 출처, 단어 수, 앞부분 문장을 출력한다. `--whisper`는 YouTube 자막 대신 Whisper 받아쓰기를 쓴다(캐시가 있으면 캐시).
- YouTube 의존성: `yt-dlp`(+ JS 런타임 deno), faster-whisper가 설치된 python3. 앱이 Homebrew·conda·`~/.local/bin`과 PATH에서 찾는다. `CUTREPEATER_YTDLP`, `CUTREPEATER_PYTHON`으로 경로를 지정할 수 있다.
- YouTube 영상별 데이터(구분선 `project.cutrepeater.json`, 받은 자막 json3, `whisper.small.json`)는 `~/Library/Application Support/CutRepeater/YouTube/<영상 ID>/`에, 팟캐스트는 `…/Podcasts/<에피소드 ID>/`에 둔다(`MediaSource.dataDir`). 스트림 URL은 만료되므로 저장하지 않는다.
- googlevideo는 끝이 열린 요청을 재생 속도 정도로 느리게 보낸다. ffmpeg로 스트림을 읽을 때는 `-request_size`로 범위를 나눠 요청한다(`MediaService.httpInputArgs`).
- 파일을 연 채로 실행: `CUTREPEATER_OPEN=<파일 | YouTube·팟캐스트 URL> ./CutRepeater.app/Contents/MacOS/CutRepeater`
  - `CUTREPEATER_REPEAT=1`: 반복 모드로 연다
  - `CUTREPEATER_PLAY=<n>`: 로딩이 끝나면 n번째 문장을 재생한다
  - `CUTREPEATER_NAV=1,-1`: 그다음 1초 간격으로 ↓, ↑ 이동을 하고 도착한 문장 번호를 출력한다
  - `CUTREPEATER_DEBUG=1`: 반복 모드가 멈출 때 시각, 현재 문장이 바뀔 때 시각, 타임라인이 자동 스크롤할 때 대상 줄을 출력한다
  - `CUTREPEATER_REMOTE=1`: 아이폰 리모컨 서버를 켠다. `CUTREPEATER_REMOTE_PORT`로 포트를 바꿀 수 있다(실행 중인 앱과 함께 시험할 때). 확인: `curl -X POST "localhost:8765/cmd/next?t=$(defaults read local.cutrepeater remoteToken)"`(play / prev / next / replay / mode / subs / bookmark), 상태: `GET /state?t=…`
  - `CUTREPEATER_PLAYLIST_WINDOW=1`: 재생 목록 창을 함께 연다(화면 확인용)
  - `CUTREPEATER_ZOOM=3`: 타임라인 확대 단계(1~4)
  - `CUTREPEATER_SCROLLTEST=1`: 타임라인을 첫 줄부터 끝 줄까지 한 줄씩 스크롤하고 걸린 시간(ms/줄)을 출력한 뒤 종료한다(성능 측정)
- 파형 분석(`Envelope`)은 `~/Library/Caches/CutRepeater/Envelopes/`에 캐시한다([EnvelopeCache.swift](Sources/CutRepeater/EnvelopeCache.swift)). 키는 YouTube면 `yt-<영상 ID>`, 팟캐스트면 `pod-<에피소드 ID>`, 파일이면 경로·크기·수정 시각의 SHA-256이다. 1 GB를 넘으면 오래 안 쓴 것부터 지운다. 분석 방식(샘플레이트·hop·스케일)을 바꾸면 `EnvelopeCache.version`을 올린다. `CUTREPEATER_NO_ENVELOPE_CACHE=1`로 끄고, `--selftest <…> --cache-check`로 캐시와 새 분석이 같은지 확인한다. 파일 메뉴 "파형 캐시 지우기"로 비운다.
- 문장 분리 기본값은 `SplitParams`([SentenceSplitter.swift](Sources/CutRepeater/SentenceSplitter.swift))에 있다.
- 구분선은 미디어 옆 `<파일 이름>.cutrepeater.json`에 저장된다(YouTube는 위 영상 폴더, 위치는 `MediaSource.sidecarURL`, [SidecarStore.swift](Sources/CutRepeater/SidecarStore.swift)).
- 재생 목록·단축키 도움말 창은 시스템 알림 창(Split 확인 창 등)처럼 Liquid Glass 배경을 쓴다(`glassWindowBackground()`, [GlassWindow.swift](Sources/CutRepeater/GlassWindow.swift), macOS 26 미만은 `.regularMaterial`).
- macOS 27 SDK의 `@State`는 Xcode 전용 매크로라서 CLT에서 빌드되지 않는다. 대신 `@ViewState`(typealias)를 쓴다.
- 타임라인 행은 `LazyVStack`으로 그린다. `VStack`으로 그리면 썸네일이 도착할 때마다 모든 행이 다시 그려진다. 그러면 메인 스레드가 밀려 반복 모드 정지가 0.8초까지 늦어진 적이 있다.
- NSEvent 로컬 모니터에서는 그 이벤트 종류에 있는 속성만 읽는다. 예를 들어 휠 이벤트에서 `magnification`을 읽으면 NSInternalInconsistencyException이 나고, AppKit이 그 이벤트를 버려서 휠 스크롤이 통째로 동작하지 않는다.
- 타임라인 행을 그리는 코드는 행마다(스크롤 중 새 행이 생길 때마다) 실행된다. 그 안에서는 파일 전체를 훑는 계산을 하지 않는다. 예를 들어 잡음 수준 계산(전체 정렬)은 `Envelope`에 한 번만 해 두고, 문장 범위는 `ProjectModel.segments(in:_:)` 이진 탐색으로 구한다. 파형 min/max는 `Envelope.range`(블록 피라미드)로 읽는다.
