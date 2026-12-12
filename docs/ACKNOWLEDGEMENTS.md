# Acknowledgements

Kodama's own code is MIT-licensed (`LICENSE`). It is built on the models and tools below. Thank you to their
authors. The app shows the same credits under About Kodama → Acknowledgements.

## Kodama never bundles model weights

No model weights are in this repository, in `Kodama.app` / the Windows installer, or in a job zip. Each one is
downloaded at runtime, from its publisher, straight onto the machine that uses it:

| Where | What is downloaded, and when |
|---|---|
| The user's GPU (Colab, Kaggle, or "This computer") | `engine/colab/setup_runtime.sh` (or `core/local_gpu.py` after the user agrees): the IndexTTS2 code and weights and the sub-models IndexTTS2 loads, the BS-RoFormer separation model, Whisper turbo, the WeSpeaker model. |
| The user's Mac / PC, on first use | Whisper large-v3-turbo (mlx-whisper or faster-whisper, from Hugging Face), Silero VAD and the WeSpeaker model (to `~/.cache/kodama/models`), ffmpeg (pinned and checksum-checked, during the app's first-run setup). |

What *is* bundled in the macOS app: Flutter, the Dart packages, and media_kit's libmpv + FFmpeg libraries for the
player. Checked in the built app: libmpv is configured `-Dgpl=false` and its FFmpeg libraries report "LGPL
version 3 or later". The release app also bundles `uv` and the engine's Python source, but not Python packages:
those are installed during first-run setup.

## Models

