# Build a GitHub release

1. Update the version in `koshell.koplugin/_meta.lua` and add the changes to
   `CHANGELOG.md`.
2. Run `./tests/run_tests.sh` on Linux with Python 3.9+, LuaJIT, LuaSocket, LuaSec, OpenSSL, Bash, curl,
   and GNU coreutils. This covers the bridge, updater and the plugin with
   widget stubs and local integration fixtures.
3. Build the archives with `python3 scripts/package_release.py`. In `dist/`,
   verify them with `sha256sum -c SHA256SUMS`.
4. On a test reader, try a fresh install and an upgrade. Open the plugin from
   the Tools menu, complete a test chat, and check that reopening a saved chat
   works. Connect the bridge and approve a read-only command, then transfer a
   small file. Restart KOReader and confirm the settings and chats are still
   present.
5. Push the tested commit's tag. Use `v<version>-rc.1` for a candidate while
   reader testing is underway and `v<version>` for the stable release after
   the reader checks pass. On the tag, GitHub Actions reruns the suite and
   publishes the verified plugin ZIP, bridge ZIP and `SHA256SUMS` from that
   build. Candidate tags produce GitHub prereleases.

When adding or removing a runtime file, update `PLUGIN-UPDATE-FILES` and
keep obsolete paths in the updater when they must be removed on upgrade.
The packaging script rejects runtime files missing from the update list.
