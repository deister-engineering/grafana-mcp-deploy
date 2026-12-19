# grafana-mcp-deploy

### This is still in development and not ready for production use.

Interactive Proxmox VE installer for the official [Grafana MCP server](https://github.com/grafana/mcp-grafana).

This deploys only the MCP server in its own LXC. It connects to your existing
Grafana instance; it does not install or manage Grafana.

## Install from a Proxmox VE host

Run as `root` from an interactive local console or SSH session:

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/deister-engineering/grafana-mcp-deploy/main/install.sh)"
```

The wizard creates an unprivileged Debian 12/13 LXC, downloads the latest
Grafana MCP Linux release for the host architecture, verifies the GitHub
release SHA-256 digest, and installs it as a systemd service. Docker and LXC
nesting are not required.

The wizard asks for the existing Grafana URL and a service-account token.
Grafana 9 or later is required. The token is entered through a hidden prompt
and stored in a file readable by the service account (and root) inside the LXC.
Create the Grafana service account with only the RBAC permissions the enabled
MCP tools need. SSH access to the new LXC is optional; the wizard can install
public keys from a file on the Proxmox host.

## MCP access and security

The server uses streamable HTTP on port 8000 by default, at `/mcp`. The
**Allowed MCP Host values** are the HTTP `Host` header value(s) that the MCP
server will accept. They refer to this MCP server, not your Grafana instance.
Enter exactly what the MCP server receives:

- Direct URL `http://192.168.1.50:8000/mcp` -> `192.168.1.50:8000`
- Direct URL `http://mcp.home:8000/mcp` -> `mcp.home:8000`
- Reverse-proxy URL `https://mcp.example.com/mcp` -> usually
  `mcp.example.com` if the proxy forwards that `Host` header unchanged. If the
  proxy rewrites it, enter the value it sends to the MCP server.

Separate multiple accepted values with commas. With DHCP, the wizard's
`grafana-mcp.lan:8000` default is only an example: use a DHCP reservation and
matching DNS name, or replace it with the stable address clients will use.

A cryptographically random MCP caller token is generated and displayed after
installation. Configure compatible clients to send it as:

```text
Authorization: Bearer <generated-MCP-token>
```

This caller token is separate from the Grafana service-account token. The
caller token is also stored root-only in
`/etc/mcp-grafana/mcp-grafana.env` inside the LXC. The listener uses HTTP, not
TLS. Put it behind a trusted HTTPS reverse proxy before
using it across untrusted networks; the bearer token is not protected from
network interception by HTTP alone. Keep the port private and firewall it to
trusted clients.

Write tools are disabled by default. The wizard asks whether to enable them;
if enabled, the Grafana service account also needs the appropriate write
permissions. Review the current [Grafana MCP documentation](https://github.com/grafana/mcp-grafana)
for available tools and RBAC requirements.

Defaults are 1 CPU core, 512 MiB memory, 256 MiB swap, an 8 GiB root disk,
DHCP, and an unprivileged container with start-at-boot enabled. Review
`install.sh` before running it on a Proxmox host.

Useful commands:

```sh
pct exec <CTID> -- systemctl status mcp-grafana
pct exec <CTID> -- journalctl -u mcp-grafana -f
pct exec <CTID> -- hostname -I
```
