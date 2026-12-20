<p align="center"><img src="Resources/AppIcon.png" width="128" alt="CutRepeater 아이콘"></p>

# CutRepeater

영상(.mp4)이나 음성(.mp3) 파일, YouTube 영상, Apple Podcasts 에피소드를 쉼(무음)과 자막 기준으로 문장 단위로 나누고, 한 문장씩 반복해 들으며 어학 학습하는 macOS 앱이다. YouTube 영상은 내려받지 않고 바로 재생하고, 팟캐스트 에피소드는 한 번 내려받아 보관한다.

## 요구 사항

- macOS 15 이상
- [Homebrew](https://brew.sh) `ffmpeg` (`ffprobe` 포함): `brew install ffmpeg`
- YouTube·팟캐스트: `yt-dlp`와 JS 런타임 `deno` (`brew install yt-dlp deno`)
- YouTube·팟캐스트 받아쓰기(선택): faster-whisper가 설치된 python3 (`pip install faster-whisper`). 앱이 conda·Homebrew·PATH에서 찾고, `CUTREPEATER_PYTHON`으로 지정할 수도 있다.
- 빌드: Xcode Command Line Tools (Xcode는 필요 없다)

## 빌드와 실행

```bash
./scripts/build_app.sh      # → CutRepeater.app
open CutRepeater.app
```

## 사용법

1. **Open** (⌘O): .mp4, .mp3 등을 연다. 창에 끌어다 놓아도 된다.
   - 음성을 분석해 쉼에서 문장 구분선(빨간 선)을 긋는다.
   - 영상이면 위에 화면이, 아래 타임라인에 스틸 사진과 파형이 나온다.
   - 음성이면 위에 현재 문장의 파형이 크게 나오고, 아래 타임라인에 파형이 나온다.
   - **링크** (⌘U): YouTube 영상 링크·ID나 Apple Podcasts 링크를 붙여넣어 연다. 브라우저의 링크를 창에 끌어다 놓아도 된다. 팟캐스트 프로그램 링크(에피소드가 없는 주소)를 넣으면 최근 에피소드 목록에서 고른다.
   - 파일 메뉴의 **최근 항목 열기**에 최근에 연 파일, YouTube 영상, 팟캐스트가 15개까지 나온다. 아무것도 열지 않은 첫 화면에도 나온다.
2. 구분선이 마음에 들지 않으면 고친다.
   - 메뉴 CutRepeater → **설정…**(⌘,)의 **문장 나누기** 슬라이더를 조정하면 다시 나뉜다(파일마다 구분선과 함께 저장).
   - 구분선을 드래그하거나 키보드로 직접 고칠 수도 있다.
   - 파형에서 회색 부분이 쉼으로 판정된 곳이다.
3. **재생 모드**를 고른다.
   - **연속 재생**: 구분선을 무시하고 계속 재생한다.
   - **반복 재생**: 구분선을 만나면 멈추고 그 문장의 처음으로 돌아간다. Space를 누를 때마다 같은 문장을 다시 듣는다. ↓ / D로 다음 문장으로 넘어가면 바로 재생된다.

**아이폰 리모컨**: 파일 메뉴 → 아이폰 리모컨…에서 켜고, 아이폰(같은 Wi-Fi)의 카메라로 QR을 찍어 Safari로 연다. 공유 → 홈 화면에 추가 하면 앱처럼 전체 화면으로 열린다.
- 화면 위 1/3: 연속/반복 재생 전환, 현재 문장 북마크(B) 버튼. 북마크된 문장이면 녹색이다.
- 화면 아래 2/3: 탭 = 재생/정지(Space), 두 번 탭 = 자막 켬/끔(V), 왼쪽으로 쓸기 = 이전 문장(A), 오른쪽으로 쓸기 = 다음 문장(D), 위로 쓸기 = 현재 문장 처음부터(S).
- Safari 주소창 없이 쓰려면 홈 화면에 추가한 아이콘으로 연다(iOS 26은 "웹 앱으로 열기"가 켜져 있어야 한다).
- 처음 켤 때 macOS가 들어오는 연결을 허용할지 물으면 허용한다. 켜져 있으면 상태 표시줄에 아이폰 아이콘이 보인다.

화면 언어는 시스템 설정을 따른다(한국어면 한국어, 아니면 영어). 아이폰 페이지는 아이폰의 언어를 따른다.

같은 폴더에 `<이름>.srt`(또는 `<파일 이름>.srt`) 자막이 있으면 함께 불러온다. 현재 문장의 자막이 영상 위(음성 파일이면 파형 아래)에 나오고, V 키로 보이거나 숨긴다. 왼쪽 아래 상태 표시에 자막 모드(켬 / 끔 / 없음)가 나오며, 눌러서 바꿀 수도 있다.
자막은 구분선을 따른다. 각 문장에는 그 문장 구간에 들어오는 단어가 나오므로, 구분선을 옮기거나 추가·삭제하면 자막도 함께 나뉘고 합쳐진다. 정지했거나 문장 처음의 쉼에 있어도 그 문장의 자막이 보인다. YouTube 자막·Whisper는 단어마다 시각이 있어 정확하게 나뉘고, .srt는 줄 안의 단어 위치를 글자 수로 추정한다.
왼쪽 패널 아래의 **문장 목록**에 모든 문장의 자막이 나온다. LangRepeater처럼 첫 단어와 끝 단어만 보이고 나머지는 글자 수만큼 `_`로 가려진다(문장 부호는 보인다). V로 자막을 켜면 현재 문장만 가림 없이 보인다. 현재 문장은 목록 가운데에 오고, 줄을 누르면 그 문장을 재생한다.
단축키 목록은 메뉴의 도움말 → 키보드 단축키(⇧⌘/)에 있다.

자막이 있으면 문장도 자막 단위로 나눈다("자막(.srt) 경계도 구분선으로", 기본 켬).
- 자막과 자막 사이에 구분선을 넣는다. 위치는 근처 ±0.5초 안의 쉼 가운데로 옮긴다. 쉼이 없으면 가장 조용한 지점에 놓는다.
- 자막 하나의 한가운데에 생긴 쉼 구분선은 뺀다. 단 "최대 문장"보다 긴 자막 안의 구분선은 남긴다.

### YouTube

- yt-dlp로 스트림 주소를 얻어 재생한다(HLS, 안 되면 H.264+AAC 스트림). 파형은 오디오 스트림을 읽어서, 타임라인 사진은 YouTube storyboard 이미지로 만든다. 디스크에 영상을 저장하지 않는다.
- 스트림 주소는 몇 시간 뒤 만료된다. 재생이 실패하면 주소를 다시 받아 같은 위치에서 이어서 재생한다.
- 자막: 말하는 언어의 수동 자막을, 없으면 자동 자막을 받아 **문장 단위로 다시 나눈다**. 마침표·물음표 등에서 끊고, "최대 문장"보다 긴 문장은 쉼표나 쉼에서 나누고, "최소 문장"보다 짧은 조각은 이웃 문장과 합친다. 이 문장 경계로 구분선을 만든다.
- 자막이 없거나 자동 자막에 문장 부호가 거의 없으면 faster-whisper(small)가 백그라운드에서 받아쓴다. 받아쓰는 동안에도 학습할 수 있고, 끝나면 자막과 구분선을 새로 만든다(손으로 고친 구분선이 있으면 Split을 눌러야 한다). 왼쪽 패널의 "Whisper로 받아쓰기"로 직접 실행할 수도 있다. 6분 영상에 1~2분쯤 걸린다.
- 이미 Whisper 자막이면 "Whisper로 다시 받아쓰기"(확인 후)로 받아 둔 결과 대신 새로 받아쓴다. 받아쓰는 중 **취소**를 누르면 지금 자막이 그대로 남는다. Split(⌘K)은 Whisper를 다시 돌리지 않고 지금 자막으로 다시 나눈다.
- 구분선·설정·위치, 받은 자막, 받아쓰기 결과는 `~/Library/Application Support/CutRepeater/YouTube/<영상 ID>/`에 저장된다.
- 열리지 않으면 `yt-dlp -U`(또는 `brew upgrade yt-dlp`)로 yt-dlp를 업데이트한다.

### 팟캐스트 (Apple Podcasts)

- 에피소드 링크(`podcasts.apple.com/…/id<프로그램>?i=<에피소드>`)를 열면 yt-dlp로 오디오 주소를 얻어 **한 번 내려받는다**. 팟캐스트 서버는 요청마다 광고를 다르게 끼워 넣어 길이가 달라지므로, 스트리밍하면 재생·파형·받아쓰기·저장한 구분선이 서로 어긋난다.
- 프로그램 링크(`…/id<프로그램>`)는 iTunes 검색 API로 최근 에피소드 200개를 보여 준다.
- 자막이 없으므로 처음 열 때 faster-whisper(small)가 자동으로 받아쓴다. 그동안은 쉼으로 나눈 문장으로 학습할 수 있다.
- 오디오(`audio.<확장자>`), 에피소드 정보, 구분선·설정·위치, 받아쓰기 결과는 `~/Library/Application Support/CutRepeater/Podcasts/<에피소드 ID>/`에 저장된다. 다 들은 에피소드는 이 폴더를 지우면 된다.

**미재생 표시(X)**: 이미 아는 문장 등을 X로 표시해 둔다.
- 반복 재생에서 ↑/↓, A/D로 이동할 때 X 문장을 건너뛴다.
- 연속 재생에서는 X 문장도 그대로 재생한다.
- 번호를 클릭하면 X 문장이라도 그 문장을 재생한다.
- 구분선을 추가하면 나뉜 두 문장이 표시를 그대로 물려받는다. 구분선을 지워 두 문장을 합치면 둘 다 X일 때만 X로 남는다. 다시 나누면 새 문장의 가운데가 X 문장 안에 있을 때 X를 유지한다.

구분선, 설정, 재생 모드, 마지막 재생 위치, X 표시는 미디어 옆의 `<파일 이름>.cutrepeater.json`에 자동 저장된다. 다음에 같은 파일을 열면 이 파일에서 그대로 불러오고, 마지막 위치부터 이어서 볼 수 있다. 앱을 실행하면 마지막으로 학습한 파일이나 YouTube 영상을 자동으로 연다(파일이 옮겨졌거나 지워졌으면 빈 화면으로 시작).

### 재생 목록

여러 파일·YouTube 영상·팟캐스트를 차례로 학습할 때 쓴다. 메뉴 재생 목록 → 재생 목록 보기(⇧⌘L)로 창을 연다.
- 이름 붙인 목록을 여러 개 만들 수 있다(⋯ 메뉴: 새 목록, 이름 바꾸기, 삭제). 위의 선택 상자에서 고른 목록이 쓰인다.
- 추가: "현재 항목 추가"(⌘D), 또는 파일이나 YouTube·팟캐스트 에피소드 링크를 창에 끌어다 놓는다. 링크의 제목은 처음 열 때 채워진다.
- 두 번 클릭(또는 Return)으로 열고, 끌어서 순서를 바꾸고, Delete로 뺀다. 지금 연 항목은 스피커 아이콘으로 표시된다.
- **연속 재생**: 항목이 끝나면 다음 항목을 열어 처음부터 재생한다.
- **반복 재생**: 마지막 문장에서 다음 문장(↓·D·J) 키를 누르면 다음 항목의 첫 문장을, 첫 문장에서 이전 문장(↑·A·K) 키를 누르면 이전 항목의 마지막 문장을 재생한다. 아이폰 리모컨의 쓸기도 같다.
- 목록에서 연 항목은 지금 쓰는 재생 모드를 그대로 이어 간다(항목마다 저장된 모드 대신).
- ⌘] / ⌘[로 다음 / 이전 항목을 바로 연다.

### 단축키

| 분류 | 키 | 동작 |
|---|---|---|
| 파일 | ⌘O / ⌘U / ⌘K | 열기 / 링크(YouTube·팟캐스트) 열기 / 문장 다시 나누기 |
| 재생 목록 | ⇧⌘L / ⌘D / ⌘] / ⌘[ | 재생 목록 창 / 현재 항목 추가 / 다음 항목 / 이전 항목 |
| 재생 | Space | 재생 / 정지 |
| | M, 1 / 2 | 연속 ↔ 반복 전환, 연속 / 반복 |
| | 0 | 처음으로 가서 재생 |
| | S | 현재 문장 처음부터 재생 |
| | ↑ / ↓, A / D, K / J | 이전 / 다음 문장으로 가서 재생 |
| | 번호 클릭 | 그 문장으로 가서 재생 |
| | V | 자막 보기 / 숨기기 |
| | X | 현재 문장 미재생 표시 / 해제 |
| | B | 현재 문장 북마크 / 해제 (녹색으로 표시) |
| | Tab / ⇧Tab | 다음 / 이전 북마크 문장 재생 (끝에서 처음으로 돌아감) |
| 커서 | 드래그 | 커서 이동 |
| | ← / → | 미세 이동 (영상 1프레임, 음성 0.01초) |
| | ⌘ + ← / → | 1초 이동 |
| 타임라인 | ⌘ + 휠, 핀치 (타임라인 위) | 확대 / 축소 (1× ~ 4×, 휠 한 칸에 한 단계) |
| | ⇧ + + / − | 확대 / 축소 (한 단계씩) |
| | 🔍− / 🔍+ (오른쪽 아래) | 축소 / 확대 |
| | T | 타임라인 보이기 / 숨기기 |
| | ⇧ + ← / → | 이전 / 다음 구분선으로 가서 선택하고 정지 (선택한 동안 구분선 앞뒤 자막을 두 줄로 보여 줌) |
| 구분선 | 클릭(선) | 구분선 선택 |
| | 드래그(선) | 구분선 이동 (선 위에 마우스를 올리면 ↔ 커서) |
| | ⌥ + ← / → | 선택한 구분선 미세 이동 |
| | C / 더블클릭 | 커서 위치 / 클릭한 위치에 구분선 추가 |
| | ⌘ + Delete | 선택한 구분선 삭제 |
| | 우클릭(선) | 구분선 삭제 메뉴 |
| | 우클릭 | 재생 위치 이후 구분선 모두 삭제 (확인 후, 음악 영상을 노래 단위로 나눌 때) |

## 동작 방식

- ffmpeg로 오디오를 8 kHz 모노로 디코드하고, 10 ms마다 RMS 레벨(dB)과 최대 진폭을 잰다.
- 잡음 수준은 레벨의 하위 10퍼센타일로 정한다. 잡음 수준 + "무음 기준"(dB)보다 조용한 구간을 쉼으로 본다.
- 쉼에 구분선을 놓는 규칙:
  - "최소 쉼"보다 긴 쉼은 그 가운데에 구분선을 놓는다.
  - "최소 문장"보다 짧은 문장은 이웃 문장과 합친다. 이때 두 경계 가운데 쉼이 더 짧은 쪽을 없앤다.
  - "최대 문장"보다 긴 문장은 그 안에서 가장 긴 쉼(0.12초 이상)을 찾아 한 번 더 나눈다.
- 파형은 8 kHz 샘플로 그린다. 한 픽셀에 샘플이 여럿이면 그 최솟값~최댓값을 막대로, 확대해서 샘플이 픽셀보다 드물면 샘플을 잇는 선으로 그린다.
- 파형 분석 결과는 `~/Library/Caches/CutRepeater/Envelopes/`에 캐시해 두고, 같은 파일, YouTube 영상, 팟캐스트를 다시 열 때 그대로 쓴다(1 GB를 넘으면 오래된 것부터 지운다). 파일 메뉴의 "파형 캐시 지우기"로 비울 수 있다.
- 재생은 AVPlayer로 한다. 반복 모드에서는 다음 구분선에 boundary time observer를 걸어 정확한 시점에 멈춘다.

## 개발

```bash
swift build
.build/debug/CutRepeater --selftest <파일>                    # GUI 없이 문장 분리 결과 출력
.build/debug/CutRepeater --selftest <파일> --params 12,0.35,1.5,12   # 무음 기준,최소 쉼,최소 문장,최대 문장
.build/debug/CutRepeater --selftest <파일> --no-srt                   # 옆의 .srt를 쓰지 않고
.build/debug/CutRepeater --selftest <YouTube URL·ID>               # 자막 출처, 문장, 구분선 출력
.build/debug/CutRepeater --selftest <YouTube URL·ID> --whisper     # Whisper 받아쓰기로
.build/debug/CutRepeater --selftest <Apple Podcasts 에피소드 링크> [--whisper]
CUTREPEATER_OPEN=<파일 | YouTube·팟캐스트 URL> ./CutRepeater.app/Contents/MacOS/CutRepeater
swift scripts/make_icon.swift                                  # 앱 아이콘 다시 그리기
```

| 파일 | 내용 |
|---|---|
| `Sources/CutRepeater/MediaService.swift` | probe, 오디오 envelope, 영상 스틸 추출 |
| `Sources/CutRepeater/SentenceSplitter.swift` | 쉼 감지, 문장 경계 계산 |
| `Sources/CutRepeater/ProjectModel.swift` | 앱 상태, 구분선 편집, 문장 이동 |
| `Sources/CutRepeater/PlaybackController.swift` | AVPlayer 재생, seek, 반복 모드 |
| `Sources/CutRepeater/SidecarStore.swift` | `.cutrepeater.json` 읽기/쓰기 |
| `Sources/CutRepeater/TimelineView.swift` | 멀티라인 타임라인, 구분선·커서 편집 |
| `Sources/CutRepeater/WaveformStrip.swift` | 파형 그리기 |
| `Sources/CutRepeater/Subtitles.swift` | .srt 읽기, 재생 위치의 자막 찾기 |
| `Sources/CutRepeater/MediaSource.swift` | 파일 / YouTube / 팟캐스트 소스, 저장 위치 |
| `Sources/CutRepeater/YouTubeService.swift` | yt-dlp 해석, 재생 아이템, storyboard, 자막 받기 |
| `Sources/CutRepeater/PodcastService.swift` | 팟캐스트 에피소드 해석·내려받기, 에피소드 목록 |
| `Sources/CutRepeater/SentenceSegmenter.swift` | 자막 단어를 문장 단위로 다시 묶기 |
| `Sources/CutRepeater/WhisperService.swift` | faster-whisper 백그라운드 받아쓰기 |
| `Sources/CutRepeater/RecentStore.swift` | 최근 항목 |
| `Sources/CutRepeater/ContentView.swift` | 창 레이아웃, 왼쪽 패널, 키보드 처리 |
| `Sources/CutRepeater/RemoteServer.swift`, `RemotePage.swift`, `RemoteView.swift` | 아이폰 리모컨 서버, 페이지, 설정 시트 |
| `Sources/CutRepeater/FFmpeg.swift` | ffmpeg/ffprobe 실행 래퍼 |

개발 시 주의할 점은 [CLAUDE.md](CLAUDE.md)의 "개발" 항목에 정리되어 있다.
