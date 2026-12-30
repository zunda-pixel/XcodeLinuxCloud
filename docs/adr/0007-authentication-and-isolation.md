# ADR-0007: Authentication and isolation

Status: Accepted, 2026-12-25

## Context

[ADR-0004](0004-trust-boundaries.md) requires that every caller of the coordinator is authenticated, and that only the runner can reach the iPhone. On Ubuntu 26.04, neither is given:

- `usbmuxd` 1.1.1 lets every local user connect to its socket and returns pairing records. It has no option for the path or the permissions of the socket.
- It stores the pairing records in `/var/lib/lockdown`. At every start it makes this directory [readable by everyone](https://github.com/libimobiledevice/usbmuxd/blob/1.1.1/src/main.c#L645-L650), and with Ubuntu's service the records are readable too.
- The rules for USB devices let the logged-in desktop user open an iPhone directly.
- The tunnel agent of go-ios opens loopback ports without authentication. Every local user can use them, and a web page in a browser can send requests to them.

The MVP has one owner, one Mac or a few, and one Linux PC.

## Decision

### Client to coordinator

- **TLS 1.3 with a pinned certificate.** At installation, the coordinator creates a self-signed certificate for the fixed name `xlc-coordinator.internal`. A client trusts exactly this certificate and no certificate authority. It verifies the fixed name and connects to the configured address, so the address of the PC may change. Verification is never reduced or turned off. The client uses BoringSSL on macOS too and not Apple's Network.framework, so that the certificate is verified in the same way everywhere.
- **Certificate and key.** Only the user `xlc-coordinator` can read the key. The certificate names `serverAuth` as its use, is no certificate authority, and is valid for 820 days. [Apple's systems accept](https://support.apple.com/en-us/103769) up to 825. The coordinator warns every day from 60 days before it expires. After a suspected theft of the key, or before the certificate expires, the owner runs `xlc-service replace-certificate`. It stops the services, revokes every token, creates a new certificate and key, and gives the runner a new token. The tokens go first, so that a crash in between leaves none that somebody has copied. The coordinator must not run meanwhile, because it would go on with the old key. A file that belongs to root keeps it from starting, also after a restart of the PC, until the replacement has succeeded. A new certificate means pairing every client again. A client that still trusts the old one sends nothing to the new coordinator, and says that the certificate is another one. Nothing on the PC can take that trust back: until `xlc unpair` on the client, whoever has the old key can pose as the coordinator to it.
- **One token for each client.** A token is 256 random bits, sent as a bearer token. The coordinator stores only its SHA-256 digest and compares in constant time. The token has no user-chosen part, so a slow password hash would add nothing.
- **Roles.** A `client` token can upload artifacts and can submit, read, and cancel its own jobs. A `runner` token can take jobs and report on them. Neither can do the other's work.
- **Revocation.** The coordinator refuses a revoked token at once and closes its connections, whatever they are doing. A request that is not complete by then has no effect. The command succeeds only when the token cannot come back after a restart or a crash. The coordinator also cancels the jobs of a client that has no valid token any more. Nobody can read their results, and whoever stole the token may have submitted them.
- **Storage.** The Mac keeps the token in the Keychain. On Linux it is in a file that only its user can read. `xlc pair` uses the token once before it stores it, because the Keychain may ask the user first. The item is in the login Keychain and not synchronized to iCloud. An unsigned `xlc` probably makes macOS ask again after every build, and the stricter data protection Keychain needs a signed program. A token never appears in an argument, a URL, or a log.
- **Answers.** Every well-formed request without a valid token gets the same answer, also for an unknown path. If an answer is complete before its request is, the coordinator closes the connection, so that nobody can keep sending. It does the same if the other side does not read its answers. A request to change the protocol (`CONNECT` or `Upgrade`) gets no answer at all, because the connection must end before more data arrives. Unexpected errors go to the journal, and the caller learns only that something failed.
- **Slow uploads.** The announced size of a file decides how long its upload may take. For manifests and jobs, the size limit does. This sets a deadline and a minimum speed at once. A client can have two manifests or jobs on their way at the same time, because the coordinator collects them in memory.
- **Limits.** The coordinator limits open connections, in total and for each address. A connection belongs to a stranger until a valid token arrives on it, which includes unfinished handshakes. Strangers have lower limits, so that they cannot take the place of paired clients. An address that has sent a valid token since the start of the coordinator keeps places of its own until that token is revoked. After ten requests without a valid token in a minute, the answer to an address waits for a second, and the connection ends. A valid token never waits. A device that can use several allowed addresses can still take all places of strangers for a while. Then nobody can pair, and after a restart a client may not get in.
- **End of a connection.** The coordinator closes a connection as soon as the other side has finished sending. A client must therefore keep its side open until it has the answer.

### Pairing

1. The owner runs `sudo -u xlc-coordinator xlc-coordinator pair` on the PC. This command and those that list or revoke credentials reach the coordinator through a second Unix socket. Only root and the user `xlc-coordinator` can enter its directory, and the runner does not see it. The coordinator refuses to start if others can enter it, or if another coordinator uses it. All commands refuse to run as root. Otherwise a compromised coordinator could replace its socket and lead them to one that only root may use. They check that the directory and the socket belong to their own user, and they never follow a redirect. The pairing lasts only as long as this command stays connected.
2. It prints a block of text with the address, the port, the certificate, and a secret of 256 random bits. The secret is valid for 10 minutes and works once. The coordinator stores only its digest.
3. The owner carries the text to the Mac. `xlc pair` reads it from standard input, never from an argument.
4. `xlc pair` presents the secret with a random value, and the coordinator answers with a random value of its own. `xlc pair` then shows a code of eight digits, which is derived from the secret and both values. `xlc-coordinator pair` shows the address and the name of the other machine, but not the code. The owner accepts by typing the code from the Mac. The coordinator issues the token after that. A name alone proves nothing, because the other machine chooses it.

If somebody else used the secret first, `xlc pair` shows no code and reports that the secret was already used. The owner has nothing to type. As soon as the request of `xlc pair` arrives, the pairing ends by itself. If it never arrives, the owner declines. If the secret arrives a second time before the owner has decided, the coordinator ends the pairing for both machines, because it cannot tell which one is right. Nothing is trusted on first use.

Both sides must choose a random value. With a value of the client alone, somebody who sees the pairing text and the code on the Mac can find a value that gives the same code. This took up to 35 seconds on the owner's PC. Claim, nonce, and token use one request with a streamed answer. The connection ties the token to the client that used the secret, because the secret alone must not be enough to collect it. A wrong secret gets the same answer as a missing token. Nobody sends the code, and the PC does not show it, so the owner cannot accept without a look at the Mac. There is one pairing at a time, it ends when either side leaves, and a token is created only after the owner accepts. If the Mac vanishes without a word, for example because its cable is pulled, the coordinator does not notice. It therefore revokes a new token that is not used within a minute. This check does not survive a restart. If it was cut short, an unused token stays in the list, and nobody has it. The name of the other machine appears in the owner's terminal, so it may contain only letters, marks, digits, punctuation, single spaces, and the symbols of ASCII, and it starts with a letter or digit. It may contain letters that run from right to left. The command therefore prints it last and on a line of its own.

The installation creates the token of the runner on the same PC and writes it to the runner's file. It needs no pairing text.

### Runner to coordinator

The runner connects through a Unix socket on the same PC. It serves only the API for runners.

- Its directory exists before either service starts. The directory belongs to `xlc-coordinator`. The runner can enter it but cannot create or replace files in it.
- The runner checks that `xlc-coordinator` owns the directory and the socket file. Nobody else can create files there. The coordinator checks the token of the runner.

A runner on another PC is not supported yet. It would need a network connection and therefore another ADR.

### Isolation on the PC

| Part | OS user | Network | iPhone |
| --- | --- | --- | --- |
| Coordinator | `xlc-coordinator` | One configured private address, and only the addresses of the owner's clients | No access |
| Runner, go-ios, and tunnel agent | `xlc-runner` | Private namespace with loopback only | Through the private `usbmuxd` directory |
| `usbmuxd` | Starts as root, then `usbmux` | No IP. It receives udev events | USB |

- **`usbmuxd` in private directories.** A drop-in file changes Ubuntu's own `usbmuxd.service`, so that the original service cannot start next to it. It makes `usbmuxd` see private directories as `/run` and `/var/lib/lockdown`. `usbmuxd` opens its socket and the directory of the records to everyone, so the *parent* directories are closed. Only `xlc-runner` and `usbmuxd` itself can enter the one with the socket, through a group of their own, and nobody but `usbmuxd` the one with the records. `usbmuxd` needs its own socket: after it has given up root, it connects to itself to look at a new iPhone. If that fails, it hides the iPhone from everyone. The directory still belongs to root. As its owner, a compromised `usbmuxd` could open it to others in a way that the check does not see, and leave a link that its next start follows as root. The service creates files with `UMask=0077`. go-ios finds the socket through `USBMUXD_SOCKET_ADDRESS`.
- **No private network for `usbmuxd`.** It would no longer notice when an iPhone is plugged in. `RestrictAddressFamilies=AF_UNIX AF_NETLINK` denies it IP instead. For the same reason, it must see the host's `/dev`. The udev rule that stops `usbmuxd` after the last device is gone no longer finds it, so it keeps running.
- **USB device.** A udev rule gives the iPhone's device node to `usbmux` only and takes it away from the desktop user and the group `plugdev`. Until 2026-12-29, the rule only removed the tag `uaccess`, which has no effect on later rules in systemd 259: after some events, the desktop user got the device for a moment, or until the next event ([issue #76](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/76)). The check noticed this and stopped the runner. Now the rule keeps later rules from running anything for the device. On 2026-12-30, the desktop user got no entry in the access list when the iPhone was plugged in again.
- **Private network namespace.** The runner and all go-ios processes share one. Other users and browsers cannot reach its loopback ports, and a compromised runner has no direct IP connection.
- **Private `/run`, `/var`, `/tmp`, and `/dev/shm` for both services.** The runner sees only the directories of the coordinator and of `usbmuxd` in `/run`, and the coordinator only its own. In `/var`, each sees only its own data. Limits on the network do not cover sockets in the file system. Through those of system services, both could still send data out, for example as DNS queries.
- **Private processes.** Each service sees only its own processes. The commands of the owner run as the user of the coordinator, but outside of the isolation. Through `/proc/PID/root`, a compromised coordinator could otherwise enter their `/run`. This makes each service the first process of its namespace, and the kernel drops every signal that such a process does not handle yet. Both programs therefore start with SIGTERM blocked, and handle it before they do anything else. A stop in the first milliseconds, before `systemctl start` returns, can still take until the timeout.
- **Coordinator.** It cannot open USB devices or see the files of the runner. `IPAddressDeny=any` with a list of the owner's clients limits where it can connect. A client therefore needs a fixed address in the home network. Changing the list is a separate step as root. The coordinator never sees an unlisted client. `xlc-coordinator pair` therefore prints the allowed addresses before it waits, and `xlc pair` names this as a likely cause when it gets no answer.
- **Permanent directories.** `tmpfiles.d` creates the shared directories at boot with fixed owners and modes. `RuntimeDirectory=` would delete them when a service stops, and the other service would keep the deleted one and never reconnect.
- **End.** After SIGTERM, the coordinator ends within about 30 seconds and drops running uploads. `TimeoutStopSec` in its unit must be longer than that.
- **Another build of `usbmuxd`.** The drop-in does not name a program, so the owner can use another build through a drop-in of their own.
- **Signals.** systemd sends SIGTERM only to the runner itself, because it still needs go-ios to remove the apps from the iPhone.
- **Hardening.** The coordinator and the runner run without root and without new privileges, and see the file system as read-only except for their own directories.
- **Fail closed.** A check outside the sandbox runs before the runner starts, when an iPhone is plugged in, and every minute. It confirms that the unit and the running process of `usbmuxd` use the private directories, that these and the USB device of the iPhone are closed to others, that the host has no `/run/usbmuxd`, and that `/var/lib/lockdown` on the host is empty or missing. Otherwise it stops the runner and writes the reason to the journal. If `usbmuxd` is open to others, it stops that too. A job that was running ends like the job of a lost runner, see [ADR-0002](0002-job-lifecycle.md). The runner cannot do this check itself, because its private view hides the mistake. It does refuse to start if it has a network interface other than loopback.
- **Memory.** The coordinator gets at most 1 GB, and the runner with go-ios 4 GB, both without swap, so that neither can use up the memory of the PC. On 2026-12-29, the coordinator needed 11 MB during an upload of 1.57 GB, apart from file contents that the kernel can drop. The runner needed 0.9 GB for results of 65 MB from 350,000 tests, and refuses more than 67 MB. On 2026-12-30, three small jobs on an iPhone needed 95 MiB in the runner with go-ios. A large app was not tried. If the runner and go-ios exceed the limit, the kernel ends one process, normally the largest. If that is the runner, it starts again and removes the apps from the iPhone. `usbmuxd` has no limit, because nothing would start it again before the iPhone is plugged in the next time.
- **Old processes.** systemd ends every process of the runner's unit when it stops, so none survives a restart.

### Setup of the iPhone

Mounting the developer disk image needs a connection to Apple's server, which the runner does not have. Setup is a separate command that the owner starts, `xlc-service iphone`.

- It runs as `xlc-runner` in a unit of its own, with the isolation of the runner, but without the data of the runner. The unit conflicts with the runner's and is ordered after it, so systemd stops the runner completely first. The command refuses to start while a job is running, from its download to the delivery of its results. A job that starts between this check and the stop ends like after a restart of the runner. The check described above runs first. When setup ends, also after an error or Ctrl-C, the runner starts again if it was running before. Only one such command runs at a time, because a second one would change the unit of the first.
- Only mounting has a network. Root looks up the IPv4 addresses of `gs.apple.com`, refuses any outside of `17.0.0.0/8`, which belongs to Apple, and allows only these. go-ios finds them in a file, so it needs no name service. It shares the network namespace of the PC for that time, and with it the abstract sockets, like the coordinator. A flaw in go-ios could send something out only through the server of Apple or such a socket. Loopback is closed too. Foundation on Linux needs it to notice the end of a program, so `xlc-runner` asks the kernel instead ([issue #80](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/80)).
- It runs only `list`, `info`, `pair`, `image list`, and `image mount` of go-ios. It believes the iPhone and not go-ios, which can report success after a failure ([issue #43](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/43)). The owner turns on Developer Mode on the iPhone itself. It never starts the tunnel agent, whose ports would be open to every local user while there is a network, and never runs `image auto`.
- go-ios trusts only `Apple Root CA` for this connection. The owner downloads the certificate, and `xlc-runner` compares its digest before it uses a copy ([issue #46](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/46)).

## Alternatives

- **Client certificates (mutual TLS).** The key would never leave the client. It needs an authority, renewal, and revocation lists, and Keychain access from the HTTP library on macOS is harder. Tokens over pinned TLS are enough for a few machines of one owner.
- **Pinning the certificate and ignoring the name.** The result is the same, but AsyncHTTPClient stops the process on macOS with its default transport. The next step would be to turn off verification.
- **SSH.** Mature, and probably already set up. It gives the client an account on the PC, and restricting it to one command moves the same decisions into the SSH configuration.
- **A VPN such as WireGuard or Tailscale instead of TLS.** It protects the path but does not say which program calls. The owner can add one to reach the coordinator from outside the home. It does not replace tokens.
- **Firewall rules for loopback by user.** They leave the runner with access to the network, and a forgotten rule fails silently.
- **Changing the mode of the `usbmuxd` socket after its start.** The socket is open to everyone for a moment, every time.
- **A Debian package instead of a script.** It would undo most changes by itself, but it cannot ask for the addresses, and the repository would have to build and publish it. A script of one file is easier to read before running it as root.
- **Containers.** They use the same kernel features and add an image to maintain. systemd is already there.

## Consequences

- The coordinator shares the network namespace of the PC. It can therefore reach *abstract* Unix sockets, which have no file, such as the one of the X server. Neither the private `/run` nor the limit on addresses covers them. The runner cannot reach them.
- Other tools on the PC no longer find the iPhone, and the desktop no longer shows its photos. The owner must know this before installation.
- Installation needs root once. [Issue #18](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/18) must provide a way to undo every change, and must move or delete pairing records that already exist.
- The isolation protects only partly against programs of the owner's own account, because that account can become root.
- go-ios must work inside the namespace with `--userspace`. On 2026-12-26 it did, for the tunnel, installing, listing apps and processes, and running tests, see [ADR-0005](0005-go-ios-adapter.md#verified). The namespace had only loopback, but it was the owner's account and Ubuntu's own `usbmuxd`.

### Verified

On 2026-12-25, on Ubuntu 26.04.1 (x86_64) with Swift 6.4.4, without root and without an iPhone. The author ran the first six tests, and the security reviewer the last three. The tests of TLS and of the Unix socket ran both sides in one process. The [pull request](https://github.com/zunda-pixel/XcodeLinuxCloud/pull/23) lists the commands.

| Test | Result |
| --- | --- |
| `usbmuxd -f -v` 1.1.1-7 inside `bwrap` with an empty directory as `/run` | The socket appeared only in that directory. Its own mode was still open to everyone |
| Python program inside `bwrap --unshare-net` | Reached its own loopback port and a Unix socket outside. It could not connect to the home network or the internet |
| Python program outside the namespace | Could not reach the loopback port inside |
| Hummingbird 2.29.0 and AsyncHTTPClient 1.37.1 on Linux, pinned certificate, full verification of the fixed name | Accepted the right certificate and token. Refused another certificate with the same name, the right certificate under another name, TLS 1.2, a wrong token, and no token |
| Client that trusts the system's authorities instead of the pinned certificate | Refused the coordinator |
| Hummingbird on a Unix socket, with one user on both ends | Worked |
| `usbmuxd` with a private `/var/lib/lockdown` and a made-up record | It opened the directory to everyone at each start. Records were readable by everyone, and with umask 077 only by their owner |
| DNS query through the socket of systemd-resolved, inside `bwrap --unshare-net` | Worked, which is why both services need a private `/run` |
| Bind mount in `bwrap` whose source directory is deleted and created again | It stayed empty, which is why the directories must be permanent |

On 2026-12-28, [`test-installation`](../../services/test-installation) installed the units, the users, and the drop-in with systemd 259 and `usbmuxd` 1.1.1-7 of Ubuntu 26.04.1, and passed. [Installation](../installation.md#verified) says what it covers. It found that the coordinator needs `@chown`, which `@privileged` contains, to give the socket to the group of the runner.

On 2026-12-29, go-ios ran unit and UI tests on an iPhone inside the whole isolation, for jobs that a Mac sent over TLS, see [Installation](../installation.md#verified). This shows that jobs work in the isolation. What it keeps out was tried only by `test-installation`, except that the udev rule gave the USB device of the iPhone to `usbmuxd` only (since the correction for [issue #76](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/76)), and that the PC itself could not connect to the port for clients. On the Mac, the certificate of the coordinator, valid for 820 days, and the token in the Keychain worked.

**Not verified:** the check when the iPhone is plugged in, unplugging it during a job in this isolation, a restart of the iPhone, or of the PC while the iPhone is locked, pairing with `ios pair` in this setup, and on macOS, that TLS refuses a wrong certificate outside of the package's tests.
