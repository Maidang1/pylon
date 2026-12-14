# Update channels

The default stable channel uses npm's `latest` tag. The nightly channel uses `nightly`. Availability depends on the configured npm registry and published builds.

In the terminal, `/nightly status` shows the selected channel. `/nightly on` or `/nightly off` changes the preference in `$PYLON_HOME/update-channel`. Use `/update` and confirm with `y` to install the selected release in the background. The running terminal and daemon keep their current code until you restart them. Declining leaves the installation untouched.

```sh
pylon-agent update --check
pylon-agent update --nightly --check
pylon-agent update --stable
pylon-agent update --rollback
```

Checks only query the registry. An explicit CLI install verifies the installed version and restart command before restarting the daemon. Switching to nightly in a noninteractive script requires `--force`. A successful channel switch saves the selection. If the package changes, `update-receipt.json` records the previous and installed versions. Rollback requests the recorded previous version from npm, so the registry must still serve that version.

Use `pylon-agent update --archive FILE.tgz` for a trusted local npm archive. The optional `--source URL` records its origin with the receipt. It does not fetch or authenticate the archive. The installer checks package metadata and disables npm lifecycle scripts. A failed verification or daemon restart is reported separately from a failed installation.

[Update tests](../tests/update_channels.test.ts) use a local npm stand-in and a real terminal.
