# Build a GitHub release

1. Update the version in `koshell.koplugin/_meta.lua` and add the changes to
   `CHANGELOG.md`.
2. Run `./tests/run_tests.sh` on Linux with Python 3.9+, LuaJIT, Bash, curl,
   and GNU coreutils. This covers the bridge, updater and the plugin with
   widget stubs and local integration fixtures.
3. Build the archives with `python3 scripts/package_release.py`. In `dist/`,
   verify them with `sha256sum -c SHA256SUMS`.
4. On a test reader, try a fresh install and an upgrade. Open the plugin from
   the Tools menu, complete a test chat, and check that reopening a saved chat
   works. Connect the bridge and approve a read-only command, then transfer a
   small file. Restart KOReader and confirm the settings and chats are still
   present.
5. Tag the tested commit `v<version>` and create a GitHub release. Attach the
   plugin ZIP, bridge ZIP and `SHA256SUMS`. GitHub Actions also makes those
   files available as a workflow artifact.

When adding or removing a runtime file, update `PLUGIN-UPDATE-FILES` and
keep obsolete paths in the updater when they must be removed on upgrade.
The packaging script rejects runtime files missing from the update list.
