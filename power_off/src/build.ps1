# 编译 Host ABI 动态模块 cubic_power.so，需要 PATH 中有 xtensa-esp32s3-elf-gcc.exe。
# 依赖仅来自本目录与 inc/（从 ESP-IDF v5.3.2 抽取的最小头文件集）。
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$build = Join-Path ([System.IO.Path]::GetTempPath()) 'power_off-module-build'
New-Item -ItemType Directory -Force $build | Out-Null

$gcc = (Get-Command xtensa-esp32s3-elf-gcc.exe -ErrorAction SilentlyContinue).Source
if (-not $gcc) {
  $tool = Join-Path $env:TEMP 'xtensa-esp32s3\xtensa-esp32s3-elf\bin'
  $candidate = Join-Path $tool 'xtensa-esp32s3-elf-gcc.exe'
  if (Test-Path $candidate) { $gcc = $candidate }
}
if (-not $gcc) { throw 'xtensa-esp32s3-elf-gcc.exe not found; install the ESP32-S3 toolchain or add it to PATH' }
$tool = Split-Path $gcc
$objcopy = Join-Path $tool 'xtensa-esp32s3-elf-objcopy.exe'
$readelf = Join-Path $tool 'xtensa-esp32s3-elf-readelf.exe'

$obj = Join-Path $build 'cubic_power.o'
$combined = Join-Path $build 'combined.o'
$out = Join-Path $build 'cubic_power.so'

Push-Location $build
try {
  & $gcc -c -std=gnu11 -O2 -mlongcalls -fPIC -fvisibility=hidden -ffunction-sections -fdata-sections `
    -fno-builtin -fno-tree-loop-distribute-patterns -fno-jump-tables -fno-tree-switch-conversion `
    -Wall -Wextra "-I$root" "-I$root/inc" "-I$root/inc/soc" `
    (Join-Path $root 'cubic_power.c') -o $obj
  if ($LASTEXITCODE) { throw 'Compile failed' }

  $libgcc = & $gcc -print-libgcc-file-name
  & $gcc -nostdlib -r $obj $libgcc -o $combined
  if ($LASTEXITCODE) { throw 'Partial link failed' }

  & $objcopy --keep-global-symbol=module_query_v1 --keep-global-symbol=module_create_v2 `
    --keep-global-symbol=module_luaopen_v1 --keep-global-symbol=module_destroy_v1 $combined
  if ($LASTEXITCODE) { throw 'Symbol visibility patch failed' }

  # loader 不重定位 .rodata，把这些段改名为 .data.*
  $ro = & $readelf -SW $combined | ForEach-Object {
    if ($_ -match '\]\s+(\.rodata\S*)\s+PROGBITS') { $matches[1] }
  }
  $rename = @()
  foreach ($section in $ro) {
    $rename += '--rename-section'
    $rename += "$section=.data$section,alloc,load,contents,data"
  }
  if ($rename.Count -gt 0) {
    & $objcopy @rename $combined
    if ($LASTEXITCODE) { throw 'Relocation section patch failed' }
  }

  & $gcc -shared -fPIC -nostdlib -nostartfiles '-Wl,-Bsymbolic' '-Wl,--gc-sections' '-Wl,-z,notext' $combined -o $out
  if ($LASTEXITCODE) { throw 'Shared link failed' }

  $undefined = & $readelf -Ws $out | Select-String 'GLOBAL\s+DEFAULT\s+UND'
  if ($undefined) { $undefined; throw 'Unresolved module symbols' }

  $target = Join-Path $root '..\package\modules\cubic_power.so'
  New-Item -ItemType Directory -Force (Split-Path $target) | Out-Null
  Copy-Item $out $target -Force
  Get-Item $out, $target | Select-Object FullName, Length
} finally {
  Pop-Location
}
