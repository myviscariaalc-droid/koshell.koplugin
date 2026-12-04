# Changelog

## 1.10.6

- Load optional API keys and configuration from the plugin directory. Existing nested files continue to work.
- Validate bridge addresses when entering them in KOReader.
- Keep credentials and private request data on the configured origin during redirects. Report transport failures and avoid retrying failed TLS verification with verification disabled.
- Make bridge setup work for foreground use and Linux services, use loopback by default, and preserve existing policies, tokens, and service settings on reinstall.
- Keep job status and exit codes consistent when a command completes during a bridge poll.
- Package all current runtime modules for fresh installations and upgrades. Ship the bridge as a separate ZIP and verify both archives with SHA-256.

## 1.10.5

- Refresh automatic chat titles without interrupting the draft, keyboard, reading position, or other screens.
- Cancel retired title requests so their replies cannot overwrite another chat's recovery data.
