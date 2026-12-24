# ADR-0008: Storage of the coordinator

Status: Accepted, 2026-12-25

## Context

The coordinator keeps two things on disk. Jobs must survive a restart, and [ADR-0002](0002-job-lifecycle.md) requires that a change is stored before anybody learns of it. Artifacts are files of up to several hundred megabytes, and [ADR-0003](0003-artifact-contract.md) requires that no client can see or use a file of another client.

One owner submits a few jobs at a time. A list of all jobs fits in memory.

## Decision

- **Plain files.** Every job is one JSON file. Every uploaded file and every manifest is one file, named after its digest.
- **One directory for each client.** Uploads of one client are never looked up in the directory of another one. The same file from two clients is stored twice.
- **Write, then rename.** New content goes to a temporary file that only the coordinator's user can read. The coordinator flushes it to the disk, gives it its final name, and flushes the directory. After a crash there is either the old content or the new content. Temporary files left over from a crash are deleted at startup.
- **Memory second.** A change to a job takes effect in memory only after it is on the disk. If writing fails, the caller gets an error and the job stays as it was.
- **Refuse to guess.** If a job file cannot be read at startup, the coordinator does not start and names the file. Skipping it could run a job twice.
- **Limits during the upload.** The coordinator knows the size of a file before the upload and reserves the space. It stops as soon as more data arrives than announced.
- **Expiry.** Files that no manifest lists and manifests that no unfinished job uses are deleted after a period. [Issue #14](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/14) chooses the periods.

## Alternatives

- **SQLite.** Transactions and queries, but also a C library or a package to maintain. The artifacts would still be files, so a job and its artifact would not share a transaction anyway. We can move the jobs later without changing the API.
- **One file for all jobs.** Simpler to read as a whole, but every change writes everything, and one damaged file loses every job.
- **Sharing identical files between clients.** It saves space, but the time or the result of an upload would reveal what others uploaded.

## Consequences

- Listing or searching jobs works in memory. This is fine for thousands of jobs, not for millions.
- Only one coordinator process may use a directory at a time. A lock file enforces this.

### Verified

On 2026-12-25, on Ubuntu 26.04.1 (x86_64) with Swift 6.4.4 and ext4, a throwaway program changed jobs and uploaded files while another one killed it 436 times at random moments. All 7,552 changes that it had confirmed were there afterwards, and every file matched its digest.

**Not verified:** a power failure. Killing a process does not show that the data left the memory of the kernel.
