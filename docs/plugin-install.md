# Install or update KOShell

## New installation

Close KOReader, then copy the whole `koshell.koplugin` folder into KOReader's
`plugins` directory. Open KOReader and select **Tools → KOShell**. Open
**Menu → Settings → AI & models** to configure your AI provider.

## Upgrade from an existing installation

The updater runs where KOReader is installed and uses its LuaJIT binary. It
checks the release files, saves a rollback backup and preserves your KOShell
settings, API keys and conversations.

1. Close KOReader.
2. Extract the release ZIP and open a terminal in the extracted directory.
3. Run the updater with the path to the KOReader directory containing
   `plugins/` and `luajit`. On Kindle, the path is usually `/mnt/us/koreader`.

```sh
sh install-plugin-update.sh /path/to/koreader
```

If your platform has no shell or the updater cannot run its LuaJIT binary,
back up your existing plugin folder, replace it with the folder from the
release ZIP, and copy back any personal `configuration.lua` or `apikeys.lua`
files from the old folder to the same relative locations before reopening
KOReader. KOReader keeps the plugin's saved settings and chats in its settings
directory.

To roll back a scripted upgrade, close KOReader and pass the backup path
printed by the updater.

```sh
sh install-plugin-update.sh --restore /path/to/backup /path/to/koreader
```
