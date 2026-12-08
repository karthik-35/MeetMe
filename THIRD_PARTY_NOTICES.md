# Third-party ownership

MeetMe's Swift application integrates Apple frameworks and whisper.cpp; it does not implement Whisper or ggml.

- **whisper.cpp v1.8.2**, revision `4979e04f5dcaccb36057e059bbaed8a2f5288315`: https://github.com/ggml-org/whisper.cpp/tree/4979e04f5dcaccb36057e059bbaed8a2f5288315
- **ggml**: the source bundled in that exact whisper.cpp revision; not a separate latest dependency. The upstream distribution uses the license below.
- **Apple frameworks**: SwiftUI, Observation, ScreenCaptureKit, AVFoundation, CoreMedia, CoreGraphics, UserNotifications, Accelerate and Foundation, supplied by the macOS SDK under Apple's terms.
- **Whisper model weights**: downloaded separately from https://huggingface.co/ggerganov/whisper.cpp; the model card identifies the model license as MIT. No weights are bundled here.
- **ntfy.sh**: optional external notification service; no ntfy implementation is vendored.

Dependency source, generated headers and static libraries remain local and ignored. Preserve upstream notices if redistributing them. The compiled ggml CPU source also carries a per-file MIT attribution: Copyright (c) 2023 Jeffrey Quesnelle and Bowen Peng (`ggml/src/ggml-cpu/ops.cpp`). Other optional upstream backends retain their own notices; they are not enabled by this setup script. No license has been selected here for the original MeetMe application code; the following notice applies to the upstream dependency only.

## whisper.cpp upstream LICENSE (verbatim)

MIT License

Copyright (c) 2023-2024 The ggml authors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
