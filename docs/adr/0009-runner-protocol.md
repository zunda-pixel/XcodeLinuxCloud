# ADR-0009: How a runner gets its jobs

Status: Accepted, 2026-12-26

## Context

[ADR-0002](0002-job-lifecycle.md) says which states a job has and what happens when a runner disappears. [ADR-0007](0007-authentication-and-isolation.md) gives the runner a Unix socket on the same PC and a token. Neither says how the two processes talk. Every request and every answer can get lost, and each process can restart at any moment. A job must still never run twice on the iPhone by accident, and none may wait forever.

## Decision

The runner asks, and the coordinator answers. The coordinator never connects to the runner.

### Session

Each process of a runner chooses a random session. It announces the session with a list of the attempts it is still working on, which is empty for a new process. The coordinator treats every other active attempt of this runner as lost.

| Answer | Meaning | What the runner does |
| --- | --- | --- |
| `unknownSession` | The coordinator has restarted | Announces the same session again, with its attempts |
| `replacedSession` | Another process uses the same token | Stops its work, cleans up, and ends. Otherwise two processes would take the jobs from each other |

### Questions

`poll` is the only way to learn anything. It contains the capabilities and all active attempts, and says for each one whether the runner is already stopping it. The runner keeps one question open, also while it works. That is its heartbeat. Only while it looks at its devices, which normally takes less than a second, there is none.

The answer comes as soon as there is something to do, or empty after about 20 seconds. It contains:

- a new attempt, if a device is free and a job fits,
- attempts that the user cancelled,
- attempts that the coordinator has given up.

The coordinator compares its own list with that of the runner:

- **It gave an attempt that the runner does not list, and that has not started.** The answer got lost. It sends the same attempt again.
- **It gave an attempt that the runner does not list, and that has started.** The runner has forgotten it, so it is lost.
- **A device already has an active attempt, or the runner still lists one for it.** It gets no other one, whatever the runner says about the device.

If several jobs fit, the clients take turns. For each client, the oldest job comes first.

When the state of the runner changes, it asks again at once. An older question that is still open then gets an empty answer.

### Working on an attempt

1. `manifest` and `files/{digest}` deliver the artifact. Only the runner with the current attempt can read it, and only until the job has ended.
2. `start` asks whether the runner may change the device. It can be repeated.
3. `conclusion` says how the work ended. The runner sends it as soon as it knows that, and cleans up without waiting for the answer.
4. `report` and `log` deliver the results and the output of the tests.
5. `end` says that the runner has finished cleaning up. It can be repeated. If something is left on the device, the runner reports the device as unavailable and tries again once a minute.

If the coordinator has given the attempt up, `conclusion` is refused. `report` and `log` still work until the first `end`, but at most for an hour. Such a late report never replaces an earlier one. If the job went back to the queue instead, all of them are refused with `staleAttempt` or `unknownJob`, and the results so far are deleted, so that the next attempt starts with none.

### Time

- A runner that has not asked for 60 seconds is lost. The clock of the PC does not matter for this, because somebody can change it. After a start of the coordinator, every runner has the same time to come back.
- The coordinator sends the time limits of the owner, shortened by the wishes of the job. The runner enforces them. If it takes 60 seconds longer than all of them together, the coordinator ends the job.
- The time that a lost runner had the job does not count as waiting.
- The time in the queue starts again when a job goes back to it.
- The most a job can get is 24 hours in the queue, 5 minutes to prepare, 1 hour to install and run, and 2 minutes to clean up.

### Devices

The runner looks at its devices before every question. A device is available only if it is connected, unlocked, has a developer disk image, and nothing of an earlier job is left on it. Otherwise the jobs wait in the queue. If a device changes while a question is open, a job can still go to it and fails ([issue #59](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/59)). A device has a random name that changes when the runner restarts or the device is connected again.

If the coordinator does not answer, the runner goes on with a running job, and tries for ten minutes to deliver each report. If the runner has to end, it cleans up, and then all reports together get 15 seconds.

The runner does not trust the coordinator blindly. It takes a job only for a device that it has reported as available, and cuts time limits to the maximum above. If it does not take a job, its next question shows a device that is not available, and the job goes back to the queue.

### Results

The report is JSON of up to 4 MB. The runner shortens long texts in a larger one, and then leaves out cases, first those without a problem. It says how many. The output of the tests has up to 16 MB, and the runner shortens a longer one. Both belong to the job, and only its client can read them. They are deleted with the job. The output is kept only for the last 100 jobs of a client.

### Deleting old data

Once an hour, the coordinator deletes jobs 30 days after their end, artifacts 7 days after their last use, and files that no artifact needs after a day. If a client reaches its limit of 50 artifacts, a new one replaces the oldest one that no waiting or running job needs. The client can send it again. There is no such replacement for the limit of 20 GB. A client with very large apps can therefore have to wait until something expires.

### The token of the runner

`xlc-coordinator add-runner` prints it, and refuses to do that in a terminal. The owner writes it to a file that only the user of the runner can read. The runner is on the same PC, so this needs no pairing.

The directory of the socket belongs to the coordinator. Its group may enter it, but nobody else may change it. The coordinator checks that at its start. Before every request, the runner checks that the directory and the socket belong to the user of the coordinator, and only then sends its token.

The coordinator gives the socket the group of its directory. For this, its user must be a member of that group. Otherwise the coordinator does not start.

The socket accepts 32 connections and closes an idle one after a minute. When a token is revoked, its connections are closed at once, and a waiting question gets no job.

## Alternatives

- **The coordinator calls the runner.** It would need an address and a token for the other direction.
- **A connection that stays open, such as WebSocket.** It brings news sooner, but both sides still need all of the rules above for the moment when it breaks.
- **Separate requests for heartbeats, cancellations, and jobs.** Each one alone is simpler. Together they can contradict each other, for example when a heartbeat succeeds while the question for a cancellation fails.
- **A message queue such as Redis or NATS.** Another service to install and protect, for one runner on the same PC.

## Consequences

- A cancellation normally reaches the runner within a second. A device that does not answer can delay it ([issue #59](https://github.com/zunda-pixel/XcodeLinuxCloud/issues/59)).
- The coordinator looks at its jobs several times a second while a runner waits. This is fine for hundreds of jobs in memory.
- One runner can have several devices, and gets one job for each.
- A runner on another PC needs a network connection and another ADR.
