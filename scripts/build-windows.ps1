param([switch]$WorkersOnly)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location (Split-Path -Parent $PSScriptRoot)
$destination = '.build/win-x64'
if (!$WorkersOnly) {
    dotnet run --project windows/Checks -c Release
    dotnet publish windows/App -c Release -p:Platform=x64 -r win-x64 --self-contained -o $destination
}
cargo test --manifest-path cloud/Cargo.toml --locked --release --target-dir cloud/target
cargo build --manifest-path cloud/Cargo.toml --locked --release --target-dir cloud/target
Copy-Item cloud/target/release/agent-cloud.exe $destination
if (!(Test-Path .build/whisper.cpp)) {
    git clone --depth 1 --branch v1.8.2 https://github.com/ggml-org/whisper.cpp .build/whisper.cpp
}
cmake -S speech -B .build/speech -A x64 -DGGML_NATIVE=OFF
cmake --build .build/speech --config Release --target agent-speech --parallel 4
Copy-Item .build/speech/Release/agent-speech.exe $destination
Copy-Item .build/whisper.cpp/LICENSE "$destination/whisper.cpp-LICENSE"
dotnet run --project windows/Checks -c Release -- --native-speech "$destination/agent-speech.exe" .build/whisper.cpp/models/for-tests-ggml-tiny.bin
if (!$WorkersOnly) {
    if (!(Test-Path .build/ggml-tiny.bin)) {
        Invoke-WebRequest -Uri 'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin' -OutFile .build/ggml-tiny.bin.part
        Move-Item .build/ggml-tiny.bin.part .build/ggml-tiny.bin
    }
    Copy-Item .build/ggml-tiny.bin $destination
    Write-Host "$destination/PersonalAgent.exe"
}
