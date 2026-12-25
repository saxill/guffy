# Other people's work in Guffy

**llama.cpp** runs the models. `scripts/get-engine.sh` puts the server and its libraries from the official release b13171 into the app, unchanged apart from the code signature. MIT license, Copyright (c) 2023-2026 The ggml authors. Its license file is in the app beside the engine. Source: https://github.com/ggml-org/llama.cpp

Two tables in `Sources/GuffyCore` are copied from the same project: the tensor types in `TensorTypes.swift` and the list of model kinds in `KnownModels.swift`.

The demo shows **SmolLM2-135M-Instruct** by Hugging Face, Apache 2.0 license. The model isn't part of this repository.
