# Changelog

Versions follow [semantic versioning](https://semver.org). The current one is `version` in `workloads/plugin.toml`; Noctalia shows it next to the plugin name in its settings.

## 0.2.0

- Compose stacks: Docker containers created by Compose are grouped under their stack, with start and stop for the whole stack.
- Compose projects not started yet: the new `compose_dirs` setting takes one or more base folders to search. Start opens a terminal with `docker compose up -d`.
- The folder of each stack and project is shown under its name and can be searched.
- Settings button in the panel header.
- Failed actions show the cause first in the notification; the full error goes to the log.

## 0.1.0

- First release: Docker, Podman, libvirt and Proxmox in one list, with start, stop and a terminal.
