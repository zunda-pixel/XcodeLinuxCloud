# ADR-0008: Storage of the coordinator

Status: Accepted, 2026-12-25

## Context

The coordinator keeps jobs and artifacts on disk. Jobs must survive a restart, and [ADR-0002](0002-job-lifecycle.md) requires that a change is stored before anybody learns of it. Artifacts are files of up to several hundred megabytes, and [ADR-0003](0003-artifact-contract.md) requires that no client can see or use a file of another client.

One owner submits a few jobs at a time. A list of all jobs fits in memory.

## Decision

- **Plain files.** Every job is one JSON file. Every uploaded file and every manifest is one file, named after its digest.
- **One directory for each client.** Uploads of one client are never looked up in the directory of another one. The same file from two clients is stored twice.
- **Write, then rename.** New content goes to a temporary file that only the coordinator's user can read. The coordinator flushes it to the disk, gives it its final name, and flushes the directory. After a crash there is either the old content or the new content. Temporary files left over from a crash are deleted at startup.
- **Memory second.** A change to a job takes effect in memory only after it is on the disk. If writing fails, the caller gets an error and the job stays as it was. If the new file has its name but the directory cannot be flushed, nobody knows what a crash would leave behind. The coordinator then ends, and the next start reads what is there. The systemd unit needs a limit on restarts, because the error may last.
- **Tokens.** The digests of the tokens ([ADR-0007](0007-authentication-and-isolation.md)) are kept like jobs, in a directory of their own with its own lock. Only a revocation works the other way round: the token is refused first, and its file is deleted and flushed afterwards. If that fails, the owner gets an error, and the credential stays in the list until a repeated revocation succeeds. A restart before that makes the token valid again. If the deletion worked but could not be flushed, a repeated flush may report success too early. If the disk reports errors, replace the certificate and all tokens.
- **Refuse to guess about jobs.** If a job file cannot be read at startup, the coordinator does not start and names the file. Skipping it could run a job twice. Each job file has a format version, so that a newer file is not mistaken for a damaged one. The same applies to the files of tokens.
- **Drop damaged artifacts.** A manifest whose content is wrong, or that lists a file which is missing, is deleted at startup and reported. The client can send it again, and one damaged artifact does not stop everybody. An unfinished job fails at the runner if its artifact is not back by then. If a manifest cannot be read or comes from a newer version, nothing is deleted and the coordinator does not start. The same applies to anything among the files or manifests that does not belong there, such as a link. The content of a file from an earlier run is checked when its client uploads it again or sends a manifest that lists it. A file that is damaged or that the disk can no longer read is deleted, so the client can repair it.
- **Limits on everything that a client can add.** Space, files, manifests, jobs, the size of a job request, and uploads at the same time. Space is counted in blocks of 4 KB, because a tiny file takes a whole block. Space and uploads also have a limit for all clients together. The limits for one client must be lower than those for all. A new job replaces the job of its client that ended first when there are too many, but never one that may still use the iPhone.
- **Keep space for jobs.** Uploads are refused when the disk has less than a configured amount of free space. Otherwise a full disk would also stop changes to jobs. The coordinator counts the announced size of running uploads, but does not allocate it. Another program can still fill the disk.
- **Only this user.** The coordinator refuses a directory that belongs to somebody else or that others can enter. The default mode of `StateDirectory=` in systemd is `0755`, so the unit needs `StateDirectoryMode=0700`.
- **Expiry.** A finished job is deleted after a period. So is a manifest that no unfinished job uses, and a file that no manifest lists. The period of a manifest starts again when the client sends it, and when a job that uses it is submitted or ends. [ADR-0009](0009-runner-protocol.md#deleting-old-data) chooses the periods. If a client has too many manifests, a new one replaces the oldest one that no unfinished job uses.

## Alternatives

- **SQLite.** Transactions and queries, but also a C library or a package to maintain. The artifacts would still be files, so a job and its artifact would not share a transaction anyway. We can move the jobs later without changing the API.
- **One file for all jobs.** Simpler to read as a whole, but every change writes everything, and one damaged file loses every job.
- **Sharing identical files between clients.** It saves space, but the time or the result of an upload would reveal what others uploaded.

## Consequences

- Listing or searching jobs works in memory. This is fine for thousands of jobs, not for millions.
- Only one coordinator process may use a directory at a time. A lock file enforces this.
- The store waits for an upload without a time limit. The network service must end uploads that are too slow.
- The network service may pass on only the errors that `StoreError` marks as safe for a client. Other errors can contain paths or details of the host.

### Verified

On 2026-12-25, on Ubuntu 26.04.1 (x86_64) with Swift 6.4.4 and ext4, a throwaway program changed jobs and uploaded files while another one killed it 772 times at random moments. All 6,973 changes that it had confirmed were there afterwards, and every file matched its digest. On a file system of 8 MB, uploads stopped with 1 MB free, and a job could still be cancelled.

**Not verified:** a power failure. Killing a process does not show that the data left the memory of the kernel.
