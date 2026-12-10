# Yabane Agent Instructions

* Read `GATEWAY_BEHAVIORS.md` before changing externally observable behavior. It is the authoritative end-to-end checklist; update it and its automated coverage in the same change, and report contradictory or stale entries instead of leaving drift.
* Preserve transparent proxying: do not infer capabilities from model names, normalize parameters without explicit configuration, choose an arbitrary fallback Provider, hide upstream failures, or expose caller/upstream credentials.
* Keep the four protocol surfaces independent: OpenAI Chat Completions, OpenAI Responses, Anthropic Messages, and native Gemini. Cross-protocol conversion must be explicit and independently tested; today the three OpenAI/Anthropic surfaces convert among themselves and to a Gemini upstream, while native Gemini callers are never converted.
* Preserve the configured resource hierarchy in the console and APIs: Provider-wide settings → Endpoint → upstream keys. A key belongs to one Endpoint; Endpoint overrides take precedence over applicable Provider defaults.
* Provider-facing model IDs remove only Yabane's first `provider/` segment. Preserve the remainder exactly, including native upstream namespaces such as `google/model-name`.
* Activity records routing metadata and usage only; never persist prompt or response content.
* Web assets are embedded with `include_str!` and `include_bytes!`; rebuild the binary before browser or E2E verification, otherwise tests may exercise stale UI resources.
* `tests/check.sh --quick` is an iteration gate, not full acceptance. The default gate runs all-feature workspace unit tests and process-level HTTP checks; `--full` adds browser and authentication E2E. Keep real HTTP bounds, credential isolation, recovery, cancellation and stream transparency coverage. Concurrency fixtures use explicit reached/release gates, never a sleep as proof that an operation is still in flight.
