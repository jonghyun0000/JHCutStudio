# 옮긴 원본 다시 연결하기 · Reconnect a moved source

## 한국어

이 연습은 샘플의 두 번째 그림을 다른 폴더로 옮긴 뒤 원래 타임라인을 복구합니다. JH CUT Studio 개발 빌드와 [Vertical Story가 들어 있는 샘플 ZIP](https://github.com/jonghyun0000/JHCutStudio/releases/tag/samples-0.7.0-v2)을 준비하세요. [빌드와 첫 출력](../README.ko.md#빌드와-실행)

1. ZIP 전체를 풀고 `JHCutStudio-Samples` 폴더를 통째로 복사해 `Practice`라고 이름을 붙입니다. 연습에는 이 사본만 씁니다. 동봉된 `LICENSE`와 `ASSET-NOTICE.md`도 보관하세요.
2. **⌘O**로 `Practice/01-vertical-story/Project.jhcut`을 열고 **⌘E**로 새 파일 `Baseline.mp4`를 H.264로 출력합니다. 출력을 마친 뒤 앱을 종료합니다.
3. Finder에서 `01-vertical-story` 안에 `Relocated` 폴더를 만듭니다. `Media`에 있는 **이름이 `87536a4e`로 시작하는 PNG**를 그곳으로 옮깁니다. Finder에 보이는 긴 이름은 그대로 둡니다. 앱에 표시되는 소재 이름은 `art-2.png`입니다.
4. 같은 `Project.jhcut`을 다시 엽니다. 오른쪽 속성에서 **프로젝트 → 미디어 연결**을 엽니다. 해당 그림에 **미디어 누락**이 표시됩니다. **폴더에서 누락 원본 찾기…**를 눌러 `Relocated`를 선택합니다. 파일명과 내용이 일치하면 누락 표시가 사라집니다. 직접 파일을 고르려면 그림 옆 **재연결**을 누릅니다.
5. **⇧⌘S**로 같은 프로젝트 폴더에 `Relinked.jhcut`을 저장합니다. 이 새 문서를 닫고 다시 열어 네 소재가 모두 연결됐는지 확인합니다. **⌘E**로 `Recovered.mp4`를 출력합니다. 두 영상의 **1초, 7초, 13초**에서 그림과 자막을 비교하고 테스트 화음을 들어 보세요.

## English

Use a disposable copy of the [starter projects](https://github.com/jonghyun0000/JHCutStudio/releases/tag/samples-0.7.0-v2) with the [development build](../README.md#build-and-run). The exercise uses generated graphics, manually written captions and a test chord. It runs without a speech model or an account.

1. Extract the complete ZIP. Duplicate the whole `JHCutStudio-Samples` directory as `Practice`, including its MIT license and asset notice. Use this copy for the rest of the exercise.
2. Open `Practice/01-vertical-story/Project.jhcut` with **⌘O**. Export `Baseline.mp4` with **⌘E** and H.264. Quit once the export finishes.
3. In Finder, create a `Relocated` folder beside `Media`. Move the PNG whose filename begins with **`87536a4e`** from `Media` to `Relocated`. Keep the filename as it is. Inside the editor this image is called `art-2.png`.
4. Reopen the same project and choose **Project (프로젝트)** in the right inspector. Under **미디어 연결**, the image should show **미디어 누락** (missing media). Click **폴더에서 누락 원본 찾기…** and choose `Relocated`. Folder search matches the original name and content. The per-asset **재연결** button lets you select a specific file.
5. Use **⇧⌘S** to save `Relinked.jhcut` beside the original project. Close and reopen this new document, check that all four assets resolve, then export `Recovered.mp4`. Compare the picture and captions at **1, 7 and 13 seconds** in the two movies and listen for the chord.

## Verification

On an Apple M4 running macOS 27.3, the build 11 [source revision](https://github.com/jonghyun0000/JHCutStudio/tree/8b46e8124b333f8531666a98089a90e26ea09061) loaded the public sample, detected just the moved image, matched its original ID and SHA-256, saved a new document and reopened all four sources with the same timeline. Both renders produced 14 seconds of H.264 at 1080×1920, 420 frames, and 48 kHz AAC. The decoded pictures reduced to 160×284 matched exactly at the three stated times. Decoded PCM matched over the full clip. All 45 files in the original extraction matched the ZIP.

This check exercised the production document, relinking and export code. The Finder and native file-picker steps are instructions for reproducing it. A signed, notarized installer and installation on a second Mac remain pending. [Release status](RELEASE-READINESS.md)
