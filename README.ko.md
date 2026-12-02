# JH CUT Studio

Mac에서 영상과 자막을 편집하고 MP4로 출력할 수 있는 로컬 편집기입니다. 계정이나 구독 없이 사용합니다.

[English](README.md) · [简体中文](docs/START.zh-Hans.md) · [프로젝트 사이트](https://jhcut-studio.jonghyun04.chatgpt.site)

## 처음 다운로드하고 실행하기

**[Mac 시작 패키지 ZIP 다운로드](https://github.com/jonghyun0000/JHCutStudio/releases/download/mac-starter-0.8.0-build14/JHCutStudio-Mac-Starter.zip)** · [릴리스 안내와 SHA-256](https://github.com/jonghyun0000/JHCutStudio/releases/tag/mac-starter-0.8.0-build14)

Apple Silicon Mac에서 소스를 한 번 빌드해 실행하는 패키지입니다. 최신 언어 전환을 담은 빌드 14 소스, 편집 소재, 6초짜리 예제가 들어 있습니다. macOS SDK 26 이상을 포함한 Apple 개발 도구가 필요합니다. 앱을 응용 프로그램 폴더로 바로 끌어 넣는 서명·공증 설치판은 준비 중입니다.

1. ZIP을 **다운로드** 폴더에 받고 두 번 눌러 압축을 풉니다. 개발 도구를 처음 설치한다면 Spotlight에서 **터미널**을 열고 `xcode-select --install`을 입력한 뒤 설치를 마칩니다. 이미 설치한 도구의 SDK가 오래됐다면 Command Line Tools 또는 Xcode를 업데이트하세요.
2. 터미널에 아래 한 줄을 붙여 넣고 엔터를 누릅니다. 앱을 만드는 동안 터미널 창을 열어 두세요.

```bash
bash "$HOME/Downloads/JHCutStudio-Mac-Starter/Start.sh"
```

3. **Six Words** 예제가 열리면 **스페이스바**로 재생하고 **⌘E**로 새 이름의 MP4를 출력하세요. 단어 두 개를 지워 6초를 4초로 줄이는 방법은 [예제 편집 안내](Examples/WordEditing/README.md#단어-편집해-보기)에 있습니다. 예제에는 음성 모델이 필요 없습니다.

다음부터는 압축을 푼 폴더의 `Build/JH CUT Studio.app`을 Finder에서 바로 여세요. 편집한 예제는 `My Projects`에 있습니다. 다른 위치에 압축을 풀었다면 터미널에 `bash `를 입력하고 `Start.sh`를 창으로 끌어온 뒤 엔터를 누르세요.

**앱 언어 / App Language** 메뉴에서 한국어·English·简体中文를 고를 수 있습니다. 일부 고급 도구는 영어나 한국어로 표시됩니다. [설치 문제 해결](docs/INSTALL-0.7.md) · [출시 준비 현황](docs/RELEASE-READINESS.md) · [기여 안내](CONTRIBUTING.md)

## 54초 편집 데모

공개 세로 샘플을 빌드 11에서 재생하고, 한 프레임에 멈춘 뒤 제목을 추가합니다. 실행취소·재실행과 ⌘K에서 대본을 여는 장면을 담았습니다. [실제 앱 조작 영상 보기](docs/media/editing-walkthrough.mp4)

[6초 오프라인 샘플로 단어 편집을 체험하세요.](Examples/WordEditing/README.md#단어-편집해-보기)

## 실제 앱 화면

![생성 Vertical Story 샘플을 연 한국어 편집기](docs/images/editor-ko.jpg)

![Inspector에 한국어가 남아 있는 부분 영어 편집기](docs/images/editor-en-partial.jpg)

로컬 개발 앱0.7.0/빌드8의 실제 화면이며, 이후 자동 자막 영어 문구 65개 확장 전 캡처입니다. 영어는 부분 지원이고 고급 Inspector에는 한국어가 남아 있습니다. MIT 샘플의 생성 그래픽·수동 자막·테스트 화음이며 음성 인식 결과가 아닙니다. 정식 서명된 설치 파일이나 사용 녹화를 뜻하지 않습니다. [화면 출처와 원본 SHA](docs/images/README.md)를 확인하세요.

## 빌드와 실행

Apple Silicon과 최신 Apple 개발 도구가 필요합니다. 현재 문서화된 개발 환경은 CLT Swift 6.3.3, macOS SDK 26.5, Swift 5 언어 모드입니다. deployment target macOS 14는 모든 macOS 14 이상 환경의 지원 인수가 끝났다는 뜻이 아닙니다. 번들 Whisper runtime은 arm64입니다.

macOS 26 이상 SDK를 포함하는 Xcode 또는 Command Line Tools를 설치합니다. 터미널에서 소스를 내려받고 편집기를 실행하세요.

```bash
git clone https://github.com/jonghyun0000/JHCutStudio.git
cd JHCutStudio
bash Scripts/build.sh
bash Scripts/run.sh
```

**첫 MP4 출력.** 저장소에 포함된 이미지를 사용합니다. Whisper 모델은 선택 사항입니다.

1. 앱에서 **⌘I**를 눌러 방금 내려받은 폴더의 `Resources/Brand/JHCutStudio-logo-sRGB.png`를 선택합니다. 미디어 목록에서 해당 이미지를 두 번 클릭해 타임라인에 넣습니다.
2. **Space**로 미리 봅니다. **⇧⌘S**를 눌러 프로젝트를 `첫 편집.jhcut` 같은 이름으로 저장합니다.
3. 프로젝트 설정에서 **H.264 · 호환성**을 선택합니다. **⌘E**를 눌러 `첫 편집.mp4` 같은 새 이름으로 출력합니다. 완성된 파일을 QuickTime Player에서 열면 JH CUT Studio 로고가 보입니다.

로컬 서명한 앱은 `Build/JH CUT Studio.app`에 있습니다. 소스를 수정하면 다시 빌드한 뒤 실행하세요. 빌드는 `xcode-select` 또는 `DEVELOPER_DIR`로 선택한 개발 도구를 사용합니다. 이 빌드에서 다른 Xcode를 쓰려면 `JHCUT_DEVELOPER_DIR`에 해당 Xcode의 `Contents/Developer` 경로를, 특정 macOS SDK를 쓰려면 `JHCUT_SDK`에 설치된 SDK 경로를 지정하세요. [설치 안내](docs/INSTALL-0.7.md)

## 첫 편집

한영 [첫 편집 가이드](docs/QUICKSTART.md)를 따라 시작할 수 있습니다. [공개 사이트](https://jhcut-studio.jonghyun04.chatgpt.site)에는 실제 앱 스크린샷 3장과 소스·[샘플 3종](https://github.com/jonghyun0000/JHCutStudio/releases/tag/samples-0.7.0-v2) 링크가 있습니다. 샘플 전용 prerelease는 MIT 고지를 포함한 생성 그래픽·수동 자막·수학적 테스트 화음이며 앱 설치 파일이나 음성 인식 정확도 데모가 아닙니다. 앱 설치 버튼은 비활성 상태이고 첫 출력은 위의 소스 빌드 안내를 따라 할 수 있습니다.

1. 지원 영상을 가져와 타임라인에 배치합니다. 모델이 없어도 수동 편집·저장·출력이 됩니다.
2. Space로 재생/일시정지, Cmd+B로 분할, Cmd+Z로 실행취소, Cmd+S로 저장합니다.
3. 자동 자막이 필요하면 출처·용량·라이선스·SHA-256을 확인하고 Whisper 모델 설치에 동의합니다. 음성인식은 Mac에서 처리합니다.
4. 한국어·일본어·영어 인식 결과의 문구·시간·언어를 직접 검수합니다. 번역에는 macOS 26 이상과 Apple 번역 언어팩이 필요합니다.
5. 음악·효과음·제목을 추가하고 `.jhcut` 저장/재열기 후 새 출력 파일을 만듭니다.

## 현재 범위

멀티트랙/연결 편집, 다중 선택, 리플/분할/트림, Undo/Redo, 프록시, 원본 기반 출력, 문서 백업/복구, 자막·원문/번역 연결, 6종 전환/블렌드, 도형 마스크와 선택 색 크로마키가 구현돼 있습니다. 한국어/영어 앱 언어 전환은 부분 범위이며 고급 도구·상세 오류에 한국어가 남아 있습니다. 개별 기능의 구현은 전체 사용자 인수나 모든 조건의 성능 보증이 아닙니다.

빌드 11에서는 무음 후보를 미리 듣고 원하는 구간만 잘라낸 뒤 한 번에 되돌릴 수 있습니다. 단어 시간이 있는 대본에서 구절을 선택하면 해당 구간을 자르거나 길이를 조정할 수 있는 세로 쇼츠 후보를 만듭니다. 자동 리프레임·인물 배경 제거·색 스코프도 소스에 포함되어 있습니다.

소재는 효과음112개·음악21곡·이미지225개입니다. 음악 중12곡은 기록 길이가2~3분입니다. [전체 credits](Resources/Library/CREDITS.md)와 각 소재 license를 함께 확인하세요.

## 지원 형식과 데이터 보호

입력은 실제 검사에서 허용된 SDR H.264/HEVC/ProRes 영상, PNG/JPEG/HEIC, 디코딩 가능한 오디오입니다. 지원되는 HDR은 명시적 SDR 변환 사본을 사용하며 알 수 없는 색 정보를 임의로 SDR로 붙이지 않습니다. 출력은 SDR Rec.709 H.264/HEVC MP4 또는 ProRes 422 MOV입니다. 현행 오디오는 AAC이며 ProRes도 PCM 출력 모드가 아닙니다. 실제 인코더·프로필 지원과 미검증 환경은 구분합니다.

원본 미디어를 편집 결과로 덮어쓰지 않습니다. 프로젝트를 옮길 때는 원본 수집 기능을 사용하세요. 핵심 편집/음성인식은 영상·음성·자막을 클라우드 API로 업로드하지 않습니다. 모델과 명시적으로 실행한 소재 수집 스크립트는 다운로드를 수행합니다.

## 기여와 검사

소스에 연결된 통합 runner에는 유효한 Git HEAD가 있는 독립 체크아웃(예: 검토한 리비전의 clone)이 필요합니다. source-review ZIP은 `Scripts/build.sh`로 빌드할 수 있지만 Git 이력이 없으므로 통합 검사를 ZIP 안에서 바로 실행할 수 없습니다. 검증할 브랜치·커밋을 직접 선택하고, 상위의 무관한 저장소를 이 소스의 Git 식별자로 사용하지 마세요. GitHub에 소스가 있는 것과 정식 서명된 공개 다운로드의 인수 완료는 별개입니다.

[기여 안내](CONTRIBUTING.md#verify-the-affected-behavior)에 빠른 시작용 세 묶음과 [공개 CI](.github/workflows/public-generated.yml)의 전체 열한 묶음 명령이 있습니다. domain에는 Xcode XCTest가 필요합니다. 빌드 11의 [GitHub 검사](https://github.com/jonghyun0000/JHCutStudio/actions/runs/46813881149)에서 앱을 빌드하고 생성 자료 검사 472건을 통과했습니다. [최신 실행 목록](https://github.com/jonghyun0000/JHCutStudio/actions/workflows/public-generated.yml)에서 리비전별 결과를 확인하세요. 실제 촬영본·음성 모델·언어팩을 사용하는 로컬 검사에는 별도 입력이 필요합니다.

사람 정답이 없으므로 실제 음성 정확도 CER/WER와 번역 의미 품질은 점수화하지 않습니다. 자동 테스트 통과를 전체 완성도 점수로 환산하지 않습니다. [35개 요구와 고급 로드맵](docs/GOAL-REQUIREMENTS-2026-10-11.md), [중립 원본 명세](docs/ORIGINAL-PRODUCT-SPEC-2026-10-11.txt), [출시 준비 상태](docs/RELEASE-READINESS.md)를 유지합니다.

[MIT](LICENSE)와 [별도 고지](THIRD_PARTY_NOTICES.md), [기여 안내](CONTRIBUTING.md), [보안 제보](SECURITY.md)를 확인하세요. 소스 검토·빌드·게시·다른 Mac 설치 검증은 각각 별도 단계입니다. 실제 받은 리비전과 Release 상태를 확인하세요.