| Model | Used for | Licence | Link |
|---|---|---|---|
| IndexTTS2 (bilibili Index team) | The English voices, in each character's voice and emotion (GPU) | **bilibili Model Use License Agreement** (covers the code and the weights) ⚠️ | [github.com/index-tts/index-tts](https://github.com/index-tts/index-tts), [IndexTeam/IndexTTS-2](https://huggingface.co/IndexTeam/IndexTTS-2) |
| w2v-BERT 2.0 (Meta), loaded by IndexTTS2 | Speech features | MIT | [facebook/w2v-bert-2.0](https://huggingface.co/facebook/w2v-bert-2.0) |
| MaskGCT semantic codec (Amphion), loaded by IndexTTS2 | Speech tokens | **CC BY-NC 4.0** ⚠️ | [amphion/MaskGCT](https://huggingface.co/amphion/MaskGCT) |
| CAM++ speaker model (FunASR), loaded by IndexTTS2 | Speaker features | Apache-2.0 | [funasr/campplus](https://huggingface.co/funasr/campplus) |
| BigVGAN v2 (NVIDIA), loaded by IndexTTS2 | Vocoder | MIT | [nvidia/bigvgan_v2_22khz_80band_256x](https://huggingface.co/nvidia/bigvgan_v2_22khz_80band_256x) |
| Whisper large-v3-turbo (OpenAI) | Checks the English speech (GPU); listens to videos without subtitles | MIT (code and weights) | [github.com/openai/whisper](https://github.com/openai/whisper) |
| mlx-community/whisper-large-v3-turbo | Whisper on Apple silicon (MLX conversion) | not stated on the card; converted from OpenAI's MIT weights | [huggingface.co/mlx-community/whisper-large-v3-turbo](https://huggingface.co/mlx-community/whisper-large-v3-turbo) |
| faster-whisper large-v3-turbo (CTranslate2 conversion) | Whisper on Intel Macs and Windows | not verified (the model page needs a sign-in); converted from OpenAI's MIT weights | [github.com/SYSTRAN/faster-whisper](https://github.com/SYSTRAN/faster-whisper) |
| BS-RoFormer `model_bs_roformer_ep_317_sdr_12.9755` (viperx, via UVR) | Separates voices from music and effects (GPU) | **no licence stated** ⚠️ | [github.com/TRvlvr/model_repo](https://github.com/TRvlvr/model_repo) |
| WeSpeaker ResNet34-LM (VoxCeleb) | Tells the characters' voices apart | CC BY 4.0 (weights), Apache-2.0 (code) | [Wespeaker/wespeaker-voxceleb-resnet34-LM](https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM) |
| Silero VAD | Finds where speech starts and ends | MIT | [github.com/snakers4/silero-vad](https://github.com/snakers4/silero-vad) |

## Tools and libraries

| Tool | Used for | Licence | Link |
|---|---|---|---|
| FFmpeg / ffprobe (static builds: macOS from [ffmpeg-static](https://github.com/eugeneware/ffmpeg-static) b6.1.1 on GitHub, else Martin Riedl's 9.1; Windows Gyan Doshi's 8.0 on GitHub, else ffmpeg-static; an ffmpeg already on the computer, e.g. Homebrew's, is used instead when it works) | Reads and writes videos; downloaded during setup (pinned, SHA-256-checked), run as a separate program | GPL-3.0 (GPL builds, e.g. `--enable-gpl --enable-version3`) | [ffmpeg.org](https://ffmpeg.org), [eugeneware/ffmpeg-static](https://github.com/eugeneware/ffmpeg-static), [ffmpeg.martin-riedl.de](https://ffmpeg.martin-riedl.de), [gyan.dev/ffmpeg](https://www.gyan.dev/ffmpeg/builds/) |
| mpv (libmpv) + FFmpeg libraries, bundled by media_kit | The player in the app | LGPL-2.1+ (libmpv, `-Dgpl=false`) / LGPL-3.0+ (FFmpeg libraries) | [mpv.io](https://mpv.io), [media-kit/libmpv-darwin-build](https://github.com/media-kit/libmpv-darwin-build) |
| media_kit | Player bindings | MIT | [github.com/media-kit/media-kit](https://github.com/media-kit/media-kit) |
| python-audio-separator | Runs the separation model | MIT | [github.com/nomadkaraoke/python-audio-separator](https://github.com/nomadkaraoke/python-audio-separator) |
| mlx-whisper (Apple MLX) | Whisper on Apple silicon | MIT | [github.com/ml-explore/mlx-examples](https://github.com/ml-explore/mlx-examples) |
| faster-whisper (SYSTRAN) | Whisper on the CPU | MIT | [github.com/SYSTRAN/faster-whisper](https://github.com/SYSTRAN/faster-whisper) |
| ONNX Runtime | Runs Silero VAD and WeSpeaker | MIT | [onnxruntime.ai](https://onnxruntime.ai) |
| PyTorch (GPU only, never on the Mac) | Runs IndexTTS2, Whisper, the separator | BSD-3-Clause | [pytorch.org](https://pytorch.org) |
| Python, uv | Run the engine (installed during setup) | PSF License; MIT or Apache-2.0 | [python.org](https://www.python.org), [github.com/astral-sh/uv](https://github.com/astral-sh/uv) |
| aiohttp, numpy, soundfile, pysubs2, python-dotenv, google-genai, huggingface_hub | Engine libraries | Apache-2.0, BSD-3-Clause, BSD-3-Clause, MIT, BSD-3-Clause, Apache-2.0, Apache-2.0 | [pypi.org](https://pypi.org) |
| Google Colab CLI (`google-colab-cli`) | Runs dubs on the user's Colab | Apache-2.0 (use is under Colab's terms) | [pypi.org/project/google-colab-cli](https://pypi.org/project/google-colab-cli/) |
| Kaggle CLI | Runs dubs on the user's Kaggle | Apache-2.0 | [github.com/Kaggle/kaggle-api](https://github.com/Kaggle/kaggle-api) |
| Flutter, Dart | The app | BSD-3-Clause | [flutter.dev](https://flutter.dev) |
| macos_ui, Riverpod, go_router, dio, flutter_secure_storage, shared_preferences, file_selector | App libraries | MIT, MIT, BSD-3-Clause, MIT, BSD-3-Clause, BSD-3-Clause, BSD-3-Clause | [pub.dev](https://pub.dev) |
| Language-model services (Google Gemini, Groq, OpenAI, Anthropic, OpenRouter, any OpenAI-compatible server) | Translation and line adaptation, with the user's own key | their terms of service | — |

## Licence flags ⚠️

These matter only for how a *user* may use the dubs and the models. Kodama redistributes none of them, so
Kodama's MIT licence is not affected. Each user downloads them, on their own account, under these terms.

1. **IndexTTS2: bilibili Model Use License Agreement.**
   - A separate licence from bilibili is needed above 100 million monthly active users or RMB 1 billion annual
     revenue.
   - Its output may not be used to improve other AI models, except non-commercial ones.
   - A distributed derivative must carry its disclaimer, and high-risk uses are not allowed.
   - It is governed by PRC law. Commercial use is handled through indexspeech@bilibili.com.
2. **MaskGCT semantic codec (CC BY-NC 4.0).** IndexTTS2 loads this file for every voice, so in practice the
   voice pipeline is for **non-commercial use** unless the user gets other terms from its authors.
3. **BS-RoFormer separation model: no licence stated** by its author (UVR's model repository). There is no
   explicit grant. Kodama only downloads it from its public source on the user's GPU.
4. **FFmpeg builds downloaded during setup are GPL-3.0.** Kodama runs them as a separate program and does not
   link them, which is fine for an MIT app. If a future build ever bundled them, it would have to ship their
   source offer.
5. **The bundled player libraries (libmpv, FFmpeg libs) are LGPL.** They are dynamically linked frameworks inside
   the app. This is allowed; keep them as separate, replaceable frameworks and keep this notice.
6. **Not verified:** the licence of the two Whisper conversions (the MLX one and the CTranslate2 one). Both are
   conversions of OpenAI's MIT weights.

What this means for Kodama: personal and non-commercial use of the dubs is fine. Anyone who wants to sell dubs or
offer Kodama as a paid service needs other terms for IndexTTS2 and MaskGCT first.
