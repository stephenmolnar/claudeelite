# Brand assets

Official single-path brand marks used for model logos in the UI.

These SVGs are the **source of truth**. The path data is compiled into
`Sources/ModelBrandLogos.swift` (generated, not hand-written) and rendered
natively via SwiftUI `Path` — the app does not read these files at runtime,
so they are here for reference and for regenerating.

| File | Used for | Brand colour |
|---|---|---|
| qwen.svg | Qwen 2.5 / 3 / Coder (MLX + DashScope) | `#615CED` |
| meta.svg | Llama (all sizes) | `#0467DF` |
| mistralai.svg | Mistral / Mixtral | `#FA520F` |
| deepseek.svg | DeepSeek (incl. R1 distills) | `#4D6BFE` |
| googlegemini.svg | Gemma / Gemini | `#8E75B2` |
| huggingface.svg | SmolLM + generic MLX fallback | `#FFD21E` |
| ollama.svg | Local Ollama models | adaptive (black) |
| anthropic.svg | Claude | `#D97757` |
| x.svg | xAI / Grok | adaptive (black) |
| openrouter.svg | OpenRouter-routed models | `#6467F2` |
| zai.svg | GLM / Zhipu / z.ai (MLX + Cerebras-hosted) | `#2E8BF0` |
| microsoft.svg | Phi (Microsoft Research) | adaptive (black) |
| google.svg, googlecloud.svg, alibabacloud.svg | spares, currently unused | — |

No official mark available (falls back to an SF Symbol): **Cerebras**, **OpenAI**.

## Regenerating

`ModelBrandLogos.swift` is produced by a generator that reads these SVGs and
emits the path data plus the renderer. Two things it must keep doing:

1. **Parse minified paths.** `.5.5` is *two* numbers and arc flags are single
   characters (`01.5` = flag 0, flag 1, `.5`). A greedy number scanner returns
   `nil` on `.5.5` and silently aborts the whole path — this is what made every
   logo render blank. `parseBrandPath` handles it; `ClaudeLogo`'s older
   `parseSVGPath` does not.
2. **Auto-fit by bounding box**, not by an assumed 24x24 viewBox.
