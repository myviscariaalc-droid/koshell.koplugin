# Changelog

## 1.12.0

- Refresh every provider's model shortlist and default to December 2026, and
  remove models that have retired since October.
- Perplexity works again on its Agent API: web-grounded answers with a
  Sources list, chat only. Saved legacy Sonar settings are moved over
  automatically.
- A chat-only provider is no longer offered shell or file tools it cannot
  call, including when it is the backup provider.
- Fix the sign-in error sentence shown for API-key Responses providers, and
  update the sample configuration and API-key files to list every provider.
- Security fixes from an audit: "always allow" now matches the exact write
  or edit approved and never covers deletions; the legacy single API key
  no longer leaks to the backup provider; bridge page fetching rechecks
  every redirect against private addresses; bridge list/search honour
  deny rules and symlinks below the root; a quoted "false" in the bridge
  policy is refused instead of enabling sudo/unrestricted/private fetch;
  max_concurrent_jobs is enforced as documented.

## 1.11.0

- Start a fresh chat with just an AI provider. Choose **Chat & web** to keep shell and file tools off, including when a computer is paired.
- Give new chats a device-independent ID. Queue offline deletions for the original bridge and hide deleted chats while they sync.
- Preview a bridge text edit before approving it. Use **Undo this edit** on its result to review and restore the earlier text. Both actions check the file version again before saving.
- Explain, translate, ask a custom question, or get a spoiler-free explanation of a selected passage. Save the answer in KOReader’s editable note attached to the original selection.
- Verify HTTPS certificates and hostnames on AI, bridge, web, and file-download requests. Configure a private CA for a self-hosted HTTPS bridge.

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
