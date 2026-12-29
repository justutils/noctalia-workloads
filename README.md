# noctalia-workloads

A [Noctalia](https://github.com/noctalia-dev/noctalia-shell) plugin that lists local containers, local VMs and Proxmox guests in one panel, with start/stop and a ready-connected terminal.

- Sources: Docker, Podman, libvirt (`virsh`), Proxmox VE API (QEMU VMs and LXC). Each source can be switched off in the plugin settings.
- Bar widget: server icon with the number of running workloads. Left click opens the panel, right click refreshes.
- Panel: live search, grouped by host, kind icon, start/stop, terminal button.
- Compose stacks: Docker containers created by Compose are grouped under their stack, with start/stop for the whole stack. Needs the `docker compose` plugin.
- Compose projects not started yet: add one or more base folders to `compose_dirs` and their compose projects are listed too, up to 4 levels deep. Start opens a terminal with `docker compose up -d`. Folders are searched when the panel opens and on refresh.
- Terminal: `docker/podman exec` for containers, `ssh` for libvirt VMs and Proxmox guests (IP read from the API or libvirt).
- Docker and libvirt are queried only while their systemd unit is already active, so the plugin never wakes a socket-activated daemon.

## Install

Add this repo as a source, then enable the plugin:

```sh
noctalia msg plugins source add justutils git https://github.com/justutils/noctalia-workloads
noctalia msg plugins enable justutils/workloads
```

Then add `justutils/workloads:status` to a bar section. Noctalia shows the source name, `justutils`, as the badge next to the plugin.

To work on the plugin, clone the repo and add the clone as a local source instead: `noctalia msg plugins source add justutils path "$PWD/noctalia-workloads"`.

## Versions

Noctalia shows the installed version next to the plugin name in its settings. [CHANGELOG.md](CHANGELOG.md) lists what changed in each one, and the [releases](https://github.com/justutils/noctalia-workloads/releases) page has every tagged version. Noctalia updates git sources by itself unless `auto_update` is changed; to update at once, run `noctalia msg plugins update justutils`.

To release, change `version` in `workloads/plugin.toml` and `catalog.toml`, and add its section to `CHANGELOG.md`. Once merged, the workflow creates the tag and the release.

## Proxmox

Set `proxmox_url` (e.g. `https://pve.lan:8006`) and `proxmox_token_command`, a command that prints the API token as `user@realm!tokenid=secret` (e.g. `pass show pve/token`). The token is kept in memory only and never written to the configuration. Enable `proxmox_insecure` for self-signed certificates.

## Requirements

`docker` and/or `podman`, `virsh`, `ssh` as needed; each source is skipped when its tool is missing.

## License

MIT
