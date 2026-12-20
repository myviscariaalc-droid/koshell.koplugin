# KOShell bridge

The bridge gives the KOShell KOReader plugin access to a
computer you administer. It runs commands, browses and transfers files,
optionally performs web search, and stores chat transcripts when the reader
saves them to the bridge. The bridge uses Python 3.9 or newer and Bash. There
are no Python packages to install.

Run the bridge as a regular account with access to the workspace you intend
to use. The token grants access to that account's bridge tools. Keep the
service on loopback, a trusted LAN, or a private VPN. HTTP carries the token
and session data in clear text, so avoid public Wi-Fi and internet-facing
ports. The path and command rules prevent common mistakes. Use filesystem
permissions and a dedicated account to restrict what the process can access.

## Run in a terminal

From this directory, start the bridge on the same machine as KOReader.

```sh
./koshell run
```

This prepares the local installation in **~/koshell-bridge**, creates
**~/koshell-policy.json** if needed, and creates a token at
**~/.koshell-token**. Existing policy and token files are reused.

For a separate reader on a trusted network, use the computer's LAN or VPN
address as the listen address. Replace the example address with yours.

```sh
./koshell run --host 192.168.1.42
```

To listen on all IPv4 interfaces, explicitly use `--host 0.0.0.0` and restrict
reachability to the intended network. From a second terminal, check the
bridge and retrieve the token for KOReader. Use the same host and port as
the running bridge when they differ from the defaults.

```sh
./koshell status
./koshell token
```

Copy the displayed address and token into **KOShell → Menu → Settings →
Connections & folders**. When you use a separate reader, enter the bridge computer's
LAN or VPN address instead of `127.0.0.1`. Open **Help & diagnostics →
Connection & machine** in KOShell to verify the connection.

If you already have a token file, you can also run the Python server
directly. `--host` defaults to `127.0.0.1` and `--port` to `8788`.

```sh
python3 shell_bridge.py --config koshell-policy.json \
  --token-file ~/.koshell-token
```

## Install a Linux service

On Raspberry Pi OS or another Linux system with systemd and `runuser`, run
the following from a checkout readable by the service account. The installer
uses your invoking account by default. Choose another regular account with
`--user NAME`.

```sh
sudo ./koshell setup --host 192.168.1.42
./koshell status
./koshell token
```

The service uses **/usr/bin/python3** and reads settings from
**/etc/default/koshell-bridge**. Re-running setup refreshes the bridge files
and restarts the service. Existing host and port settings are preserved
unless you pass a new value. Use `./koshell setup --no-service` to prepare
the local files without starting a service.

```sh
journalctl -u koshell-bridge -f
sudo systemctl restart koshell-bridge
sudo systemctl disable --now koshell-bridge
```

## Policy and storage

Start with [koshell-policy.json](koshell-policy.json). The installer accepts
`--workdir PATH` for a folder inside the account's home and
`--search PROVIDER` to choose a search backend. You can edit the installed
policy before restarting the bridge.

| Key | What it controls |
| --- | --- |
| `cwd`, `allowed_dirs` | Starting directory and roots the file API may access. These roots also constrain the command's starting directory. Programs inherit the service account's operating system permissions. |
| `mode`, `allow`, `deny` | Command-policy mode and regular expressions. The provided policy uses `denylist`. |
| `allow_sudo`, `allow_network` | Command checks for common privilege and network commands. The supplied service runs with `NoNewPrivileges=yes`. |
| `allow_writes`, `allow_remove` | File API permissions. Removing files is disabled by default. |
| `max_download_bytes` | Maximum download size, 50 MiB by default. Folder archives also cap the total size of input files. |
| `allow_fetch`, `fetch_allow_private` | Web search and fetching, with private-address checks for fetching by default. |
| `audit_log` | Optional JSONL audit path. The example policy uses **~/.local/state/koshell-bridge/audit.jsonl**. |
| `sessions_dir` | Bridge session storage. The default is **~/.local/state/koshell-bridge/sessions**. |
| `state_file` | Saved workspace and search settings. The default is **~/.local/state/koshell-bridge/state.json**. |

A local audit log can contain command text, file paths, and search terms.
Session data stays on the bridge until you delete the corresponding session.

## Web search

The shipped policy leaves the computer's search backend disabled. Choose one
under **KOShell → Menu → Settings → Web search**, or set `search.provider` in the
bridge policy. The bridge supports SearXNG, Tavily, Brave, Serper, Exa,
Firecrawl, and DuckDuckGo. SearXNG needs `search.searxng_url` and JSON results
enabled. DuckDuckGo uses its public HTML interface. The other providers take
an API key, which can be configured per provider under `search.keys`.

## File transfer and transcripts

In KOShell, open **Tools → Browse & transfer files**. Select a file to
download or a folder to send as a ZIP. Use `./koshell send <path>` to display
a download URL for a client that sets the bridge's authorization header.

`./koshell transcript` lists saved chats and `./koshell transcript <id>`
prints one. `./koshell history` shows recent audit entries. For a
nondefault service, set `KOSHELL_HOST`, `KOSHELL_PORT`, or
`KOSHELL_TOKEN_FILE` when making helper requests.

## HTTP API

Authenticated requests take `Authorization: Bearer <token>` or
`X-KOShell-Token: <token>`. The file endpoints return bytes. The other
endpoints use JSON.

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/health`, `/policy`, `/history` | Connection, current rules, and audit history |
| POST | `/exec` | Start a command with `command`, `purpose`, `cwd`, and `timeout` |
| GET | `/jobs`, `/jobs/<id>` | List jobs or read one job and its output |
| POST | `/jobs/<id>/kill` | Stop a job |
| GET/POST | `/dirs`, `/search`, `/fetch` | Browse folders or use the configured web tools |
| POST | `/files/list`, `/files/read`, `/files/write`, `/files/edit` | List, read, write, and edit files |
| POST | `/files/mkdir`, `/files/remove`, `/files/search` | Manage or search workspace files |
| GET/POST | `/files/download` | Stream a file by `path` |
| GET | `/project/zip` | Download a file or folder as a ZIP by `path` |
| POST | `/config/search`, `/config/workspace` | Set the search backend or workspace |
| GET | `/sessions/list`, `/sessions/read` | List or read saved chats |
| POST | `/files/preview-edit`, `/files/edit`, `/files/undo-edit` | Preview an exact-text edit, apply its reviewed revision, or preview and confirm undo. |
| POST | `/sessions/save`, `/sessions/rename`, `/sessions/delete` | Manage saved chats |

## Tests

```sh
python3 -m unittest discover -s tests -v
```

Run from this directory. The Python tests use loopback HTTP fixtures and
require no external services. Run `./tests/run_tests.sh` from the source
repository to test the plugin and updater as well.
