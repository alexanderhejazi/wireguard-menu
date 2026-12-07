# Archway

A small native macOS menu bar app for independent `wg-quick` tunnels, with a privileged helper for password-free tunnel control. No package dependencies.

Connect, disconnect, or reconnect individual tunnels from the menu bar. Archway is an independent project, not affiliated with or endorsed by the WireGuard project. WireGuard is a registered trademark of Jason A. Donenfeld.

## Install

Requires macOS 13 or later and [Homebrew](https://brew.sh). Install with the cask from this repository, which also installs `wireguard-tools` and `wireguard-go`:

```sh
brew tap mnilsson/archway https://github.com/mnilsson/archway
brew install --cask archway
```

The app checks GitHub for a newer published release at launch and every six hours, and shows **Update available** in the menu when one exists. For Homebrew installs it gives you the upgrade command; otherwise it opens the release page. Update with `brew upgrade --cask archway`, then quit and reopen the app; tunnels keep running meanwhile. If you previously installed the app manually, add `--adopt` to the install command so Homebrew takes over the existing copy in `/Applications`.

Alternatively, install the WireGuard tools with `brew install wireguard-tools wireguard-go` and download the universal DMG from [Releases](https://github.com/mnilsson/archway/releases), open it, and drag **Archway.app** onto **Applications**. Eject the disk image and open the app from `/Applications`. If no release is available yet, build from source below.

## Build from source

Requires macOS 13+, Swift 6+, Homebrew's `wireguard-tools` and `wireguard-go`, and an Apple code-signing identity in your keychain. The build uses the first available identity; set `SIGNING_IDENTITY` to select a different one. The app and helper must be signed by the same team.

```sh
git clone https://github.com/mnilsson/archway.git
cd archway
bash build.sh
ditto "dist/Archway.app" "/Applications/Archway.app"
open "/Applications/Archway.app"
```

## Use

Click the network icon and choose **Enable password-free control…**. Approve Archway under **System Settings → General → Login Items** (called **Login Items & Extensions** on some versions). macOS requires administrator approval for this initial setup. Subsequent Connect, Disconnect, Reconnect, and status checks use the helper without asking for your password. **Helper settings…** opens the same settings if approval is later revoked. **Launch at login** starts the menu bar app when you log in; tunnels are not reconnected automatically. Keep the app in `/Applications` so its bundled helper remains accessible after a restart. Distribution to other Macs additionally requires Developer ID signing and notarization.

Choose **Add tunnel…**, and select your `.conf` files. Export configurations from the WireGuard app first if needed; disconnect those profiles in that app and disable their on-demand activation before managing them here.

Each configuration needs a unique filename with 1–15 letters, digits, or `_ = + . -` characters before `.conf`. Adding a configuration copies it into `~/Library/Application Support/Archway/Configurations/`. You can then delete the original, including from Downloads. Connect and Show in Finder use the imported copy; edits to the original do not affect it. Entries added with older versions still use their original paths: remove and re-add them to import a copy. Only select configurations you trust: `wg-quick` supports shell hooks that execute with administrator privileges.

The submenu for each tunnel provides Connect, Disconnect, and Reconnect actions, plus Show in Finder. Reconnect disconnects and then connects the tunnel again, including when it has already stopped. Disconnect and Reconnect remain available when status cannot be read. Quitting leaves tunnels running. Removing a stopped tunnel from the menu does not delete its configuration. The helper accepts requests only from this app signed by the same team, and only operates on `.conf` paths inside the requesting user's home directory. Re-add older configurations stored elsewhere to import them.

## Status and routing

The icon counts confirmed running tunnels. Status refreshes every three seconds and when opening the menu. The helper reads WireGuard's root-only status files. **Running** means the `wg-quick` mapping, matching control socket, and macOS network interface exist. It does not claim a recent handshake or remote service reachability. A missing or unavailable helper, or unreadable state, is shown as **Status unavailable**. This does not mean the tunnel is stopped; all connection actions remain available when no command is in progress.

This wraps the command-line tools, not profiles managed by the official WireGuard app. The app doesn't modify routes or keys in configurations. For simultaneous office and AWS access, configure each tunnel's `AllowedIPs` for its destination networks. Overlapping networks and default routes need to be resolved in the configurations.

## DNS

Archway applies a tunnel's `DNS` line as split DNS instead of passing it to `wg-quick`, which would replace DNS for every network service and keep rewriting it while the tunnel is up. Its servers answer only for the domains listed on the same line, through a file per domain in `/etc/resolver`. For example, `DNS = 10.1.0.2, prd.example.dev` sends lookups for `prd.example.dev` and its subdomains to `10.1.0.2` and leaves all other lookups to your normal DNS. A `DNS` line without a domain has no effect: add the domains the servers should answer for. Domains are not added to the search list, so use full names. Archway removes its resolver files when the tunnel disconnects, or when the app next checks status and finds the tunnel stopped, for example after a restart. It never replaces resolver files it didn't create. If two connected tunnels list the same domain, the first one keeps it; reconnect the other after disconnecting the first.

## Verify

```sh
swift test
```

To exercise connections, approve the helper, add real configurations, and use each tunnel's menu. Verify access to an office service and an AWS service with both tunnels running, then disconnect individually. These actions change networking. Tests cover configuration imports, status detection, command arguments, helper request validation, and rejection of XPC clients with the wrong signature without starting a tunnel.

GitHub Actions runs the tests and a release-mode compile on Apple Silicon and Intel for pull requests and pushes to `main`. Tests do not require an Apple signing identity or installed WireGuard tools. Pushing a `vX.Y.Z` tag runs a separate workflow that builds a universal app, signs and notarizes a DMG, and creates a draft GitHub release. See [RELEASING.md](RELEASING.md) for setup and release steps.

## Contributing

Issues and small, focused pull requests are welcome. Include reproduction steps for bugs and run `swift test` before submitting code changes. Do not include real tunnel configurations or private keys in issues or patches.

## License

[MIT](LICENSE), copyright Markus Nilsson. Separately installed WireGuard tools have their own licenses; see [THIRD_PARTY.md](THIRD_PARTY.md).
