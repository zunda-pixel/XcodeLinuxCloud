# Security policy

XcodeLinuxCloud is in early development. It has no supported release and no response-time commitment.

## Report a vulnerability

Do not describe a vulnerability in a public issue or PR. Use **Security → Report a vulnerability** on GitHub. If that button is missing, open a Task issue titled "Private security contact" and write "N/A" in its fields. The maintainer will reply with a private channel.

Include the affected commit, the impact, and steps to reproduce. Remove credentials, signing identities, device identifiers, and pairing records first.

## Intended security boundaries

These are design requirements. The code that enforces them does not exist yet, so do not rely on them. [Issue #3](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/3) defines the threat model.

- Runners accept only authenticated jobs and are reachable only from a private network.
- Public CI and untrusted PRs never reach a home PC or a physical device.
- Signing keys stay on the Mac.
- Runners treat every transferred archive as untrusted input.
- Logs and results leave out credentials, device identifiers, and pairing records.
