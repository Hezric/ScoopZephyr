<div align="center">
    <h1>🎐 Zephyr</h1>
    <p>Lightweight, refined tools for seamless workflows.</p>
    <p>
        <a href="https://github.com/Hezric/ScoopZephyr/actions/workflows/ci.yml"><img src="https://github.com/Hezric/ScoopZephyr/actions/workflows/ci.yml/badge.svg?branch=main" alt="Bucket tests and policy"></a>
        <a href="https://github.com/Hezric/ScoopZephyr/actions/workflows/excavator.yml"><img src="https://github.com/Hezric/ScoopZephyr/actions/workflows/excavator.yml/badge.svg?branch=main" alt="Automatic manifest updates"></a>
        <a href="https://github.com/Hezric/ScoopZephyr/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT"></a>
    </p>
    <p>English · <a href="README.zh-CN.md">中文</a></p>
</div>

A small [Scoop](https://scoop.sh) bucket for Windows, gathering useful tools that leave room for the work you care about.

## Install

Add the bucket in PowerShell, then choose an app:

```pwsh
scoop bucket add zephyr https://github.com/Hezric/ScoopZephyr
scoop install zephyr/<app_name>
```

## Use with an agent

Let your coding agent open the window:

```text
Add the ScoopZephyr bucket on this Windows machine:
scoop bucket add zephyr https://github.com/Hezric/ScoopZephyr
Verify it appears in scoop bucket list, then read the Apps table at
https://github.com/Hezric/ScoopZephyr and help me choose what to install.
Verify each installed tool using its documented version or help command.
For Earmuff and Homing, verify the executable exists without launching it;
launching can change volume or Wi-Fi state. Preserve settings and startup registration.
```

## Apps

| Manifest | Description | Upstream |
| --- | --- | --- |
| `agent-speed` | Monitors coding agent token speed and usage. | [Agent Speed](https://github.com/zoefix/agent-speed) |
| `autohotkey` | Includes `Ahk2Exe` and sets `AHK_HOME` to the AutoHotkey root. | [AutoHotkey](https://github.com/AutoHotkey/AutoHotkey) |
| `browse` | Browser automation CLI for coding agents. | [Browse](https://github.com/anomalyco/browse) |
| `codex-acp` | Codex ACP adapter for compatible Windows clients such as Zed. | [codex-acp](https://github.com/zed-industries/codex-acp) |
| `cua-driver` | Cross-platform desktop automation driver for Cua. | [Cua](https://github.com/trycua/cua) |
| `earmuff` | Guards each Windows output device against sudden volume jumps. | [Earmuff](https://github.com/Hezric/Earmuff) |
| `hex` | Local-first voice dictation with on-device speech recognition. | [Hex](https://github.com/anomalyco/hex) |
| `homing` | Keeps a saved Windows Wi-Fi network within reach. | [Homing](https://github.com/Hezric/Homing) |
| `lineup` | A JSON-first Windows startup manager. | [Lineup](https://github.com/Hezric/Lineup) |
| `truing` | Semantic linting powered by decision models. | [Truing](https://github.com/Hezric/Truing) |
