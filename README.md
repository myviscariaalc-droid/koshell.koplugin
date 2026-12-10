# KOShell for KOReader

[![Test and package](https://github.com/myviscariaalc-droid/koshell.koplugin/actions/workflows/ci.yml/badge.svg)](https://github.com/myviscariaalc-droid/koshell.koplugin/actions/workflows/ci.yml)

**An e-ink AI workspace for KOReader with saved chats, web search, and an optional bridge for running approved commands and transferring files.**

[Download the reader plugin](https://github.com/myviscariaalc-droid/koshell.koplugin/releases/download/v1.11.0-rc.1/koshell-koplugin-v1.11.0.zip) · [Optional computer bridge](https://github.com/myviscariaalc-droid/koshell.koplugin/releases/download/v1.11.0-rc.1/koshell-bridge-v1.11.0.zip) · [Install](#install) · [Connect the bridge](#connect-the-bridge) · [Screenshots](#screenshots) · [Changelog](CHANGELOG.md)

Chat with a hosted or self-hosted model, pick up earlier conversations, and look up information from your reader. Connect a Raspberry Pi or another computer you control to review shell commands, follow their output, and download files through the same interface. Use that workspace to work on notes, scripts, or KOReader plugins.

### While reading

Select a passage and tap **Ask KOShell about this**. Choose **Explain**, **Explain without spoilers**, **Translate**, or type your own question. Tap **Save answer as a note** below the reply to edit and save it in KOReader. The spoiler-free option asks the model to stick to the selected passage.

When reviewing a proposed computer file edit, read the changed lines and approve it. **Undo this edit** opens a second preview using the current file. File previews and undo require the 1.11 bridge.

## Screenshots

<table>
  <tr>
    <th>Conversation</th>
    <th>Recent chats</th>
  </tr>
  <tr>
    <td><img src="docs/screenshots/kindle-conversation.png" alt="KOShell conversation about organizing reading notes" width="310"></td>
    <td><img src="docs/screenshots/kindle-recent-chats.png" alt="KOShell recent chats with example conversation titles" width="310"></td>
  </tr>
  <tr>
    <th>Command review</th>
    <th>Bridge settings</th>
  </tr>
  <tr>
    <td><img src="docs/screenshots/kindle-command-review.png" alt="KOShell review screen for a read-only disk space check" width="310"></td>
    <td><img src="docs/screenshots/kindle-bridge-settings.png" alt="KOShell connection settings with an example address and an empty bridge token" width="310"></td>
  </tr>
</table>

Kindle captures from KOShell 1.10.0 using example data. Current versions omit the attachment button shown in the conversation.

## Install

1. Close KOReader. Extract the plugin release ZIP or use the [`koshell.koplugin` folder](koshell.koplugin/) from this repository.
2. Copy the entire `koshell.koplugin` folder into your KOReader `plugins` directory.
3. Start KOReader and open **Tools → KOShell**.
4. Open **Menu → Settings → AI & models**. Choose a provider and model, then enter a key if your provider requires one. For a local model such as Ollama, use an endpoint reachable from your reader.

| Device | Typical KOReader plugins directory |
| --- | --- |
| Kindle | `koreader/plugins/` on reader storage |
| Kobo | `.adds/koreader/plugins/` on reader storage |
| Android | `koreader/plugins/` in KOReader's shared storage |

Already using KOShell? Follow the [upgrade and rollback guide](docs/plugin-install.md) to preserve local settings, keys, and chats.

### Choose where commands run

| Setup | What to select |
| --- | --- |
| Chat and web search only | Select **Chat & web** under **Permissions**. Fresh installations start here. |
| Commands on the reader | Under **Permissions**, select **This reader** and review the working directory and write settings. |
| Commands and file transfers on a computer | Connect the bridge below, then select **Computer** under **Permissions**. |

For file-based setup, copy [configuration.lua.sample](koshell.koplugin/configuration.lua.sample) or [apikeys.lua.sample](koshell.koplugin/apikeys.lua.sample) beside `main.lua` and remove the `.sample` suffix. Existing copies under `koshell/core/` still work.

## Connect the bridge

The bridge runs on the computer you want to connect to, with Python 3.9 or newer and Bash. Open the extracted bridge ZIP or the [`koshell-bridge` folder](koshell-bridge/).

```sh
cd koshell-bridge
./koshell run
```

The default address is `127.0.0.1:8788`. For a separate reader, replace the example address below with the bridge computer's private LAN or VPN address.

```sh
./koshell run --host 192.168.1.42
```

1. In a second terminal in the same folder, run `./koshell token`. Pass the same `--host` if you specified one above.
2. On the reader, enter the URL and token in **KOShell → Menu → Settings → Connections & folders**.
3. Open **Menu → Help & diagnostics → Connection & machine** to check the connection.

> [!IMPORTANT]
> Run the bridge as a regular account on a trusted LAN or private VPN. A client with the token and network access can use the bridge tools with that account's permissions. Plain HTTP carries the token and session data in clear text.

For an HTTPS bridge with a private CA, copy its CA certificate to the reader and enter the PEM path in **Connections & folders → Bridge CA certificate**. The certificate must cover the address you enter.

The [bridge guide](koshell-bridge/README.md) covers Raspberry Pi and systemd setup, file transfers, storage, and policy.

## Development

Run the full suite on Linux with Python 3.9+, LuaJIT, LuaSocket, LuaSec, OpenSSL, Bash, curl, and GNU coreutils.

```sh
./tests/run_tests.sh
python3 scripts/package_release.py
```

GitHub Actions runs the tests with a localhost bridge and scripted AI provider, then builds the two ZIPs and their SHA-256 checksums. See the [release checklist](docs/releasing.md) for device verification and packaging.

KOShell is distributed under the [MIT License](LICENSE). The bundled Source Serif 4 fonts use the [SIL Open Font License](koshell.koplugin/assets/fonts/OFL-SourceSerif.txt).
