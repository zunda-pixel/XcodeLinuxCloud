# ADR-0007: Authentication and isolation

Status: Accepted, 2026-12-25

## Context

[ADR-0004](0004-trust-boundaries.md) requires that every caller of the coordinator is authenticated, and that only the runner can reach the iPhone. On Ubuntu, neither is given:

- `usbmuxd` 1.1.1 lets every local user connect and returns pairing records. It has no option for the path or the permissions of its socket.
- The tunnel agent of go-ios opens loopback ports without authentication. Every local user can use them, and a web page in a browser can send requests to them.

The MVP has one owner, one Mac or a few, and one Linux PC.

## Decision

### Client to coordinator

- **TLS 1.3 with a pinned certificate.** The coordinator creates a self-signed certificate at installation. A client trusts exactly this certificate and no certificate authority. The host name does not matter, so the address of the PC may change.
- **One token for each client.** A token is 256 random bits, sent as a bearer token. The coordinator stores only its SHA-256 digest and compares in constant time. The token has no user-chosen part, so a slow password hash would add nothing.
- **Roles.** A `client` token can upload artifacts and can submit, read, and cancel its own jobs. A `runner` token can take jobs and report on them. Neither can do the other's work. Pairing, listing, and revoking work only through a command on the PC, never over the network.
- **Pairing.** The owner runs `xlc-coordinator pair` on the PC. It prints a block of text with the address, the certificate, and a one-time secret that is valid for 10 minutes. The owner carries it to the Mac, and `xlc pair` exchanges the secret for a token. Nothing is trusted on first use.
- **Storage.** The Mac keeps the token in the Keychain. On Linux it is in a file that only its user can read. A token never appears in an argument, a URL, or a log.
- **Failed attempts** are limited for each address and logged without the token.

### Runner to coordinator

The runner connects through a Unix socket on the same PC. The socket is in a directory that only the coordinator and the runner can enter, and it serves only the API for runners. The runner also sends its token, so one mistake in the permissions does not open the API.

A runner on another PC is not supported yet. It would need a network connection and therefore another ADR.

### Isolation on the PC

| Part | OS user | Network | iPhone |
| --- | --- | --- | --- |
| Coordinator | `xlc-coordinator` | One configured private address | No access |
| Runner, go-ios, and tunnel agent | `xlc-runner` | Private namespace with loopback only | Through the private `usbmuxd` directory |
| `usbmuxd` | `usbmux` | None | USB |

- **`usbmuxd` in a private directory.** A systemd setting makes `usbmuxd` see an empty directory as `/run`. Its socket then appears only in that directory, which only `xlc-runner` can enter. go-ios finds it through `USBMUXD_SOCKET_ADDRESS`.
- **Private network namespace.** The runner and all go-ios processes share one namespace. Other users and browsers cannot reach its loopback ports. A compromised runner cannot reach the home network or the internet. The Unix socket to the coordinator still works, because it is a file.
- **Hardening.** Both services run without root and without new privileges, and see the file system as read-only except for their own directories. The coordinator cannot see USB devices, the `usbmuxd` directory, or the files of the runner.

### Setup of the iPhone

Mounting the developer disk image needs a connection to Apple's server, which the runner does not have. Setup is a separate command that the owner starts. It runs in its own process with network access, only while the runner is stopped.

## Alternatives

- **Client certificates (mutual TLS).** The key would never leave the client. It needs an authority, renewal, and revocation lists, and Keychain access from the HTTP library on macOS is harder. Tokens over pinned TLS are enough for a few machines of one owner.
- **SSH.** Mature, and probably already set up. It gives the client an account on the PC, and restricting it to one command moves the same decisions into the SSH configuration.
- **A VPN such as WireGuard or Tailscale instead of TLS.** It protects the path but does not say which program calls. The owner can add one to reach the coordinator from outside the home. It does not replace tokens.
- **Firewall rules for loopback by user.** They leave the runner with access to the network, and a forgotten rule fails silently.
- **Changing the mode of the `usbmuxd` socket after its start.** The socket is open to everyone for a moment, every time.
- **Containers.** They use the same kernel features and add an image to maintain. systemd is already there.

## Consequences

- Other tools on the PC no longer find the iPhone through the usual socket. The owner must know this before installation.
- Installation needs root once, and [issue #18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) must provide a way to undo every change.
- go-ios must work inside the namespace with `--userspace`. [Issue #5](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/5) must confirm it.

### Verified

On 2026-12-25, on Ubuntu 26.04.1 (x86_64) with Swift 6.4.4, without root and without an iPhone:

| Test | Result |
| --- | --- |
| `usbmuxd` 1.1.1-7 with an empty directory as `/run` | The socket appeared only in that directory. Its own mode was still open to everyone, so the directory must be closed |
| Program inside a private network namespace (`bwrap`) | Reached its own loopback port and a Unix socket outside. It could not reach the home network or the internet |
| Program outside the namespace | Could not reach the loopback port inside |
| Hummingbird 2.29.0 and AsyncHTTPClient 1.37.1 with a pinned certificate | Accepted the right certificate and token. Refused another certificate with the same name, the system's authorities, TLS 1.2, a wrong token, and no token |
| Hummingbird on a Unix socket | Worked |

**Not verified:** the systemd units, separate OS users, `usbmuxd` with a real iPhone in this setup, go-ios inside the namespace, `USBMUXD_SOCKET_ADDRESS` with every go-ios command, and everything on macOS.
